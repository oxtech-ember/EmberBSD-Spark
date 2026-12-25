# Runtime and extensions

## Configuration

Use `examples/agent.json` as the configuration template.
Set the task server, model endpoint, and model alias for your installation.
The example addresses are placeholders. Keys come from the named environment variables.
The server implementation and model service are separate dependencies.

The model adapter uses the Responses API and reads model catalogue metadata.
Choose direct or server-routed model access for the installation as described below.
The [xAI Grok](#xai-grok) example uses direct access.
The server protocol includes task leases, events, attachments, budgets, and shared knowledge.
MCP uses the common tool registry. Local policy stays in Lua.

Role files and relative paths resolve from the configuration directory.
A single task and the queue use the same application modules:

```sh
./build/agent-lua lua/run.lua /path/to/agent.json TASK_ID /path/to/state /path/to/programs
./build/agent-lua lua/serve.lua --config /path/to/agent.json \
  --state-root /path/to/state --program-dir /path/to/programs
```

`--once` runs one queue pass. `--server` overrides the configured server.
Only one task runs at a time in each agent process.
The program directory contains external MCP programs and their declarations.

The portable bundle accepts `-config`, `-server`, `-version`,
`-capabilities`, `-lang`, and `-accept-tools ALIAS`.
Both short and double-dash forms are supported where the parser declares them.
`-lang` selects an adjacent role translation. Built-in messages are English.
`-accept-tools` accepts pending MCP declarations without a model request.

## Model routing

Choose the route according to endpoint compatibility, credential placement and service availability.
Both routes are implemented by [the client](../lua/client.lua); the client applies no separate production-only route rule.

| Route | Configuration | Endpoint and credential |
|---|---|---|
| Direct | Leave `model.via` unset. Set `model.baseUrl`; set `model.keyEnv` when the endpoint requires a token. | Calls use the selected model base URL. The process reads the model token from the named environment variable. |
| Through the task server | Set `model.via` to `server`. Leave `model.baseUrl` and `model.keyEnv` absent or empty. | Calls use `server.baseUrl` plus `/model` and the token named by `server.tokenEnv`. The server supplies provider access. |

Use direct access for a compatible provider, gateway or local model service.
Use server routing when the installation centralizes provider credentials and model access at its task server.
For server routing, `OXTORG_MODEL_DOOR` can replace the default model base URL; that destination receives the same server token.
The client rejects a server-routed configuration that also supplies a model base URL or model key variable.

In both routes, [the model adapter](../lua/model.lua) requests `GET /v1/models` and `POST /v1/responses`.
Select an endpoint that implements its Responses messages, tool calls and catalogue fields.
The adapter rejects a selected model whose catalogue declares another API.
The xAI and gateway fixtures exercise supported response and accounting shapes; they are not acceptance of every provider.

Model routing is separate from task execution.
The current application still uses the task server for identity, task leases, history and other task operations.
A direct model endpoint therefore does not make the current task loop serverless.
Report source inspection, fixture checks and actual endpoint execution as separate evidence.

### Ask about an accepted photo

The [photo worker](../examples/ask-photo.lua) sends a seekable PNG and the selected guide step
to the configured Responses model. It writes one short English answer to stdout for the
Workshop bitmap display. The caller chooses the photo and starts a separate worker on consent.
One invocation authorizes one photo POST to `model.alias`. The worker uses the normal
model route, TLS configuration and credential environment. An HTTP failure returns a
nonzero exit status. Pressing Retry in the application starts a new request.

With the Spark modules and dkjson on `LUA_PATH`, run:

```sh
agent-lua examples/ask-photo.lua config.json part.png \
  'Connector inspection' 2 'Inspect the latch' 'Check the tip of the locking tab.'
```

Use `-` for an open, seekable PNG on standard input. The worker streams Base64 in the
JSON upload. It accepts a PNG up to 2 MiB and applies separate upload and response bounds.
For a compact board installation, produce the self-contained worker on the development host:

```sh
lua5.5 package.lua "$DKJSON" workshop ask-workshop.lua --entry examples/ask-photo.lua \
  lua/base64.lua lua/json.lua lua/client.lua lua/model.lua
```

### Ask about the device

The [companion worker](../examples/companion.lua) answers one question about the
device that it runs on, without a task server. The question is text on stdin, or
a raw recording that the model endpoint transcribes: with `POST /v1/stt` of xAI,
or with `POST /v1/audio/transcriptions` if the configuration has
`"speech": {"api": "openai", "alias": "MODEL"}` (only for `mulaw`). The
worker writes events to stdout, one line each, for a user interface: `heard`,
`read`, `set`, `answer`, `speak`, `mute` and `failed`. The comment at the start of the file
describes them.

A JPEG or PNG file of at most 2 MiB as the last argument goes to the model with
the question. The history keeps only a note that there was a photo.

The model gets one built-in tool, `state`, and the tools from the `companion`
object of the configuration:

| Field | Meaning |
|---|---|
| `language` | Language of the speech, for example `ru`. The variable `SPARK_LANGUAGE` has priority, so that an interface can change it. |
| `history` | File for the last four questions and answers. Without it each question stands alone. Use a directory that no other user can write. |
| `readings` | Programs that read the device. `argv` starts with an absolute path; there is no shell. `keep` and `drop` are lists of Lua patterns for lines, and `last` is the number of lines from the end (at most 60). |
| `settings` | Integer values with `minimum` and `maximum`. The worker writes `set NAME VALUE`, and the interface answers `ok` or `no` on stdin. |

The worker replaces IP and MAC addresses in readings. Other private data, such
as names of networks, is the responsibility of `keep` and `drop`. Put a short
addition to the role, such as a preference of the user, into `SPARK_ROLE_NOTE`.
This route needs direct model access.

```sh
lua5.5 package.lua "$DKJSON" companion companion.lua --entry examples/companion.lua \
  lua/base64.lua lua/json.lua lua/client.lua lua/model.lua lua/sequence.lua \
  lua/registry.lua lua/speech.lua lua/numerals.lua
echo 'How are you?' | agent-lua companion.lua config.json text
agent-lua companion.lua config.json mulaw 16000 question.raw
echo 'What is this?' | agent-lua companion.lua config.json text photo.jpg
```

#### Say the answer

With `SPARK_ALOUD=1` and a `voice` object, the companion says each answer after
the `answer` event. `speak` comes before the first sound, and the process ends
after the last one. SIGTERM stops the sound at once. If there is no voice, the
event is `mute`.

The voice model must answer a streamed `POST /v1/chat/completions` with
`modalities` `text` and `audio`: base64 of linear 16-bit samples, one channel, in
`choices[0].delta.audio.data`. It must read the text
of the user message as it is; a model for conversation needs `instructions`.

| Field | Meaning |
|---|---|
| `alias`, `voice` | Model, and the name of its voice (default `alloy`). |
| `sampleRate` | Samples per second, 24000 by default. A WAV header in the stream has priority. |
| `instructions` | Optional system message, for example "Read the text of the user aloud. Do not answer it." |
| `player` | Program and arguments that play the samples from stdin. `{rate}` becomes the sample rate. The program must not wait for a full buffer. |
| `encoded` | `true`: the program gets lines of base64 (with `\/` for `/`) and a line with only a dot at the end. It must end after the last sound. This is for a processor that is too slow to decode in Lua. |
| `numbers` | `ru`: write numbers and the units after them as Russian words, for a voice that cannot read digits. This is before `replace`, and only if the language of the speech is not another one. |
| `idleMs` | End the stream after this time without data, 20000 by default. |
| `replace` | List of Lua patterns and replacements for the spoken text, for example for units. They work on bytes, so use `[%s%p]` for the end of a word. |

## State and process lifecycle

Set state through `--state-root`, `OXTORG_LUA_STATE_ROOT`, or `stateRoot`.
The fallback is `OXTORG_MCP/native-state`.
State is separated by endpoint, organization, and executor.
The active attempt records its context, revision, and pending operation.

A paid request or an action with an unknown outcome is not replayed automatically.
Event and attachment retries reuse the saved identity and bytes.
Old private queues and unpublished drafts are not imported automatically.

Knowledge snapshots, history, model input, role text, and tool schemas use files.
This reduces resident memory. Large individual responses and TLS still affect the peak.
The MCP description page is currently decoded as one value.
A hook that asks for all records can also materialize them.

`transport.maxBytes` bounds the response and, by default, the request body. Set `transport.maxUploadBytes` to give the upload a separate limit. The host initializes libcurl on the first valid HTTP request and reuses the transport for subsequent requests. Local Lua scripts can run without initializing a network transport.
`historyMaxBytes` can set a separate history limit.
Without a configured response limit, the current default is 32 MiB.

`OXTORG_SUPERVISED=1` enables commands from stdin.
`drain` completes the active attempt and stops the next attempt.
EOF is detected between attempts and during queue waits.
EOF does not interrupt a blocked operation inside an attempt.
SIGTERM stops the agent and its child processes.
A later start resumes the saved attempt.

## Native adapters and Lua tools

Native modules are `asenta.core`, `asenta.http`, `asenta.fs`,
`asenta.process`, `asenta.equipment`, `asenta.bluetooth`, and `asenta.obd`.
Their interface version is `asenta.core.apiVersion`.

A local MCP configuration can select an in-process module:

```json
{"mcp":[
  {"alias":"equipment","module":"equipment",
   "args":["-collect-interval","5s","-collect-history","1000"],
   "envFrom":{"EQUIPMENT_UNITS":"EQUIPMENT_UNITS"}},
  {"alias":"bluetooth","module":"bluetooth"}
]}
```

External MCP services use `command` or `url`.
Server-selected aliases refer to locally configured adapters.
They do not select arbitrary native modules.

`luaTools` loads a trusted file that returns `function(args)`.
A `config.modules` module exports `install(context)`.
A registry entry has `name`, `description`, `parameters`, `class`, and `invoke`.
The current classes are `read`, `write_local`, `exec`, `attended`, `external`, and `physical`.

Mutator modules return `name`, `digest`, and `hooks`.
Supported hooks are `BeforeTurn`, `BeforeTool`, `AfterTool`, and `Call`.
Trusted modules have the main process's access.
Workshop-created Lua tools execute in separate processes.
The default interpreter is `lua5.5` from the installation PATH.
Set `workshop.lua` to an explicit Lua 5.5 executable path when needed.
The child receives the installed dkjson module path.
The portable bundle includes Lua in the agent process; it does not install
this separate workshop interpreter.

An MCP module exports `connect(spec, options)`.
The connection provides `tools()`, `report()`, and `close()`.
Options include the permitted environment, state root, and declaration root.
Standard `require` can load installation-owned native modules in supported builds.

The host is synchronous. Parallel I/O requires a different adapter.
The small profile does not implement the complete subagent or browser stack.
`lua/main.lua` and `lua/agent.lua` retain the early protocol fixture.
Production queue execution uses `serve.lua`.

## xAI Grok

`examples/grok.json` calls the xAI Responses API.
Set `model.baseUrl` to `https://api.x.ai`.
Set `model.keyEnv` to `XAI_API_KEY`.
Set `model.alias` to a current model id, such as `grok-4.7`.
Supply the key through that environment variable; the JSON stores its variable name.

Use this direct configuration when the installation places xAI access on the device.
For server-held xAI access, select the server route above and configure xAI at the task server.
Choose the route from the installation's requirements, including for production devices.

The adapter sends `POST /v1/responses` with `store` set to false.
It reads `GET /v1/models` for `context_length` and token prices.
Those prices are USD cents per 100 million tokens in `prompt_text_token_price`, `cached_prompt_text_token_price`, and `completion_text_token_price`.
Long-context prices use `long_context_threshold` and the matching `*_long_context` fields.
A catalogue entry without prices does not fail the request.

Use `usage.cost_in_usd_ticks` when that value is a non-negative integer.
One USD is 10000000000 ticks.
`costMicro` stores `floor(ticks / 10000)` micro-USD.
If ticks are absent, `usage.cost_in_nano_usd` supplies `floor(nano / 1000)` micro-USD.
Otherwise the adapter uses catalogue rates.
Reasoning output items are not part of the answer.

A message content part with `type` set to `refusal` selects `model.fallback` for an xAI model.
A refusal that reports an xAI cost does the same on any seat.
An HTTP error body with `code` set to `not-found` also selects `model.fallback`.
The adapter does not send that failed request again.
Asenta gateway phrases keep their existing fallback rules.

Set `model.safetyIdEnv` to the name of an environment variable that holds a device id.
The adapter then sends `safety_identifier` as the SHA-256 hex digest of that value.
It does not send the raw id.
Omit `model.safetyIdEnv` to leave `safety_identifier` unset.
The xAI field is optional.
