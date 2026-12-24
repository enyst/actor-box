# Plan: the OpenHands Agent Server, in Elixir

## Why this port

The Python agent server already thinks in actors. Each conversation has an
event service with its own lock, run slot, subscribers, lease and idle timer;
each socket is a long-lived subscriber with a write budget; interrupting a
run means cancelling a task tree; a crash means recovering a half-finished
tool call from disk. In Python these are built by hand on asyncio, locks and
threads. On the BEAM they are the primitives: processes, mailboxes, monitors,
links and supervisors.

So this is a transpilation of behaviour, not of lines. We keep what the
outside world sees exactly, the REST and WebSocket contract, the events on
the wire and the files on disk, and rebuild the inside as a supervision tree.

## What we are porting

Measured on `enyst/openhands-agent-server` at `d4ad53b` (version 1.67.0):

| Part | Size |
|---|---|
| `openhands-agent-server` package | about 50,000 lines of Python |
| `openhands-sdk` (agent loop, LLM, events, conversation state, MCP, skills, hooks) | about 95,000 lines |
| `openhands-tools` (terminal, file editor, browser, task tools, project tools...) | about 22,000 lines |
| `openhands-workspace` | about 3,400 lines |
| REST contract, as the server serves it | 168 paths, 201 operations, 624 schemas (166, 199 and 636 at `325dc3d`, the current `priv/contract/openapi.json`) |
| All routes, with sockets and Docker-runtime mode | 262 |
| Verification feature map | 43 families, 1,182 sub-features |

Not every line needs a counterpart. Large parts of the SDK are
Python-library API, examples or integrations the server never exposes. The
contract and the feature map tell us what the server must actually do.

## Principles

1. **The contract is the spec.** `priv/contract/openapi.json` is exported
   from the Python server and served verbatim. A route in it is either
   implemented, or answers 501 with a plain sentence. We never drift
   silently, and progress is measurable: implemented operations out of 201.
2. **Same wire, same disk.** Events serialize to the same JSON, with the
   same `kind` discriminators and field names. Conversations persist in the
   same layout (`base_state.json`, `events/`), settings and secrets in the
   same files, secrets encrypted with the same Fernet scheme under
   `OH_SECRET_KEY`. Then either server can pick up the other's state, and
   the harness's `state` commands work on both.
3. **Same configuration.** The same environment variables and config file
   (`SESSION_API_KEY`, `OH_SESSION_API_KEYS_n`, `OH_SECRET_KEY`,
   `OH_PERSISTENCE_DIR`, `OPENHANDS_AGENT_SERVER_CONFIG_PATH`, ...), so the
   UI's launchers and both verify harnesses need little or no change.
4. **Proof by the existing harnesses, not by our own opinion.** The Python
   repository's `verify-agent-server` feature map and the UI repository's
   `verify-openhands` feature map are written against real behaviour. A
   family is done when its recipes pass against actor-box.
5. **Small and auditable.** Few dependencies, current releases, checksums
   (see [SECURITY.md](SECURITY.md)).

## Architecture

```
ActorBox.Application (one_for_one)
├── ActorBox.Config            config file + env, frozen into :persistent_term
├── ActorBox.Stores            one process per store: settings, secrets,
│                              LLM profiles, agent profiles, workspaces,
│                              provider connections. The profile stores
│                              take the SDK's flock (ActorBox.FileLock), so a
│                              Python process on the same files is excluded.
├── ActorBox.RunLimiter        max_concurrent_runs as a monitored semaphore:
│                              a crashed run frees its slot automatically
├── ActorBox.Conversations     Registry + DynamicSupervisor
│   └── per conversation (rest_for_one)
│       ├── EventLog           append-only writer, sequence numbers, search
│       │                      index, replay for sockets
│       ├── Conversation       gen_statem: idle, running, paused,
│       │                      waiting_for_confirmation, finished, error,
│       │                      stuck. The single writer of conversation state
│       │                      (replaces FIFOLock and run_state_op)
│       ├── Runner             Task for the agent loop. Interrupt = shut the
│       │                      task down, which also stops its LLM stream and
│       │                      tool calls; then an InterruptEvent is appended
│       ├── Tools              terminal session (tmux, as in Python), MCP
│       │                      clients, and other stateful tools
│       └── Lease              renews the cross-server ownership lease
├── ActorBox.PubSub            Registry (duplicate keys) for event fan-out
├── ActorBox.Webhooks          one process per destination: batching, retry
├── ActorBox.Bash              global bash commands and the bash-events socket
└── Bandit → ActorBox.Router   thin routers, one per Python router
    └── one process per WebSocket: subscribes, applies the write budget,
        disconnects a slow consumer instead of blocking the publisher
```

Idle eviction becomes "the conversation's processes stop after the idle
TTL and come back from disk on the next request". Child conversations,
delegation and the project coordinator become messages between
conversation processes, inside the same supervision tree.

### The agent loop and models

The SDK reaches models through LiteLLM, which covers a very long tail of
providers. We implement a small `ActorBox.LLM` behaviour with adapters for:

- OpenAI-compatible Chat Completions, which already covers DeepSeek (the
  verify harness's model), OpenRouter, vLLM, Ollama, LM Studio, and any
  LiteLLM proxy, including the `openhands/<model>` provider;
- OpenAI Responses;
- Anthropic Messages.

Requests go through OTP's `:httpc` (TLS verified against the OS trust
store), server-sent events included; no HTTP client dependency. Each
adapter turns a provider-neutral `ActorBox.LLM.Call` into a request and
the answer into an `ActorBox.LLM.Response`. For the rest of LiteLLM's catalogue,
point a profile at a LiteLLM proxy; nothing in the server needs to know.
Prices and context windows come from LiteLLM's published model table, pinned
as data. Retries, timeouts and the error taxonomy (context window exceeded,
malformed history, rate limits) follow the Python mapping, since the UI and
the condenser depend on it.

Prompt assembly (system prompt sections, skills in `<available_skills>`,
tool schemas) must match the Python output byte for byte for the same
inputs, because agent behaviour depends on it. We check it with
differential snapshot tests: render the same inputs in both, compare.

### Tools, in order

`terminal` (tmux), `file_editor`, `task_tracker`, `think` and `finish`
first; then `apply_patch`, `glob`, `grep` (ripgrep first, as in Python),
`ask_user`, reactions and message edits, child conversations and the project
tools; MCP tools; the browser last (it is built on the Python `browser-use`
library; options are a sidecar or a port, decided when we get there).

### Authentication

Session keys on HTTP and first-frame socket auth exist already. Next are the
signed tokens the UI's Node front issues: ES384 JWTs with an issuer, an
audience and `api:read` / write scopes, checked with `:public_key` against
the front's JWKS, and the socket close (4001) when a token expires. The front
itself stays as it is in Phase 2 and below; see Stage 2.

## Verification

1. **Unit and property tests** (ExUnit) for each module, ported from the
   Python tests where those test behaviour rather than Python internals.
2. **Contract test.** Every operation in `openapi.json` is routed; a
   generated table shows which are implemented.
3. **Differential tests.** Run the same request sequence against the Python
   server and actor-box, normalise ids and timestamps, diff the bodies and
   event streams. This catches what neither side's tests think to assert.
4. **The agent-server feature map.** `control-agent-server attach` already
   drives actor-box: on the Phase 0 spike, `doctor` passes every check and
   F01 passes its first four bullets. `enyst/openhands-agent-server` PR 65
   adds `launch --server-command`, so actor-box runs under the harness with
   the same private home, keys and ports, and the build SHA check follows
   the launched server's checkout.
5. **The UI.** `enyst/openhands-experimental` launches the agent server
   with `uvx` (or `OH_AGENT_SERVER_LOCAL_PATH`, a Python checkout). It
   needs a launcher option to start a different server command; then
   `verify-openhands` runs its own feature map against actor-box, through
   the real front and browser.

A scoreboard, `docs/conformance.md`, records each family's pass, fail and
blocked counts against both servers.

## Phases

Each phase ends with its families passing against actor-box. Families are
the feature map's (`F01`...`F43`).

### Phase 0: Bootstrap (in progress)

Done: toolchain, skeleton, contract snapshot, status routes, the route
table, configuration with the Python rules, session keys and signed tokens
with roles and the write log, socket authentication, CORS, bind rules, CI,
deferred init (`/api/init`), and request bodies read and validated as
FastAPI and pydantic do, the harness launches actor-box itself, static
files, and the workspace-session cookie (minted and cleared; the workspace
file routes that honor it come with conversations in Phase 2). The UI
launchers start actor-box through `OH_AGENT_SERVER_COMMAND`
(enyst/openhands-experimental#104), and `verify-openhands launch
--server-command` drives it (enyst/openhands-experimental#108). Under the UI
stack, actor-box accepts the front's tokens; since the settings routes,
`verify-openhands doctor` passes every check, and the first screen waits on
`/api/profiles`, `/api/agent-profiles` and `/api/llm/models/verified`
(all served since F20 and F21).

`server_info.capabilities` stays empty until the features behind each
capability exist: clients read it to decide which routes to call, so it
must never promise more than the server does.

Exit: `doctor` passes, and **F01, F02, F03** pass except the bullets that
need conversations, which move to Phase 2.

### Phase 1: Stores (no model needed)

Settings with redacted, plaintext and encrypted exposure and sparse PATCH;
the settings schemas; the secrets store with Fernet; experimental feature
switches; LLM profiles, agent profiles, workspaces registry.

Done: the SDK's `Cipher` (Fernet under `OH_SECRET_KEY`, previous keys
decrypt), byte-compatible with the Python server's tokens; the settings
models (`ActorBox.Settings.Model`, generated from pydantic, with the
validators and migrations ported) and `settings.json`
(`ActorBox.Settings.Store`), read and written as `FileSettingsStore` does:
the Python server loads actor-box's file, and actor-box loads files from
every older schema version. The settings routes (`settings_router.py`):
`GET`/`PATCH /api/settings` with the three exposure modes, sparse diffs
(RFC 7386 for agent settings, the nested-null deep merge for conversation
and misc settings), agent-kind switches, meta-profile pointers and the
reader's header stripping; both form schemas (served as recorded from the
SDK); the MCP server routes; the secrets store (`secrets.json`, as
`FileSecretsStore` keeps it) and its four routes; the experimental-feature
switches. A differential suite replays 166 requests recorded from the
Python server and matches every status, content type, body and the files
left on disk. Under the harness 27 of the 40 F18 entries pass; the rest
need the LLM, agent and meta-profile routes (F20, F21, F22),
conversations or projects, apart from two recipe problems (see
docs/conformance.md); that run predates F20.

Also done: the LLM profiles (F20: `/api/profiles` list, get, save,
validate, delete, rename, activate, and `active_profile` through
`PATCH /api/settings`), the LLM catalog served from a LiteLLM snapshot
(`priv/python/llm_catalog.json`), the provider connections and the
ChatGPT subscription routes (F23), matched against 578 recorded requests
in 22 scenarios. Deferred, answering 501: anything that needs a live
provider (validating a profile against its model, starting or refreshing
a device login, an LLM built from a stored ChatGPT login), and ACP model
discovery (`POST /api/acp/models`).

Also done: the agent profiles (F21: `/api/agent-profiles` list with the
lazy `default` seed, get, save, rename, activate, delete, and the
materialize refusals; `active_agent_profile_id` through
`PATCH /api/settings` and the secrets scoped by a profile's
`secret_refs`) and the meta-profiles (F22: `/api/meta-profiles` list, get,
save, delete, activate), matched against 341 recorded requests in 25
scenarios. Deferred, answering 501: materializing a profile that loads
(the launch preview needs the conversation runtime). Under the harness,
with no provider key, every F20-F23 entry that passes on Python passes on
actor-box except the deferrals in docs/conformance.md.

Also done: the stores' cross-process lock. `ActorBox.FileLock` holds the
same `flock(2)` as the SDK's `filelock.FileLock` (through a util-linux
`flock` port), with its 30-second timeout and 503 `... store is busy`
answers, so actor-box and a Python process on the same persistence
directory exclude each other; six of the seven store-busy harness entries
now pass. The seventh, `F21.launch-store-busy`, needs
`POST /api/conversations` from a profile (501 until Agent Profiles launch). Next: Phase 2.

Also done: the workspace registry (F17: `/api/workspaces` list, add and
delete, and `/api/workspaces/parents` add and delete, with
`workspaces.json` and its `.workspaces.lock` as `FileWorkspacesStore`
keeps them), matched against 225 recorded requests in 29 scenarios. Not
yet run under the harness.

These are deterministic and independent, so they suit parallel work and
differential tests. Cross-compatibility check: the Python server reads
files actor-box wrote, and the reverse.

Exit: **F17, F18, F20, F21** pass.

### Phase 2: Conversations (the UI becomes usable)

Create, get, search, count, patch, delete; the event log; the events socket
and the session socket protocol (sequence replay, deltas, backpressure);
run, pause, interrupt, status transitions; the agent loop with the three
model adapters; the first tools; files and bash routes the UI calls.

Exit: **F04, F05, F06, F07, F13, F14** pass, and the UI can start a
conversation, chat, and show tool calls through `verify-openhands`.

Step 1 done: the read side of the catalog. `GET /api/conversations/search`,
`/count`, the batch get and `GET /api/conversations/{id}` serve the
conversations already on disk (a Python server's, in the same
`conversations_path`), as `ConversationService` does: the startup scan with
its skip and broken-metadata rules, broken states, status and archive
filters, the four sort orders, paging, the read-role and skill trims.
`ConversationInfo` is composed from the SDK's models as data (the
`StoredConversation`, `ConversationState` and `ConversationInfo` trees in
`settings_models.json`). Matched against 100 recorded requests in 8
scenarios, plus a live check against the Python server on the same
directory (see docs/conformance.md).

Step 2 done: the lifecycle without a run. `POST /api/conversations`
launches the agent as Python does (`create_agent`, `finalize`) and writes
`meta.json`, `base_state.json` and the lease lock; `PATCH` (title, tags,
budget), `DELETE`, `POST .../archive` (a loaded conversation paused first)
and `GET .../agent_final_response` follow `ConversationService`, with the
event log's `ConversationStateUpdateEvent` and `PauseEvent` appends, the
owner lease (claimed per write) and the loaded-conversation registry.
Matched against 95 recorded requests in 5 scenarios, answers and every
file after each request, plus a live check where both servers take turns
on one directory. An `initial_message`, Agent Profiles, ACP agents, client
tools and worktrees answer 501. Next: run (the system prompt event,
messages, the agent loop), on the event log, the loaded registry and the
lease this step added; the lease must then be held and renewed while a
conversation is loaded.

Step 3 done: events without a run. Event search, count, get and batch
get, and the events and session sockets, read the SDK's event log as the
SDK's `EventLog` does (seq is the on-disk index, holes kept; an unreadable
file is its `UnreadableEventFile` stand-in), with every event class
validated and dumped through models generated from the SDK (`Event` in
`settings_models.json`). Sockets subscribe through
`ActorBox.Conversations.Subscribers` (a duplicate-key Registry per
conversation directory): `EventLog.append` publishes each event with its
seq, archive publishes the pause and a new snapshot and closes with 4010,
delete closes with 4004, and a subscribed conversation is not evicted.
Matched against 97 recorded requests and 37 recorded socket sessions in 6
scenarios (every frame text and close code), plus a live check where both
servers read events and replays the other appended. `POST .../events` and
a message frame on a socket need the agent loop: 501 and an error frame.
The run (step 4) appends through `EventLog.append`, publishes `full_state`
through `Subscribers.publish` and takes over the inbound message frames;
the session socket's progress frames and byte-bounded writer remain.

Step 4 done: the first agent turn, text only. `POST /api/conversations`
with an `initial_message`, `POST .../events` (with or without `run`),
`POST .../run`, `/pause`, `/interrupt`, and a writer's message on either
socket deliver the message and run the agent
(`ActorBox.Conversations.Run`): the `SystemPromptEvent` with the system
prompt, tool declarations and dynamic context generated from the SDK
(`gen_agent_data.py`, `ActorBox.Agent.Prompt`, `ActorBox.Agent.Tools`),
the Chat Completions call (`ActorBox.LLM`: a provider-neutral call, an
adapter behaviour with Chat Completions done and Responses and Anthropic
Messages declared, `:httpc`, the SDK's retries), the stats update, the
agent's message, the status transitions and the `full_state` frames; the
lease held and renewed while running; a stored `running` recovered as
`error` on load and at startup. Matched against 6 recorded Python runs on a
scripted fake model (every answer, frame, file and LLM request body), plus
a live check that records Python again and replays it. Next: tools. A
reply with tool calls now ends the run `error` (`NotImplementedError`,
after the call's stats); the tools slice turns `response.tool_calls`
(raw, as the provider sent them, in `ActorBox.LLM.Response`) into
`ActionEvent`s, runs them, appends `ObservationEvent`s, and adds them to
`Run`'s events-to-messages conversion (`to_messages/1`: assistant
`tool_calls`, `tool` messages) and its step loop (`after_step/8` keeps
going while the step is not `finished`). The declarations are already
sent byte for byte; their executors, the `security_risk` and `summary`
arguments, the interrupt's synthetic errors for unanswered calls and the
restart recovery of such calls (`recover_running/3`) come with them.
Autotitle, progress frames, stuck detection, budgets and the condenser are
still to do.

### Phase 3: The agent features

Confirmation policies and the security analyzer, conversation secrets (F08);
model and profile switching (F09); fork, navigate, condense, ask_agent
(F10); goal loops (F11); git (F15); workspace serving (F16); persistence,
restart recovery, leases and limits (F31); webhooks (F32); the Python SDK's
`RemoteConversation` and the TypeScript client against actor-box (F33,
F34).

### Phase 4: The ecosystem

MCP settings, tests, OAuth, tools (F19); skills, plugins, hooks, sub-agents,
marketplaces (F25, F26, F27, F41); LLM catalog and provider connections
(F23, but for ACP discovery, done in Phase 1); meta-profiles (F22); projects, reactions, mentions, message edits,
ask_user, inbox, the interface helper (F36 to F40, F42, F43).

### Stage 2: The edges

- **Authentication front.** The UI's `front/` and `auth/` (about 4,800 lines
  of Node) own sign-in, members, sessions, token minting and the exit
  filter, and talk to the server only over its API. Options: keep it as is
  (actor-box only verifies its tokens), or port it as a second OTP
  application in this repository. Decide after Phase 3, when we know how
  the rest feels.
- Canvas apps and the app-backend bridge (F28, F29), the OpenAI-compatible
  `/v1` gateway (F30), the ChatGPT subscription flow (F24), runtime info and
  the Docker runtime mode (F12), VS Code, the browser tool.

Out of scope unless we change our minds: product telemetry export, the
PyInstaller packaging, ACP agents (they drive external Node agents; worth
revisiting once the core is done).

## How each family gets ported

1. Read the family file in the feature map, the Python router and service,
   and their tests.
2. Write the Elixir module, router and ExUnit tests.
3. Run the family's recipes against actor-box; run the differential suite.
4. Record the result on the scoreboard; open a PR per family or small group.

Independent families (most of Phase 1, much of Phase 4) can run in parallel
in separate sessions, each on its own branch.

## Open questions

1. **State compatibility.** Should actor-box read and write the Python
   server's on-disk state exactly (the default in this plan), or only the
   wire contract?
2. **Python sidecars.** Is a small Python sidecar acceptable for the long
   tail (the browser tool, exotic LiteLLM providers), or should everything
   be native?
3. **Harness changes.** The two `control-agent-server` changes and the UI
   launcher option belong in `enyst/openhands-agent-server` and
   `enyst/openhands-experimental`. Fine to open those PRs there?
4. **License.** The Python server and UI are MIT. A port is a derivative,
   so MIT with the original copyright notice kept is the natural choice.
