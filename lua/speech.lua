-- Transcribe one recording with POST /v1/stt of xAI or, for speech.api "openai",
-- with POST /v1/audio/transcriptions.
-- The recording goes out in parts, so that its size does not limit the memory.
local http, json = require("asenta.http"), require("json")
local Speech = {}
local rawFormats = {pcm=true, mulaw=true, alaw=true}

local function fail(value) error(value, 0) end

-- A table from a mu-law byte to a linear 16-bit sample.
function Speech.linear()
    local samples = {}
    for byte = 0, 255 do
        local u = ~byte & 0xff
        local value = (((u & 15) << 3 | 0x84) << (u >> 4 & 7)) - 0x84
        samples[string.char(byte)] = ("<i2"):pack(u >= 128 and -value or value)
    end
    return samples
end

-- options: format and sampleRate for raw audio, language, maxBytes, timeoutMs.
function Speech.transcribe(config, recording, options)
    options = options or {}
    local endpoint, transport = assert(config.model, "model configuration is required"), config.transport or {}
    assert(endpoint.via ~= "server", "speech needs direct model access")
    local token = endpoint.keyEnv and assert(os.getenv(endpoint.keyEnv), "missing credential variable: " .. endpoint.keyEnv)
    local file <close> = assert(io.open(recording, "rb"))
    local size = assert(file:seek("end"))
    assert(size > 0 and size <= (options.maxBytes or 1024*1024), "invalid recording size")
    assert(file:seek("set", 0))

    local speech = config.speech or {}
    local api = speech.api or "xai"
    assert(api == "xai" or api == "openai", "unknown speech API: " .. tostring(api))

    -- A random boundary cannot be in the audio by accident.
    local boundary = "spark-" .. require("asenta.core").identifier():gsub("[^%w]", "")
    local head = {}
    local function field(name, value)
        if value == nil then return end
        value = tostring(value)
        assert(not value:find("[\r\n]"), "invalid speech option: " .. name)
        head[#head + 1] = ("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n"):format(boundary, name, value)
    end
    field("model", speech.alias)
    field("language", options.language)
    local path, filename, convert, wave = "/v1/stt", "speech", nil, ""
    if options.format then
        assert(rawFormats[options.format], "unknown raw audio format")
        assert(options.sampleRate, "raw audio needs a sample rate")
    end
    if api == "openai" then
        -- This API takes only files, so send the mu-law recording as a WAV file
        -- with linear samples.
        path, filename = "/v1/audio/transcriptions", "speech.wav"
        assert(options.format == "mulaw", "the OpenAI speech API needs a mu-law recording here")
        convert = Speech.linear()
        wave = ("<c4I4c4c4I4I2I2I4I4I2I2c4I4"):pack("RIFF", 36 + 2 * size, "WAVE", "fmt ", 16, 1, 1,
            options.sampleRate, 2 * options.sampleRate, 2, 16, "data", 2 * size)
    else
        if options.language then field("format", "true") end
        if options.format then
            field("audio_format", options.format)
            field("sample_rate", options.sampleRate)
        end
    end
    -- xAI wants the file last.
    head[#head + 1] = ("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\n" ..
        "Content-Type: %s\r\n\r\n"):format(boundary, filename, convert and "audio/wav" or "application/octet-stream")
    head = table.concat(head) .. wave
    local tail = "\r\n--" .. boundary .. "--\r\n"

    local at, left, rest = 1, size, ""
    local function read(limit)
        if at <= #head then
            local part = head:sub(at, at + limit - 1)
            at = at + #part
            return part
        end
        if left > 0 and rest == "" then
            -- A converted sample has two bytes, so a part can be too long.
            local part = file:read(math.min(limit, left, 2048))
            if not part then error("short recording") end
            left = left - #part
            rest = convert and part:gsub(".", convert) or part
        end
        if rest ~= "" then
            local part = rest:sub(1, limit)
            rest = rest:sub(limit + 1)
            return part
        end
        local part = tail:sub(at - #head, at - #head + limit - 1)
        at = at + #part
        return part ~= "" and part or nil
    end
    local total = #head + (convert and 2 or 1) * size + #tail
    local status, body = http.request{method="POST", url=assert(endpoint.baseUrl, "endpoint is required"):gsub("/$", "") .. path,
        token=token, caFile=transport.caFile, timeoutMs=options.timeoutMs or transport.timeoutMs,
        maxBytes=65536, maxUploadBytes=total, bodyReader=read, bodyBytes=total,
        headers={["Content-Type"]="multipart/form-data; boundary=" .. boundary}}
    if not status then fail({message="transport: " .. tostring(body)}) end
    -- xAI answers 400 to an unknown key. Do not pass on the text of the provider.
    if status == 400 and body:find("API key", 1, true) then status = 401 end
    if status < 200 or status >= 300 then fail({status=status, message="HTTP " .. status .. " at " .. path}) end
    local ok, reply = pcall(json.decode, body)
    if not ok or type(reply) ~= "table" or type(reply.text) ~= "string" then
        fail({status=status, message="invalid speech answer"})
    end
    return reply.text:match("^%s*(.-)%s*$"), reply
end

-- Decode base64 that comes in parts of any size. The result of feed() has only
-- complete groups; finish() gives the state for the next string.
local function decoder()
    local pack = string.pack
    local values, held = {}, ""
    for index = 1, 64 do
        values[("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"):byte(index)] = index - 1
    end
    local self = {}
    function self.feed(part)
        -- JSON can write "/" as "\/".
        part = (held .. part):gsub("\\/", "/")
        -- The slash can come with the next part.
        local whole = (part:sub(-1) == "\\" and #part - 1 or #part) // 4 * 4
        held = part:sub(whole + 1)
        local out, at = {}, 1
        -- A slow processor needs large steps to be faster than the speech. The
        -- slow loop below takes the padding and reports wrong characters.
        while at + 15 <= whole do
            local a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p = part:byte(at, at + 15)
            a, b, c, d, e, f, g, h = values[a], values[b], values[c], values[d], values[e], values[f], values[g], values[h]
            i, j, k, l, m, n, o, p = values[i], values[j], values[k], values[l], values[m], values[n], values[o], values[p]
            if not (a and b and c and d and e and f and g and h and i and j and k and l and m and n and o and p) then break end
            out[#out + 1] = pack(">I6I6", a << 42 | b << 36 | c << 30 | d << 24 | e << 18 | f << 12 | g << 6 | h,
                i << 42 | j << 36 | k << 30 | l << 24 | m << 18 | n << 12 | o << 6 | p)
            at = at + 16
        end
        for at = at, whole, 4 do
            local a, b, c, d = part:byte(at, at + 3)
            local x, y = values[a], values[b]
            if not x or not y or (not values[c] and c ~= 61) or (not values[d] and d ~= 61) then
                error("invalid audio data", 0)
            end
            local bits = x << 18 | y << 12 | (values[c] or 0) << 6 | (values[d] or 0)
            out[#out + 1] = d ~= 61 and string.char(bits >> 16, bits >> 8 & 255, bits & 255) or
                c ~= 61 and string.char(bits >> 16, bits >> 8 & 255) or string.char(bits >> 16)
        end
        return table.concat(out)
    end
    function self.finish() held = "" end
    return self
end

-- Find the audio in a stream of chat completion events. An event can be longer
-- than the free memory, so do not wait for its end. sink() gets linear samples or,
-- if encoded, the base64 text as it is in the JSON string, with a newline after
-- each string.
function Speech.audioParser(sink, encoded)
    local decode, buffer, inside = not encoded and decoder(), "", false
    return function(chunk)
        buffer = buffer .. chunk
        while true do
            if inside then
                local stop = buffer:find('"', 1, true)
                local part = buffer:sub(1, (stop or #buffer + 1) - 1)
                buffer = stop and buffer:sub(stop + 1) or ""
                if encoded then
                    if stop then part = part .. "\n" end
                else
                    part = decode.feed(part)
                end
                if part ~= "" then sink(part) end
                if not stop then return end
                if decode then decode.finish() end
                inside = false
            else
                -- In a text of the model these quotes have a backslash.
                local _, last = buffer:find('"data"%s*:%s*"')
                if not last then
                    buffer = buffer:sub(-64)
                    return
                end
                buffer = buffer:sub(last + 1)
                inside = true
            end
        end
    end
end

-- Say a text with the model in config.voice, which answers POST
-- /v1/chat/completions with a stream of linear 16-bit samples. voice.player is
-- a program that plays them from stdin; "{rate}" in it is the sample rate. With
-- voice.encoded the program gets lines of base64, a line with a dot at the end,
-- and then ends after the last sound. Lua is too slow to decode on a small board.
-- started() runs before the first sound. Return after the last one.
function Speech.say(config, text, started)
    local core, process = require("asenta.core"), require("asenta.process")
    local endpoint, transport, voice = config.model, config.transport or {}, config.voice
    assert(endpoint.via ~= "server", "speech needs direct model access")
    local token = endpoint.keyEnv and assert(os.getenv(endpoint.keyEnv), "missing credential variable: " .. endpoint.keyEnv)
    assert(type(voice.player) == "table" and tostring(voice.player[1]):sub(1, 1) == "/",
        "the player needs an absolute program path")
    -- The patterns can need a character after the word.
    if voice.numbers == "ru" then text = require("numerals").russian(text) end
    text = text .. " "
    for _, pair in ipairs(voice.replace or {}) do text = text:gsub(pair[1], pair[2]) end
    text = text:match("^%s*(.-)%s*$")

    local rate, player, finish = voice.sampleRate or 24000, nil, nil
    local first, odd = "", ""
    local function play(samples)
        samples = odd .. samples
        odd = #samples % 2 == 1 and samples:sub(-1) or ""
        samples = samples:sub(1, #samples - #odd)
        for at = 1, #samples, 4096 do
            local part = samples:sub(at, at + 4095)
            if not player:send(part, 20000) then error("the player stopped", 0) end
            local now = core.monotonic_ms()
            finish = math.max(finish or now, now) + #part * 500 / rate
        end
    end
    local function start()
        assert(rate >= 8000 and rate <= 48000, "invalid sample rate")
        local argv = {}
        for index, value in ipairs(voice.player) do argv[index] = value:gsub("{rate}", tostring(rate)) end
        player = process.spawn{argv=argv, stdoutBytes=4096, stderrBytes=1024,
            env={PATH="/bin:/sbin:/usr/bin:/usr/sbin", LC_ALL="C", HOME="/tmp"}}
        started()
    end
    local function open(samples)
        -- A server can send a WAV header in place of plain samples.
        if samples:sub(1, 4) == "RIFF" then
            local _, last = samples:find("data....")
            rate = ("<I4"):unpack(samples, 25)
            samples = samples:sub((last or 44) + 1)
        end
        start()
        play(samples)
    end
    local function pass(text)
        if not player then
            if text == "\n" then return end
            start()
        end
        if not player:send(text, 20000) then error("the player stopped", 0) end
        finish = 0
    end
    local parse = Speech.audioParser(voice.encoded and pass or function(samples)
        if player then return play(samples) end
        first = first .. samples
        if #first >= 64 then
            samples, first = first, nil
            open(samples)
        end
    end, voice.encoded)
    local messages = json.array{{role="user", content=text}}
    if voice.instructions then table.insert(messages, 1, {role="system", content=voice.instructions}) end
    local ok, status, body = pcall(http.request, {method="POST",
        url=assert(endpoint.baseUrl, "endpoint is required"):gsub("/$", "") .. "/v1/chat/completions",
        token=token, caFile=transport.caFile, timeoutMs=voice.timeoutMs or 240000,
        idleMs=voice.idleMs or 20000,
        -- A second of speech is about 28 bytes of text and 60 KB of base64. This is
        -- the limit of an error page, too, so it follows the text.
        maxBytes=262144 + 8192 * #text,
        headers={["Content-Type"]="application/json"}, consume=parse,
        body=json.encode{model=assert(voice.alias, "voice.alias is required"), stream=true,
            modalities=json.array{"text", "audio"}, audio={voice=voice.voice or "alloy", format="pcm16"},
            messages=messages}})
    if voice.encoded and ok and status and status >= 200 and status < 300 and player then
        -- The dot must be at the start of a line, also after a cut stream.
        ok = player:send("\n.\n", 20000)
        local reason
        while ok do
            local line
            line, reason = player:receive(120000)
            if not line then break end
        end
        -- The files of the player close a moment before its status is there.
        local code = reason == "eof" and player:status()
        for _ = 1, 100 do
            if code ~= nil then break end
            core.sleep(10)
            code = player:status()
        end
        ok = code == 0
        if not ok then status = "the player failed" end
    elseif ok and status and status >= 200 and status < 300 and player then
        -- The player has the sound already, but it still needs time to play it.
        core.sleep(math.ceil(math.max(0, (finish or 0) - core.monotonic_ms())) + 400)
    end
    if player then player:close() end
    if not ok then fail({message=tostring(status)}) end
    if not status then fail({message="transport: " .. tostring(body)}) end
    if status < 200 or status >= 300 then fail({status=status, message="HTTP " .. status .. " at /v1/chat/completions"}) end
    if not finish then fail({message="no audio in the answer"}) end
end

return Speech
