-- Transcribe one recording with an xAI-compatible POST /v1/stt endpoint.
-- The recording goes out in parts, so that its size does not limit the memory.
local http, json = require("asenta.http"), require("json")
local Speech = {}
local rawFormats = {pcm=true, mulaw=true, alaw=true}

local function fail(value) error(value, 0) end

-- options: format and sampleRate for raw audio, language, maxBytes, timeoutMs.
function Speech.transcribe(config, path, options)
    options = options or {}
    local endpoint, transport = assert(config.model, "model configuration is required"), config.transport or {}
    assert(endpoint.via ~= "server", "speech needs direct model access")
    local token = endpoint.keyEnv and assert(os.getenv(endpoint.keyEnv), "missing credential variable: " .. endpoint.keyEnv)
    local file <close> = assert(io.open(path, "rb"))
    local size = assert(file:seek("end"))
    assert(size > 0 and size <= (options.maxBytes or 1024*1024), "invalid recording size")
    assert(file:seek("set", 0))

    -- A random boundary cannot be in the audio by accident.
    local boundary = "spark-" .. require("asenta.core").identifier():gsub("[^%w]", "")
    local head = {}
    local function field(name, value)
        if value == nil then return end
        value = tostring(value)
        assert(not value:find("[\r\n]"), "invalid speech option: " .. name)
        head[#head + 1] = ("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n"):format(boundary, name, value)
    end
    field("model", config.speech and config.speech.alias)
    field("language", options.language)
    if options.language then field("format", "true") end
    if options.format then
        assert(rawFormats[options.format], "unknown raw audio format")
        field("audio_format", options.format)
        field("sample_rate", assert(options.sampleRate, "raw audio needs a sample rate"))
    end
    -- The service wants the file last.
    head[#head + 1] = ("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech\"\r\n" ..
        "Content-Type: application/octet-stream\r\n\r\n"):format(boundary)
    head = table.concat(head)
    local tail = "\r\n--" .. boundary .. "--\r\n"

    local at, left = 1, size
    local function read(limit)
        if at <= #head then
            local part = head:sub(at, at + limit - 1)
            at = at + #part
            return part
        end
        if left > 0 then
            local part = file:read(math.min(limit, left))
            if not part then error("short recording") end
            left = left - #part
            return part
        end
        local part = tail:sub(at - #head, at - #head + limit - 1)
        at = at + #part
        return part ~= "" and part or nil
    end
    local total = #head + size + #tail
    local status, body = http.request{method="POST", url=assert(endpoint.baseUrl, "endpoint is required"):gsub("/$", "") .. "/v1/stt",
        token=token, caFile=transport.caFile, timeoutMs=options.timeoutMs or transport.timeoutMs,
        maxBytes=65536, maxUploadBytes=total, bodyReader=read, bodyBytes=total,
        headers={["Content-Type"]="multipart/form-data; boundary=" .. boundary}}
    if not status then fail({message="transport: " .. tostring(body)}) end
    -- xAI answers 400 to an unknown key. Do not pass on the text of the provider.
    if status == 400 and body:find("API key", 1, true) then status = 401 end
    if status < 200 or status >= 300 then fail({status=status, message="HTTP " .. status .. " at /v1/stt"}) end
    local ok, reply = pcall(json.decode, body)
    if not ok or type(reply) ~= "table" or type(reply.text) ~= "string" then
        fail({status=status, message="invalid speech answer"})
    end
    return reply.text:match("^%s*(.-)%s*$"), reply
end

return Speech
