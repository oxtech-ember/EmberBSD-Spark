-- Answer one question about the device that this program runs on.
--
--   agent-lua companion.lua CONFIG text [PHOTO]    the question is the first line of stdin
--   agent-lua companion.lua CONFIG FORMAT RATE FILE [PHOTO]    FILE is a raw recording
--
-- PHOTO is a JPEG or PNG file. The model gets it with the question.
--
-- It needs no task server: one process answers one question with the selected
-- Responses model. The model can call only the readings and settings that the
-- configuration names. A user interface reads events from stdout. Each event is
-- one line with fields between tabs:
--
--   heard QUESTION      the recording as text
--   read NAME TITLE     a reading starts
--   set NAME VALUE      the interface answers "ok" or "no" on stdin
--   answer TEXT
--   speak               the program says the answer until it ends
--   mute                it cannot say the answer
--   failed REASON       key, limit, network, model, photo, speech, voice or setup;
--                       speech: no words in the recording, voice: no speech API
local Client, Model = require("client"), require("model")
local Speech, Registry = require("speech"), require("registry")
local json, core, process = require("json"), require("asenta.core"), require("asenta.process")

local function emit(...)
    local fields = {...}
    for index, value in ipairs(fields) do
        fields[index] = tostring(value):gsub("[%c]+", " "):match("^%s*(.-)%s*$")
    end
    assert(io.write(table.concat(fields, "\t"), "\n"))
    io.stdout:flush()
end

local function readFile(path, limit)
    local file <close> = assert(io.open(path, "rb"))
    local text = file:read(limit + 1) or ""
    assert(#text <= limit, "file is too large: " .. path)
    return text
end

-- Addresses identify the device or its owner, and no answer needs them.
local function private(text)
    text = text:gsub("%f[%d]%d+%.%d+%.%d+%.%d+%f[%D]", "[address]")
    return (text:gsub("[%x:]+", function(word)
        local _, colons = word:gsub(":", "")
        if colons >= 4 or word:find("%x::") or word:find("::%x") then return "[address]" end
    end))
end

-- Run a program from the configuration, without a shell. "keep" and "drop" have
-- Lua patterns for lines, and "last" is the number of lines from the end.
local function run(reading)
    local child <close> = process.spawn{argv=reading.argv, stdoutBytes=16384, stderrBytes=1024,
        env={PATH="/bin:/sbin:/usr/bin:/usr/sbin", LC_ALL="C", HOME="/tmp"}}
    local deadline, lines, last = core.monotonic_ms() + 10000, {}, math.min(reading.last or 60, 60)
    local function matches(line, patterns)
        for _, pattern in ipairs(patterns or {}) do if line:find(pattern) then return true end end
        return false
    end
    while true do
        local left = deadline - core.monotonic_ms()
        assert(left > 0, "the reading took too long")
        local line, reason = child:receive(left, 4096)
        if not line then
            assert(reason == "eof", "the reading failed")
            break
        end
        if (not reading.keep or matches(line, reading.keep)) and not matches(line, reading.drop) then
            lines[#lines + 1] = line:sub(1, 200)
            if #lines > last then table.remove(lines, 1) end
        end
    end
    return private(table.concat(lines, "\n"))
end

local function schema(properties, required)
    return {type="object", properties=properties or setmetatable({}, {__jsontype="object"}),
        required=json.array(required or {}), additionalProperties=false}
end

local function tools(settings)
    local registry = Registry.new({toolOutput=6144})
    local equipment = require("asenta.equipment")
    registry:add{name="state", title="state", class="read", parameters=schema(),
        description="Load averages, uptime in seconds, total and available memory in KiB, temperatures.",
        invoke=function()
            local handle = equipment.open({})
            local ok, state = pcall(handle.state, handle)
            handle:close()
            if not ok then error(state, 0) end
            return state
        end}
    for _, reading in ipairs(settings.readings or {}) do
        assert(type(reading.argv) == "table" and tostring(reading.argv[1]):sub(1, 1) == "/",
            "a reading needs an absolute program path")
        registry:add{name=reading.name, title=reading.title, class="read", parameters=schema(),
            description=reading.description, invoke=function() return run(reading) end}
    end
    for _, setting in ipairs(settings.settings or {}) do
        registry:add{name="set_" .. setting.name, class="write_local", description=setting.description,
            parameters=schema({value={type="integer", minimum=setting.minimum, maximum=setting.maximum}}, {"value"}),
            invoke=function(args)
                local value = args.value
                assert(math.type(value) == "integer" and value >= setting.minimum and value <= setting.maximum,
                    "value is out of range")
                emit("set", setting.name, value)
                return io.read("l") == "ok" and "Done." or "The user does not permit this."
            end}
    end
    return registry
end

-- The last questions and answers, so that "and why?" has a meaning.
local function history(path)
    if not path then return {} end
    local ok, past = pcall(function() return json.decode(readFile(path, 16384)) end)
    return ok and type(past) == "table" and past or {}
end

local function remember(path, past, question, answer)
    if not path then return end
    past[#past + 1] = {question=question, answer=answer}
    while #past > 4 do table.remove(past, 1) end
    -- A lost history is not a reason to lose the answer.
    local file = io.open(path .. ".new", "wb")
    if not file then return end
    local ok = file:write(json.encode(json.array(past)))
    if file:close() and ok then os.rename(path .. ".new", path) end
end

local function answer(configPath, kind, rate, recording, photo)
    if kind == "text" then photo = rate end
    local config = json.decode(readFile(configPath, 65536))
    local directory = configPath:match("^(.*/)") or "./"
    local settings = assert(config.companion, "companion configuration is required")
    -- The interface can have a language of its own.
    local language = os.getenv("SPARK_LANGUAGE") or settings.language
    config.server = config.server or {}
    config.transport = config.transport or {}
    local ca = config.transport.caFile
    if ca and ca:sub(1, 1) ~= "/" then config.transport.caFile = directory .. ca end
    config.transport.maxBytes = math.min(config.transport.maxBytes or 65536, 131072)

    local question
    if kind == "text" then
        question = assert(io.read("l"), "expected a question")
    else
        local ok, text = pcall(Speech.transcribe, config, recording,
            {format=kind, sampleRate=math.tointeger(tonumber(rate)), language=language})
        if not ok then
            if type(text) == "table" then
                -- The server has no speech API, or not with this model.
                if text.status == 400 or text.status == 404 or text.status == 501 then text.reason = "voice" end
                error(text, 0)
            end
            error({reason="setup", message=text}, 0)
        end
        question = text
        if question == "" then error({reason="speech", message="no speech in the recording"}, 0) end
        emit("heard", question)
    end
    assert(#question > 0 and #question <= 2000, "invalid question size")

    local role = readFile(directory .. (config.roleFile or "role.md"), 8192)
    local extra = os.getenv("SPARK_ROLE_NOTE")
    local input = json.array{{role="developer", content=role .. (extra and "\n" .. extra or "")}}
    local past = history(settings.history)
    for _, turn in ipairs(past) do
        input[#input + 1] = {role="user", content=turn.question}
        input[#input + 1] = {role="assistant", content=turn.answer}
    end
    -- The file stays open until the end, because each turn sends it again.
    local picture <close> = photo and io.open(photo, "rb") or nil
    if photo then
        local start = picture and picture:read(8) or ""
        local kind = start:sub(1, 3) == "\255\216\255" and "image/jpeg" or
            start == "\137PNG\r\n\26\n" and "image/png"
        if not kind then error({reason="photo", message="no readable photo"}, 0) end
        config.transport.maxUploadBytes = 3*1024*1024
        input[#input + 1] = {role="user", content=json.array{
            {type="input_text", text=question},
            {type="input_image", image_url=json.data_uri(picture, kind, 2*1024*1024)}}}
        question = question .. " [with a photo]"
    else
        input[#input + 1] = {role="user", content=question}
    end

    local registry = tools(settings)
    local definitions = registry:definitions()
    local model = Model.new(config, Client.new(config))
    -- The catalogue gives only prices and limits, and it is large for a small
    -- device. Each answer reports its own cost.
    model.catalogueRead = true
    local turns = config.limits and config.limits.maxTurns or 6
    for turn = 1, turns do
        -- The last turn has no tools, so the model must answer.
        local reply = model:request(input, turn < turns and definitions or nil)
        if #reply.calls == 0 then
            local text = reply.answer
            if #text > 1800 then text = text:sub(1, utf8.offset(text, 0, 1801) - 1) .. "…" end
            emit("answer", text)
            remember(settings.history, past, question, text)
            if config.voice and os.getenv("SPARK_ALOUD") == "1" then
                -- The words for the numbers are of one language.
                if language and config.voice.numbers ~= language then config.voice.numbers = nil end
                -- The answer is there, so this error does not change the result.
                local ok, err = pcall(Speech.say, config, text, function() emit("speak") end)
                if not ok then
                    if os.getenv("SPARK_DEBUG") then io.stderr:write(tostring(type(err) == "table" and err.message or err), "\n") end
                    emit("mute")
                end
            end
            return
        end
        for _, item in ipairs(reply.items) do input[#input + 1] = item end
        for _, call in ipairs(reply.calls) do
            local tool = registry:find(call.name)
            if tool and tool.class == "read" then emit("read", tool.name, tool.title or tool.name) end
            input[#input + 1] = {type="function_call_output", call_id=call.id, output=registry:invoke(call).output}
        end
    end
    error({message="the model gave no answer"}, 0)
end

local ok, err = pcall(answer, table.unpack(arg, 1, #arg))
if not ok then
    -- An error of the provider can repeat private request data, so give only
    -- the kind of the failure.
    local reason = "setup"
    if type(err) == "table" then
        local status = tonumber(err.status)
        -- xAI answers 400 to an unknown key.
        if status == 400 and tostring(err.message):find("API key", 1, true) then status = 401 end
        reason = (err.reason == "speech" or err.reason == "voice" or err.reason == "photo") and err.reason or err.reason == "setup" and "setup" or
            (status == 401 or status == 403) and "key" or status == 429 and "limit" or
            status and "model" or err.message and tostring(err.message):find("^transport") and "network" or "model"
    end
    if os.getenv("SPARK_DEBUG") then io.stderr:write(tostring(type(err) == "table" and err.message or err), "\n") end
    emit("failed", reason)
    os.exit(1)
end
