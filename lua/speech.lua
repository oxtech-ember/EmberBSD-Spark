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

return Speech
