# Conformance

What actor-box passes of the Python server's own verification, family by
family (feature-map IDs from `openhands-agent-server`'s `verify-agent-server`
skill, at `d4ad53b`). "Recipes" counts the commands of a family that were
run against actor-box; "blocked" ones need something not ported yet.

Harness counts are `map run --keep-going` entries as the runner reports
them: the Preconditions block plus each named bullet, so F01 has 13
entries (Preconditions and 12 bullets), F02 25 (and 24), F03 26 (and 25).
A pass count includes Preconditions when they pass.

| Family | Status | Evidence |
|---|---|---|
| F01 Server status | Under the harness: doctor passes every check; 7 of 13 entries pass (Preconditions, liveness, health, readiness, root alias, uptime across a restart, the OpenAPI document). Fail: `server_info` capabilities and usable tools (empty on purpose until the features exist), idle time (file routes), idle time in a run (conversations), static files (every static check passes; the bullet then checks a capability), DEBUG tracebacks (`/api/workspaces`), the tool-preload log line | `launch --server-command --server-env`, `doctor`, `map run --file F01 --keep-going` |
| F02 Authentication | Under the harness 4 of 25 entries pass: most bullets stop at the preconditions' conversation. Run one by one, 25 recipe commands pass (HTTP key rules, every socket rejection and close code, legacy socket keys, the 10 s auth timeout, all CORS cases). The workspace cookie is minted and cleared exactly as in Python (see below); the bullets that load workspace files with it need conversations. Blocked: the bullets that need a conversation, bash commands, restarts | see below |
| F03 Deferred init | The dormant and init bullets that need no conversation match the Python server byte for byte (35 of 36 probes identical; the 36th is `/v1/models` after init, not ported). Under the harness: 13 of 26 entries pass (Preconditions included), 12 fail, and `F03.init-delivered-cors-origins` is an xpass (Python's known bug, fixed here). Fail: webhooks, bash, the events socket, settings, worktrees, run limits (Phase 1 and 2), the child launcher | see below |
| F04 Conversation lifecycle | Reads (Phase 2, step 1): `GET /api/conversations/search`, `/count`, the batch `GET /api/conversations?ids=` and `GET /api/conversations/{id}`; and the lifecycle (step 2): `POST /api/conversations` (with an `initial_message` it runs: see F05), `PATCH`, `DELETE`, `POST .../archive` and `GET .../agent_final_response`. Not run under the harness yet: the F04 bullets run the agent on a real model (no key in the sandbox; see F05). Lifecycle against recorded Python answers and files (126 requests, 6 scenarios, see "F04 lifecycle" below); reads against recorded Python answers (100 requests, 8 scenarios): an empty store, a catalog of seven (renamed, tagged, archived, a child, statuses changed on disk, a run's metrics, a skill and MCP servers, a naive and an offset `updated_at`), all four sort orders, paging across pages and with unknown, dashed or empty page ids, status and archive filters, `include_skills`, every query and path refusal (422 bodies in parameter order, the 99-id limit), braced, URN and upper-case ids, unknown ids (404, `null` in a batch), fourteen damaged or stray folders (broken metadata and broken state, skipped names and symlinks), encrypted secrets, no key, signed tokens (a reader gets no `extra_headers`), an open server. Live checks (`:python`): both servers answer the same reads on one directory, and take turns creating, patching, archiving and deleting on one directory, each reading what the other wrote | see below |
| F05 Run, pause, interrupt | The first agent turn with a text-only reply (Phase 2, step 4): `POST /api/conversations` with an `initial_message`, `POST .../events` (with and without `run`, a resend under the same `message_id` saved once), `POST .../run` (409 while running, a no-op when `finished`), `/pause` and `/interrupt` during the model call, `/pause` during a terminal command, and a writer's message on either socket; the `SystemPromptEvent` (system prompt, tools and dynamic context byte for byte with the default tools, the browser included), the user and agent `MessageEvent`s, `idle` → `running` → `finished` with their state updates, the `stats` update (tokens, cost from per-token prices), the `full_state` frames, the Chat Completions request itself (body text, path and headers, plain and streamed), the lease held and renewed for the run, a stored `running` recovered as `error`. Not run under the harness (no model key in the sandbox). Against recorded Python runs on a scripted fake model (77 scenarios; see "F05, how it was run"), including the SDK's retry policy (`num_retries` as the number of attempts, temperature 1.0 after a no-response answer at 0, every answered attempt metered when it is answered, on success and on failure, and kept when a pause or an interrupt lands in the retry wait), a reply with no choices, and replies with no text (cut off by the token cap, streamed or not, reasoning only, or thinking blocks only) answered with the corrective nudge and another step. Tool calls (Phase 2, step 5): the `finish`, `think`, `task_tracker`, `file_editor` and `terminal` tools run as in the SDK (the `ActionEvent`, `ObservationEvent` and `AgentErrorEvent` shapes, `security_risk` and `summary`, refused and unknown calls, several calls in one reply, calls after a `finish` run at the next step, `finish` ends the run, the tool messages in the next request, `TASKS.json`, secret values masked in every observation); the terminal drives tmux as Python's default local setup does (a pane pool per conversation, a persistent shell, the PS1 metadata prompt, soft and hard timeouts, input to a running command, special keys, `reset`, truncation, secrets exported and masked, `TerminalObservation` and its LLM text; see "F05, the terminal"); the browser fails as a Python tool with no executor does, and so does the terminal where tmux is not installed. An MCP server over stdio gets its tools declared and called as in the SDK (scenarios 44 to 46), and so does one over Streamable HTTP or SSE, with every request the test server receives compared with Python's (method, path, headers, body; see "F05, MCP servers over HTTP"). OAuth for MCP servers is not ported (501). The `/api/bash/...` routes and their `bash_events` (a separate command service, not the agent's terminal) are ported too; see "The bash routes, how it was run". The file editor's outputs also against the tool itself (26 cases, 143 actions, 117 byte chunks for the binary check). Live check (`:python`): the recorder runs again on Python and its fresh recording is replayed on actor-box | see below |
| F06 Conversation events | Without a run (Phase 2, step 3): `GET .../events/search` (every filter, both orders, paging), `/count`, `/{event_id}`, the batch get (`GET .../events` with a JSON body and `POST .../events/batch`), and `WS /sockets/events/{id}` (first-frame and legacy auth, the `full_state` snapshot, `resend_mode=all`/`since`, the deprecated `resend_all`, live state updates, the pause and 4010 on archive, 4004 on delete, ignored auth frames, refused frames). Not run under the harness yet: its bullets send messages to a real model first (`POST .../events` is ported with F05). Against recorded Python answers (97 requests, 21 events-socket sessions; see "F06 and F07" below). Live check (`:python`): both servers answer the same reads and replays on one directory, each after the other appended | see below |
| F07 Session socket | Without a run: `WS /sockets/session/{id}`: the `sync` frame, `durable` replay from `after_seq` (seq is the on-disk index; holes and unreadable files as Python sends them), the `transient` snapshot, live `durable` frames, archive and delete closes, a reader's 1013 when not loaded, `error` frames for non-JSON and refused frames. A writer's message is delivered and run (F05); during a run its frames are read while the snapshot waits for the state lock, and a message is parked until the step ends. Not matched: progress frames (streamed deltas), the byte-bounded writer. Against the same recording (16 session-socket sessions) | see below |
| F09 Model switching | Not run under the harness yet. Against recorded Python answers (7 scenarios of `agent_run_http.json`; see "F09, how it was run"): `switch_llm` (a new usage id, a referenced provider connection, refusals), `switch_profile` (the cached copy, refusals) and `switch_reasoning_effort` (set, cleared, refused), between turns, before the first run and during a turn. Not ported: ACP switching (`switch_acp_model`, `switch_acp_effort`), `load_plugin`, and the random and multimodal routers (501). The model router (base router) is ported: see "F09, the model router" | see below |
| F14 Files | Not run under the harness yet. Against recorded Python answers (283 requests, 17 scenarios; see "F14, how it was run"): `GET /api/file/home` (favorites, `include_hidden`, `workspace_root` and `worktree_root` resolved, `null` for a filesystem root, a root inside server state, a missing root or a file), `search_subdirs` (hidden and protected folders left out, symlinks and files skipped, case-insensitive order with exact-name ties, `page_id`/`limit` paging and the lower-case legacy cursor, every parameter refusal, a reader confined to the root), upload (multipart streamed to disk; parents created; every collision, permission and parse error), download (Starlette's `FileResponse` headers, ranges, `If-Range`; the policy's 400/403/404 cases), `create_directory`, the redacted trajectory zip, the always-403 archive, and the `/api/conversations/{id}/file/...` aliases (workspace guard, 404, 410, trajectory ownership). Live check (`:python`): the recorder runs again on Python and is replayed | see below |
| F15 Git | Not run under the harness yet. Against recorded Python answers (59 requests, 3 scenarios; see "F15, how it was run"): `GET /api/git/changes`, `/diff` (with `ref` or `commit`), `/commits` and `/commits/{sha}/changes`, and their conversation-addressed aliases. Not ported: repository search and pull-request status, which call a git provider with a stored token (501) | see below |
| F17 Workspace registry | Not run under the harness yet. Against recorded Python answers (225 requests, 29 scenarios): list, add and add parents (dedupe by `path` against the file and within one body, `parentPath` present, absent, `null`, empty or sent as `parent_path`, unknown fields dropped, non-ASCII), delete from either list (404 per list, 422 without `path`, the last of a repeated `path` wins, encoded queries), every body refusal (empty, too long, wrong types, missing fields, lengths counted in characters), a no-op that writes no `workspaces.json`, eleven kinds of unloadable file (409 on every route, the file left alone, a newer `schema_version` included), ten loadable variants (rewritten by alias with `None` left out), `workspaces.json` as a folder (500 `OperationFailed`), no key, signed tokens (a reader lists but cannot write), an open server | see below |
| F18 Settings and secrets | Under the harness 27 of 40 entries pass (Preconditions included): defaults, both schemas, auth, the LLM patch, every exposure mode, round trips, agent, conversation and misc diffs, rejected bodies, the agent-kind switch, secret upsert, list, read, delete and names, encryption at rest, the SDK's `RemoteWorkspace`, the experimental list, unreadable and missing files, no cipher, any key string, empty and placeholder values, the secret-name contract, a lost key and a supported rotation. Fail: the bullets that create LLM or agent profiles or activate them (F20, F21 and F22 routes: 501), two whose secret count is off because an earlier failed bullet left its secret behind, conversations (`F18.experimental-switch`) and projects (`F18.experimental-file-changes`). Two fail against the Python server too: `F18.upgrade-from-release` finds no `v*` tag in a checkout whose remote is not `origin`, and `F18.corrupted-files` expects 409 for the retired `conversation_reactions` switch, which Python answers 404 (`Unknown experimental feature`) | see below |
| F20 LLM profiles | Under the harness, with no provider key in the sandbox (a placeholder `DEEPSEEK_API_KEY`, so the DeepSeek preset fails on both servers): 11 of 38 entries pass, against 14 for the Python server on a fresh run, `F20.store-busy` and `F20.store-busy-responsive` included (another process holding the store lock; see "Store locks" below). The three that pass only on Python are deferrals: three validations against the recipe's local stub endpoint (`F20.validate-provider-errors`, `F20.validate-quota-exhausted`, `F20.validate-unreachable-bounded`), which need the LLM client. Against recorded Python answers (578 requests, 22 scenarios, shared with F23): list, get in every exposure mode, save, validate, delete, rename and activate, with `.json` aliases, name and body refusals, the 50-profile limit, linked provider connections, agent profiles that name a profile, the active pointer, unreadable and corrupt files, a rename whose citation rewrite fails (500 with the `OSError`, the pointer left alone; an inline test makes the folder immutable with `chattr +i`), lost and previous keys, no cipher, signed tokens; `PATCH /api/settings` `active_profile` loads and applies a stored profile. Deferred (501): validating against a live provider, a subscription profile with a stored ChatGPT login | see below |
| F21 Agent profiles | Under the harness, same conditions: 15 of 36 pass, against 21 for Python, `F21.store-busy` included. The six Python-only passes are deferrals: five materialize a profile that loads (`F21.materialize-dangling`, `F21.sandbox-metadata`, `F21.sandbox-grouping-strategy`, `F21.dangling-llm-report`, `F21.ts-payload-types`), and `F21.launch-store-busy` starts a conversation from a profile while the store is locked (profile launches are ported since, see "Launching an Agent Profile"; not run again under the harness). Against recorded Python answers (341 requests, 25 scenarios, shared with F22): list (with the lazy `default` seed from live settings, an active LLM profile, a custom endpoint, a stored null or explicit reasoning effort, a blank key, ACP settings and a meta-profile, and the active-pointer repair), get, save (create and overwrite with identity kept, every body refusal, schema migrations v1 to v4, the 50-profile limit), rename, activate by id, delete (the pointer moves on, an ACP agent resets to OpenHands), materialize refusals, broken and unreadable files, unreadable settings, signed tokens (a reader seeds nothing), no key, no cipher; `PATCH /api/settings` `active_agent_profile_id` and `GET /api/settings/secrets?agent_profile_id=` naming a stored profile. Deferred (501): materializing a profile that loads (the launch preview) | see below |
| F22 Meta-profiles | Under the harness, same conditions: 12 of 26 pass, as on Python, `F22.store-busy-responsive` included. `F22.store-busy` gets both 503s and fails afterwards on both servers (the DeepSeek preset never made `qa-direct` active). Against the same recording: list, get, save (the routing requirement, the 50-profile limit, `.json` aliases), delete (the active pointer cleared on an exact match), activate (applied, and not applied under ACP), broken files, unreadable settings, signed tokens | see below |
| F23 LLM catalog and connections | Under the harness, same conditions: 18 of 30 pass, against 21 for Python, `F23.store-busy` and `F23.store-busy-responsive` included. The three Python-only passes are deferrals: ACP model discovery (`F23.acp-discovery-errors`, `F23.acp-discovery-antigravity`, `F23.acp-discovery-live`). Every entry that passes on Python and is not listed here passes on actor-box too, in all four families (fresh run per family, after the store locks: nothing that passed before fails). Providers, models (every provider filter) and verified models served from a snapshot of the pinned LiteLLM's bundled map; provider-connection CRUD with its refusals, the 64-connection limit, the reference guard, encryption at rest, seven kinds of broken file; the ChatGPT subscription status, models, logout and device poll. Not ported: `POST /api/acp/models` (ACP discovery, 501). Deferred (501): starting a device login and refreshing an expired one, which need the provider | see below |

## F02, how it was run

`map run --file F02` stops at its preconditions, which start a conversation.
The commands that need no conversation were run one by one, verbatim from the
family file, with `CID` set to a UUID that does not exist, against a server
started with `OH_SESSION_API_KEYS_0=... mix actor_box.serve --port 8811` and
attached with `control-agent-server attach`.

The signed-token rules (`F02.jwt-*`, `F02.role-*`) need a `--jwt-issuer`
launch, which an attached run cannot do yet. Instead,
`test/actor_box/jwt_test.exs` checks 19 tokens signed by joserfc against the
Python server's own verdicts, and the router and socket tests cover roles,
the write log and token expiry.

## F03, how it was run

A Python server (`control-agent-server launch --new --no-auth
--deferred-init`) and actor-box (`OH_DEFERRED_INIT=1 OH_SECRET_KEY=<the same
secret> mix actor_box.serve`) were sent the same 36 requests: the status
routes, every gated route family, bad JSON and bad encodings, each init-key
case, validation errors with redaction, a failing init and its rollback, a
successful init with delivered keys, secret, root path and environment, and
the second init. Status and body were compared byte for byte (the random
`error_id` of a 500 aside).

Differences, on purpose or not yet:

- Python never applies `allow_cors_origins` delivered at init (its CORS
  middleware is built at boot; the feature map's
  `F03.init-delivered-cors-origins` records the bug). actor-box applies
  them.
- `/v1` routes answer 501 after init; their OpenAI-style auth comes with
  the gateway.
- A JSON string with a lone surrogate escape (`"\ud83d"`) decodes to
  U+FFFD; Python keeps the surrogate. Bodies in UTF-16 or UTF-32 (which
  Python's `json` detects) are refused as not UTF-8.

## F04 reads, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`.
`scripts/fixtures/gen_conversations_http.py` builds each scenario's
conversations directory with a real Python server in process: conversations
are created through `POST /api/conversations` with a placeholder model and
no initial message (no LLM is called), renamed, tagged and archived through
the API, then changed on disk the ways a later run or damage changes them
(statuses, a run's `Metrics` built with the SDK, a `Skill`, MCP servers,
unparsable or invalid `meta.json`, a missing or unparsable
`base_state.json`, an unknown status, stray folders, files and symlinks).
Every entry's mtime is set to a distinct whole second, the directory is
recorded byte for byte, and a second server, started on it (its startup
scan), answers the read requests. `test/actor_box/conversations_http_test.exs`
lays the directory down again (bytes, modes, mtimes, symlinks) and requires
the same status, content type and body, key order included. The `:python`
test has the Python server (`check_conversations_reads.py`) and actor-box
read the same freshly laid-down directory and compares every answer.

`ConversationInfo` is not hand-written: `StoredConversation`,
`ConversationState`, `ConversationInfo`, `ConversationPage` and every model
under them (agents, LLMs, condensers, critics, confirmation policies,
security analyzers, workspaces, metrics, secret sources, ...) are in
`priv/python/settings_models.json`, generated by `gen_settings_schema.py`,
and validated and dumped by the same engine as the settings. The custom
validators they carry are ported in `ActorBox.Settings.Validators` (agent
system-prompt fields, the security-analyzer prompt flag, retired
`enable_browser`, ACP project skills, endpoint-less stored MCP servers,
pre-currency metrics, the accumulated token usage, condenser bounds and
streaming, cost and threshold checks). An item is composed as Python does:
the state validated (secrets decrypted with `OH_SECRET_KEY`), dumped with
`use_snapshot` (each usage's metrics as a snapshot, secrets redacted), the
metadata's fields laid over it, validated again as `ConversationInfo`
(so a redacted LLM key reads as `null`), then trimmed of skills, stripped
of `extra_headers` for a reader, and given its `runtime_info`.

The catalog follows `ConversationService`: folders named other than 32
lower-case hex digits, and symlinks, are skipped; an unreadable
`meta.json` (or one naming another id) is a broken-metadata item dated by
its file's mtime (or the state's), titled when the text still has a string
`title`, and logged; a state that cannot be composed is a broken-state
item, shown only without a status filter, and 404 or `null` when asked for
by id. `meta.json` is read once per start; `base_state.json` changes are
seen through its signature (Python's mtime in nanoseconds and size;
actor-box adds a SHA-256 of the bytes, as Erlang's mtime has whole
seconds, so a same-size rewrite within a second is still seen; a status filter re-reads changed statuses, and
a composed item is cached until its state changes).

Not matched:

- Python resumes a conversation whose stored status is `running` at
  startup (crash recovery: it becomes `error` and gets a recovery event).
  That needs the agent loop; actor-box lists it as `running`.
- `current_effort` and `available_efforts` come from the SDK's model
  features (LiteLLM metadata plus the SDK's rules), which are not ported:
  `priv/python/reasoning_effort.json` records the SDK's answer for every
  model name the catalog and LiteLLM know (`gen_reasoning_effort.py`, no
  base URL, no network). An explicit `supports_reasoning_effort` capability
  override wins; a model name it does not list offers no effort, and a
  custom `base_url` or a proxy's own model info is not consulted.
- A router LLM (`llms_for_routing`) and its `extra_headers` are not ported;
  it reads as a plain LLM. `AgentContext` does not load user or public
  skills on validation (the response trims skills by default anyway).
- A broken entry's timestamp comes from the file's mtime in whole seconds
  (Erlang's file information has no nanoseconds); Python shows its
  microseconds.
- The scan runs on the first request for a conversations directory rather
  than at startup; conversations created here before it are in it either
  way.

## F04 lifecycle, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`.
`scripts/fixtures/gen_conversations_lifecycle_http.py` sends 126 requests
in 6 scenarios to an in-process Python server (the sixth, agent profiles,
is described in "Launching an Agent Profile" below): creating conversations
(from `agent_settings` with a placeholder model, from a raw `agent`, with
tools, MCP servers, an agent context, tags, budget, confirmation policy,
security analyzer, secrets, observability fields, a child in the parent's
workspace), reusing an id (200) and an archived one (410), every create
refusal (422 bodies: validation, two agent sources, tags, the runtime,
parents), patching title, tags and budget (same values again, nulls,
unknown fields, every refusal), the final response, archiving (twice,
unknown), deleting (live, archived, a parent, unknown), the same after a
restart on a directory set up by another server, encrypted secrets, no key
and signed tokens (a reader gets 409 for a conversation that is not
loaded, 403 for every write). After each request the conversations
directory is compared with the one before and the changed files (text and
mode) recorded. Times, event ids and Fernet tokens are normalized in
answers and files alike; conversation ids are fixed by the requests.

`test/actor_box/conversations_lifecycle_http_test.exs` replays them: same
status, content type and body (key order included); and after each request
the whole normalized directory must be what Python's was, file by file:
`meta.json` (a new `updated_at` on every `PATCH`), `base_state.json`
(`exclude_none`, secrets redacted or encrypted), `archived.json`, and the
event log (`event-NNNNN-<id>.json` with each `ConversationStateUpdateEvent`
and `PauseEvent`, parents stamped as the SDK stamps them, the
`.eventlog-len-N.marker` and `.eventlog.lock`), plus `.owner_lease.lock`,
with their modes. The `:python` live test has actor-box create and patch,
the Python server read, patch, archive and answer on the same directory,
then actor-box read Python's files, append to its event log and delete, and
Python see the result (`check_conversations_lifecycle.py`).

The request models (`StartConversationRequest`, `UpdateConversationRequest`)
are generated from the SDK like the rest, and their validators ported
(`_normalize_agent_source`, `_require_agent`, the tag, observability and
launch-addition checks, the blank title). The agent is launched as
`launch.py` launches it: `OpenHandsAgentSettings.create_agent` (tool set
for this runtime, built-ins folded into `include_default_tools`, the
summarizing condenser with its `max_tokens` from the model's context
window, recorded per model in `priv/python/launch.json` by
`gen_launch_data.py`, the critic), then `finalize` (`current_datetime`,
`load_memory` from the server settings, launch additions, experimental
tools). `tool_module_qualnames` adds the module of each server-registered
tool the agent uses (`launch.json` again).

What lives in memory is kept as Python keeps it: a conversation created or
woken by a write stays loaded (20 minutes idle, `conversation_idle_ttl_seconds`)
with its secrets' values, so its next state save writes the request's and
the agent context's secrets into the registry, and a reader's
`agent_final_response` answers for it (409 otherwise). After a restart a
redacted LLM key is unset, and a saved state no longer carries it, as in
Python.

Not matched:

- `owner_lease.json` is left out of the comparison. Python holds the lease
  for as long as a conversation is loaded (45 s TTL, renewed meanwhile);
  actor-box claims it around each write and holds it, renewed every third
  of the TTL, while a run goes (same file, payload, `flock` and takeover
  rules, the dead-owner check by pid and process start time). A Python server therefore can take
  over a conversation actor-box has loaded; actor-box then reads the state
  again (its cached state is dropped when `base_state.json` changed).
- 501 instead of Python's answer: an `initial_message` for an agent the
  run cannot drive yet (see F05: MCP servers with OAuth, tool parameters, a
  model with no recorded features and no `base_url`, images), ACP agents (and ACP agent profiles),
  subscription LLMs. Worktrees: see "Conversation worktrees" below.
  `OH_RUNTIME_LAUNCHED_PROFILE`, plugins and credential
  bindings are not applied at launch; prompt and agent hooks answer 501
  (see "Hooks" below). Agent profiles: see "Launching an
  Agent Profile" below.
- Projects are off: a `project` tag is an ordinary tag. With the inbox on,
  its attention tags are refused at create and kept by a `PATCH`, as in
  Python; nothing else of the inbox is ported.
- The models do not know `OpenHandsUUID`: `meta.json`'s `id` and
  `forked_from_conversation_id` are written as hex by the lifecycle itself.
- Header-supplied observability fields that fail validation answer 422
  with the body's error shape, not the header adapter's.
- Context windows of `openhands/` (proxy) models were not recorded (the
  generator could not reach the proxy); such a condenser gets no
  `max_tokens`.
- Webhooks are not called.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_launch_data.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/launch.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversations_lifecycle_http.py > $ACTOR_BOX/test/fixtures/conversations_lifecycle_http.json
```

## Launching an Agent Profile, how it was run

OpenHands Experimental (Canvas) starts every local conversation with
`POST /api/conversations` carrying `agent_profile_id` (the active or the
picked profile), and with it `agent_launch_additions`
(`system_message_suffix_append`, `llm_profile_ref` for a model picked on
the home page, invoked skills), its three `client_tools` (`canvas_ui`,
`launch_child_conversation`, `request_secret`), `worktree: true`,
`autotitle: true` with `title_llm_profile`, the confirmation policy,
`max_iterations`, `stuck_detection`, a `clientsource` tag, every saved
secret as a relative `LookupSecret`, `user_id`, and the first message as
`initial_message` (read from `buildStartConversationRequest` in
`src/api/agent-server-adapter.ts` at `enyst/openhands-experimental@8ec5d48`).

Ported as `launch.launch_source` and the SDK's `launch.resolve` and
`finalize` do it (`ActorBox.Conversations.ProfileLaunch`,
`ActorBox.Conversations.ClientTools`, `ActorBox.Conversations.Launch`):
the profile found by id; its LLM profile, or the one the launch picks
(`selected_llm_profile_ref` or the UI's `llm_profile_ref`, which must be
one `available_llm_profile_refs` offers), loaded with its provider
connection applied, `stream` on and the picked reasoning effort; the
server's MCP servers filtered by `mcp_server_refs`; the meta-profile and
the LLM profiles it routes to; the settings `_build_openhands_settings`
builds (an `AgentContext` with the skill catalog, `load_project_skills`
and the profile's suffix and `disabled_skills`, the persona, tools with sub-agent scope, the
condenser, the critic with the server's key), then `create_agent` and the
launch-time fields as for `agent_settings`. `meta.json` records
`launched_agent_profile` (id, revision, `secret_refs`, `integration_refs`
and the picked LLM profile) and only the secrets `secret_refs` allows. The
client tools are registered as the SDK registers them (unique names, not a
server tool, one schema per name for the life of the process) and become
`Tool(name, params={"spec": ...})`; the run declares them to the model with
the client's schema (`security_risk` unless `readOnlyHint`, `summary`). A
relative `LookupSecret` URL is joined to `OH_INTERNAL_SERVER_URL`
(`mix actor_box.serve` sets it from the bound address, as Python's
`__main__` does), else `http://127.0.0.1:8000`.

Recorded: the lifecycle recorder's "agent profiles" scenario (31
requests; stores laid down as files with fixed ids): a launch of a basic
profile (default tools, every MCP server, `meta.json` and
`base_state.json` byte for byte), reused, read back; secret, tool, MCP and
integration scoping with a persona, a no-op condenser and the critic; an
LLM profile, an effort, a suffix and skills picked at launch; the UI's
`llm_profile_ref`; a meta-profile (an explicit `max_tokens: null`
condenser); an LLM profile on a provider connection; the UI's whole
request; a worktree in a repository with no commit; and every refusal:
an unknown id (404), picked refs that disagree, an LLM or effort picked
for an ACP profile, an LLM the profile does not offer, dangling LLM
profile and MCP server, a dangling meta-profile and a meta-profile routing
to a missing LLM profile (422 with the dangling lists), a lost provider
connection (422), a corrupt LLM profile and an agent profile that does not
validate (500, `Could not load ...`), a profile together with an agent,
and the client-tool refusals (a server tool's name, a name twice, another
schema for a registered name, parameters that are not an object). And one
run in `gen_agent_run_http.py` ("launched from an agent profile, as the UI
sends it"): the UI's request with a first message, through the system
prompt event (client tools, profile suffix, launch suffix, the
`LookupSecret` in the secrets section) and the streamed Chat Completions
request to the first agent reply.

Not matched:

- Skills (see "Skills"): ambient plugins (installed, user or project
  plugin directories) answer 501 when the agent gets ready; organization,
  sandbox and registered-marketplace skills are not loaded.
- 501: an ACP agent profile, a profile with more than one LLM route
  (`available_llm_profile_refs` naming others, or `all` with several saved
  profiles: a `RouterLLM`), marketplaces the conversation would auto-load
  (`settings.marketplaces` trusted, `auto_load`, without a token), a
  subscription LLM profile.
- A client tool whose schema has a property named `kind` or starting
  with `_` (the SDK keeps it under an alias) stops the run with
  `NotImplementedError`; calling other client tools is ported (scenario
  42).
- A profile's MCP servers reach the agent; stdio, Streamable HTTP and
  SSE servers run (F05), and one with OAuth is refused (501), so such a
  launch is created but its first message is refused.
- Store locks: a busy agent-profile or LLM-profile store answers 503
  (`Agent profile store is busy`, `LLM profile store is busy`), as in
  Python's code; checked by an ExUnit test, not against a recording, and
  `F21.launch-store-busy` was not run again under the harness.

## F05, how it was run

Recorded at `enyst/openhands-agent-server@99d282b` (SDK 1.67.0, LiteLLM
1.108.3). No model key exists in the sandbox, so
`scripts/fixtures/gen_agent_run_http.py` points the conversation's LLM at
a fake OpenAI-compatible server (`openai/fake-model`, `base_url` on
127.0.0.1) that answers each `POST /v1/chat/completions` with the next
reply of a script (JSON or a server-sent event stream; a reply can be held
until a `release` step) and records every request: method, path, the
headers that say something (`content-type`, `accept`, `authorization`,
`http-referer`, `x-title`, `x-litellm-session-id`) and the body text as
sent. Forty-nine scenarios on an in-process Python server (`autotitle` off
but in 37 to 41):

1. a conversation created with an `initial_message`, its reply, a second
   message with `run` (non-ASCII text), the final response each time, and
   `/run` on a `finished` conversation (nothing happens);
2. an empty reply with `num_retries: 0`: `LLMNoResponseError`, its stats
   recorded;
3. `num_retries: 1` with an empty reply and a text reply scripted: one
   attempt only, `LLMNoResponseError` (`num_retries` counts the attempts
   in all, tenacity's `stop_after_attempt`);
4. `num_retries: 2` and `temperature: 0`: an empty reply (900 prompt
   tokens) then text (700): two stats updates in a row (900, then 1,600),
   the reply, and the retry sent at `temperature: 1.0`;
5. an empty reply then a 401: the empty reply's stats, then
   `LLMAuthenticationError`;
6. an HTTP 200 with `choices: []` then text: metered, retried
   (`LLMNoResponseError`), the text delivered; and (7) the same with one
   attempt: `Response choices is less than 1. Response: ...`;
8. an empty reply cut off by the token cap (`finish_reason: "length"`),
   then text: not retried; the empty agent message (one blank text part),
   the corrective nudge (an `environment` `MessageEvent`), a second step
   whose request carries `{"content": "", "role": "assistant"}` and the
   nudge, then the text and `finished`;
9. a reasoning-only reply (`reasoning_content`, `content: null`) then
   text: the agent message keeps `reasoning_content` (no content parts),
   the nudge, the next step; and (10) the same streamed, the reasoning in
   `reasoning_content` deltas;
16. `/interrupt` during the retry wait after an empty reply (900 prompt
    tokens; the reply held, then released, the wait 3 s): the stats
    update (900) was written when the reply came, then `paused` and the
    `InterruptEvent`; no second attempt, 3.5 s later still;
17. `/pause` during the retry wait: the stats update (900), `paused` and
    the `PauseEvent`; the retry still goes after the wait, its stats
    (1,600), the reply and `finished`, as for a pause during the call;
18. a reply of thinking blocks only (`message.thinking_blocks`, as LiteLLM
    passes them through for an OpenAI-compatible provider: a signed
    thinking block with an extra key, a redacted one, an unsigned one) and
    one attempt: not no response; the agent message keeps the blocks
    (`ThinkingBlock`/`RedactedThinkingBlock`, the extra key dropped, no
    `signature` key when unsigned), the nudge, and the next request sends
    them back as `thinking_blocks` after the role (`"signature": null`
    for the unsigned one), then the text;
19. thinking blocks in stream deltas: LiteLLM's OpenAI stream drops them,
    so the reply is no response (`LLMNoResponseError`);
20. a streamed reply cut off by the token cap whose role delta has no
    `content` key: LiteLLM's stream assembly gives `content: ""`, so the
    agent message has one blank text part; the nudge, then text;
11. a message with `run: false` and then `/run`, both sockets listening,
    the browser tools on, `temperature` and `top_p` set;
12. a streamed reply priced per token (`input_cost_per_token`,
    `output_cost_per_token`);
13. messages sent on the events socket and on the session socket;
14. `/pause` while the model call is held: the conversation is `paused`
    with a `PauseEvent` at once, the step still ends and leaves it
    `finished`, as Python does;
15. `/interrupt` while the call is held: `paused` with an `InterruptEvent`,
    the held answer dropped; then pause when paused, unknown ids on
    `/run`, `/pause` and `/events`, and a message with no content;
21. a `finish` call with a thought, a `summary` and `security_risk: LOW`:
    the `ActionEvent` (the summary kept, the risk `UNKNOWN` with no
    analyzer, the stored call's arguments re-dumped with `json.dumps`),
    the `FinishObservation`, `finished`, the final response; then another
    message and a text reply whose request carries the assistant tool
    call and its tool message;
22. `think` (the agent's tools set to `file_editor` and `think`);
23. `task_tracker` in one reply: view with no list, a plan of three
    (status aliases `in-progress` and `completed`, non-ASCII, notes on two
    lines), view, a plan refused by validation (pydantic's text,
    `validation_errors`), finish; `TASKS.json` as `json.dump(indent=2)`;
24. `file_editor`: 13 calls in one reply (view of a directory and of
    ranges, create, `str_replace`, insert, `undo_edit`, relative paths
    against the workspace, `~`), then text;
25. the file editor's errors and limits over two replies (27 calls): every
    error text, CRLF and a latin-1 file kept as they were, a binary file,
    a file over 10 MB, a file too long to show whole, a read-only file, a
    directory of 300 files cut in the middle;
26. eleven malformed calls in one reply: arguments that are not JSON,
    raw control characters, a JSON array, an unknown tool, the
    `str_replace_editor` alias, `file_editor` with no command (inferred,
    or refused), missing and invalid fields, a blank summary, a list sent
    as a JSON string;
27. two calls with a thought and reasoning (one assistant message with two
    tool calls in the next request), then `finish` followed by a create:
    the create's `ActionEvent` is logged but the call runs only when the
    next message starts a run, before the model is called, and the user
    message moves after the batch's results in the request;
28. a `terminal` call with the terminal registered without an executor:
    `Error executing tool 'terminal': Tool 'terminal' has no executor`
    (classified `internal`), and the run goes on.
29. the terminal (Python's default local setup: tmux installed, so a pane
    pool on the per-server `TMUX_TMPDIR`), 17 calls over three replies:
    output and the working directory and exit code its prompt reports,
    `cd` and `export` kept by the next call, a failing command (exit 2,
    its stderr), ANSI colours dropped by the pane and non-ASCII output,
    two commands on two lines refused, a Python list literal answered
    with the hint, an empty command and `C-c` with nothing running, an
    escaped `\;` (doubled on its way to the shell, so the echo stays in
    the output), 6,000 lines (cut at 30,000 characters, then cut again
    for the model with the whole text saved under the conversation's
    `observations/`), 15,000 lines (past tmux's 10,000-line history: the
    first prompt scrolled off, "Showing the last N lines"), `reset` with a
    command (the environment and directory gone), `reset` alone, `reset`
    with `is_input` (a `ValueError`: an `agent_action` `AgentErrorEvent`),
    then text;
30. the terminal's timeouts: `read -p` with no new output for 30 seconds
    (the soft timeout, exit code -1), its answer sent with `is_input`;
    a hard timeout (`timeout: 1`) with output so far, then an independent
    command (the running one interrupted first, as the pool does); a hard
    timeout then an empty command that waits for it to finish; `sleep 60`
    cut by `C-c` (exit 130, "CTRL+C was sent"); then a command in the same
    shell;
31. a conversation secret: the command that names it gets an `export`
    first, its value is masked as `<secret-hidden>` in the output, and in
    every string of the observation (the stored `command` too), as
    `mask_secrets_in_model` does for every tool.
32. a streamed reply of two tool calls: `think`, whose first delta has an
    empty name and a later one `think`, and `task_tracker` with no
    argument text. As LiteLLM's `stream_chunk_builder` assembles them (the
    last nonempty id and name of each index, missing arguments `{}`), the
    thought is logged and the task list viewed, then streamed text.
33. the terminal: a function whose header (`say_hello()`) and body
    (`{ echo hello; }`) are on two lines, accepted as one command, then
    called (`hello`); then `sleep 6`, and during it a writer's
    `events/search` (the first event, the latest `ActionEvent`) and
    `events/count`: the count is the one before the command's result,
    as the history is read without waiting for the state lock the step
    holds; then a pause, answered at once with the status still
    `running`, that lands when the step ends (`paused` and the
    `PauseEvent` after the command's result, no further model call);
    then a message with `run` resumes it to a text reply.
34. launched from an agent profile, as the UI sends it: Canvas's whole
    `POST /api/conversations` (agent profile, client tools, a first
    message, streaming) through the system prompt event to the first
    agent reply (see "Launching an Agent Profile, how it was run").
35. launched from an agent profile with delegation: the profile's
    `task_tool_set` is scoped to its own tools (`sub_agent_scope`), so
    the `task` tool the model is offered lists the sub-agents those
    tools cover (bash-runner, code-explorer, general-purpose; not
    web-researcher, which needs the browser).
36. skills from a profile, the workspace and keywords: a user AgentSkills
    skill (with a keyword, inline commands), a legacy knowledge skill and
    one the profile disables, from the profile's catalog; `AGENTS.md` and
    a project skill from the workspace (loaded when the agent gets ready,
    the state's agent updated); the repository context and the available
    skills in the system prompt, `invoke_skill` attached; the first
    message's keywords adding both skills' knowledge (`extended_content`,
    `activated_skills`); three `invoke_skill` calls (a rendered skill with
    its commands run, an escaped one and a failing one, and the footer; a
    project skill, its directory relative; an unknown skill); a second
    message whose keyword was already activated, and two `file_editor`
    creates: the first observation gets a project path rule, the second
    (an error) does not.
37. an automatic title from the first message: the title request (no
    tools, not streamed) answered with a `<think>` block and spaces, the
    title saved in `meta.json` with its stats logged; a second message asks
    for none.
38. the title request fails (HTTP 500): a `ConversationErrorEvent` with
    LiteLLM's text, and the message cut to 50 characters as the title.
39. a conversation created without a message, titled after its first one
    through the stored `prompt` template; the model's long title cut.
40. `title_llm_profile`: the title asked of a saved LLM profile (its own
    `temperature` and token cap), the template without the message
    placeholder getting it appended.
41. a title profile with a usage id of its own: titled, its answer not
    metered (the conversation never registered that usage id).
42. client tools (`client_tools`, run by the client): a call with every
    JSON Schema type the SDK maps (lax coercions: `"3"` to 3, 2 to 2.0,
    `"yes"` to true; an enum not enforced; `summary` kept and
    `security_risk` dropped) and a read-only tool with no parameters, both
    acknowledged (`ClientToolObservation`, "Tool call dispatched to
    client."); then two refused calls (a missing required property, a
    fractional integer and an extra key; a string for an array), each
    keeping the tool call as the model sent it; then the event search,
    and each action by id (an unset optional field is `null` there,
    left out in the search).
43. client tools that declare their own `summary` (an integer, a string):
    the advertised field is the tool's as its model renders it (type,
    items, description), not the SDK's summary; the event's summary is the
    tool's string trimmed (the action keeps it as sent), else the default.
44. an MCP server's tools (`mcp_config`, a stdio server in Elixir,
    test/support/mcp/stdio_server.exs): its four tools follow the
    default tools in the system prompt (`MCPToolDefinition`, the server's
    tool as `mcp.types.Tool` keeps it, annotations with their defaults, a
    read-only tool without `security_risk`); calls with a summary, a lax
    coercion (`"3"` to 3), an image result (`image_urls`), an error
    result (`is_error`), a null argument (dropped) and parameters named
    `kind` and `_count` (passed as they are); a call with an
    unknown argument refused (`MCPEchoAction`); then the event search and
    each action by id.
45. two MCP servers, one that does not start (a missing command): the
    other's tools are named `tst_echo` and so on (the prefix counts every
    enabled server, started or not), and a call by that name runs.
46. an MCP server beside a disabled one (`enabled: false`): the disabled
    one is not started and does not count, so the tools keep their own
    names.
47. a message sent under a `message_id`, then again: saved once (other
    content under the same id, or the id as 32 hex digits, changes
    nothing); sent again with `run` while it is the latest event the agent
    reads, it starts the run, and once answered it starts none; with a
    later message saved after it, the conversation idle again, it starts
    none either, and that later one sent again with `run` starts it; an id
    that is no UUID is a 422;
48. an `initial_message` with a `message_id`: the saved event has that id,
    and sending it again after the run starts nothing;
49. a saved message sent again while its run's terminal command runs: the
    answer comes at once (a `quick` step, under a second on both sides),
    not after the command, and so do a refused body (a text item with no
    `text`) and an id that is no UUID (422), and a new message (parked,
    as `LocalConversation.send_message` parks one while a step holds the
    state lock, and saved when the step ends, once even when sent twice,
    before the next model call reads it); then the same id with image
    content: saved
    already, so its content is not read (images are not ported, but the
    resend is a 200).

The gate and lookup scenarios follow (see "The credential gate, how it
was run" and "Lookup secrets at run time"); the last one recorded is the
session socket's inbound reader:

- a message on the session socket while the run's terminal command
  holds the state lock (`session_socket.py` reads the client's frames
  from the start, while subscribing waits for the lock): the message is
  parked and the socket reads on, so a refused frame sent after it gets
  its `error` frame before the command ends; the `sync` frame and the
  replay come once the step ends, through the parked message's save, and
  the next model call reads it. The snapshot lands between the step and
  the next call because the state lock is first come first served, as the
  SDK's `FIFOLock` is (`ActorBox.Conversations.StateLock`): the waiting
  socket goes before the run takes the lock again.

Message authors (the last scenario of the file, with an issuer key
configured and tokens signed for each step with a test-only key both sides
share): the signed-in member who creates a conversation with a message,
posts one, or sends one on the session socket is its `author` (id and
name, from the token; a token without a name saves only the id). An agent
(subject `member:agent:...`) that names an outside person in
`X-OpenHands-On-Behalf-Of` (`id=slack%3AU123&name=Dana`, read as
`parse_qsl` reads it) posts as that person. The header is read on every
`/api` route (`access.with_on_behalf_of`): anyone but an agent gets 403,
an id that is not `platform:...` (or names a member or a conversation) or
a blank name 422. The write log keeps the person as `on_behalf_of`, and the
conversation a caller without a subject names in `X-OpenHands-Conversation`
as `conversation`; its lines are ASCII, as `json.dumps` writes them. A
second scenario parks two messages while the run's command holds the
state lock, a member's on the session socket and an agent's for an outside
person over HTTP; both keep their authors when the step saves them, on
disk and in a replay from `after_seq=-1`.

A message for an outside person with `run` while a step waits for
confirmation is saved, then answered 409 (`approve_pending=False`); a
resend gets the same 409, and a member's message approves the step.

Confirmation mode, against four recorded Python runs:

- `AlwaysConfirm`: the actions, then `waiting_for_confirmation`, then the
  stats; the run ends there. `POST .../events/respond_to_confirmation`
  with `accept` runs the waiting actions first and goes on; a second
  accept is a success that starts nothing. A reject sets `idle` and gives
  each waiting action a `UserRejectObservation`, which the next run reads.
  A body without `accept` is 422; an unknown conversation 404
  `Conversation not found: <id>`.
- `ConfirmRisky` with the `LLMSecurityAnalyzer`: the risk comes from the
  model's `security_risk` argument (a `readOnlyHint` tool is `UNKNOWN`),
  the stats come before the `SecurityAnalysisEvent`, and an invalid risk
  refuses the call as the SDK does. `POST .../confirmation_policy` sets the
  policy with a `confirmation_policy` state update; a threshold of
  `UNKNOWN` is 422. A cold wake (a restart) sets the policy and analyzer
  stored at creation again, as `EventService.start` does, so a policy set
  over the API lasts until then. `respond_to_confirmation` looks the
  conversation up before it validates the body (404 first); the policy
  route validates first (422 first).

The server's run capacity (`max_concurrent_runs`, 10 by default), against
a recorded Python run with a capacity of 1: while one conversation's run
holds the slot, accepting a waiting step, `/run` and a new conversation
get 429 `Conversation run limit reached. Retry the request later.`
(nothing is created); a message with `run`, over HTTP or a socket, is
saved and then refused (`Message saved, but the conversation run limit was
reached. Retry POST .../run without resending the message.`, a
`ServerErrorEvent` on the socket, after the message's events). A run holds
its slot until its process ends, re-runs included, as a chained run keeps
its permit; a create and its first run share one slot, and a run that
ends by starting another for a message that came meanwhile hands its slot
over (a second recorded scenario). `max_concurrent_runs` is validated when
the config loads, laxly as pydantic does (`"1"` is 1; 0, null or `"x"`
stop the server from starting). A request whose history ends with the
assistant (a message saved during the model call) gets the SDK's
request-only user turn, `_ensure_trailing_user_message`.

`POST .../security_analyzer` sets or clears (`null`) the analyzer, with
a `security_analyzer` state update (a cleared one has no `value` while the
conversation stays loaded, as the SDK's event cache serves it; read from
disk after a restart it is `{}`); a non-object body is
`model_attributes_type`, as FastAPI validates bodies. A conversation's
`updated_at` follows its events in memory (`_EventSubscriber`, any event
but a state update), which detail, batch and search read (and sort by), and
reaches `meta.json` with the next save, at the latest when the
conversation is closed: evicted by the sweep, met idle before it, or the
server stopping (a recorded scenario: a message without a run puts the
older conversation first, before and after a restart). The close-time
save writes only that time, and only over an older one, onto `meta.json`
as it is then, under the state lock and the lease as every metadata write
is, so another server's rename survives it; a lease another live server
holds refuses it, as Python's write guard does. Python holds the lease
while a conversation is loaded, so another server cannot change its
state meanwhile; actor-box claims it per write, so another server can, and
the activity time not saved yet is then saved onto that server's
metadata before the stale entry is let go.

Not ported: the `PatternSecurityAnalyzer` and the
`PolicyRailSecurityAnalyzer` (a run under either ends `error` with
`NotImplementedError`). Both read commands with tree-sitter-bash.

The title's answer waits for the agent's request and the agent's answer
waits for the title (the fake model tells the title request apart by its
system prompt and answers it from a script of its own), so the two calls
cannot interleave.

The retry scenarios wait one second between attempts (`retry_min_wait`
and `retry_max_wait` 1, `retry_multiplier` 0); 16 and 17 wait three.

After each step the conversations directory and the scenario's
workspaces (`{root}/ws/...`, written before the server starts; bytes as
base64, files over 1 MiB as size and SHA-256) are compared with the ones
before (a step that starts a run is recorded with the next step that
waits for it). A snapshot is taken, on both sides, once no event append is
half done: each events directory has one `.eventlog-len-N.marker` naming
its event count (a stats update appended during the snapshot once left a
passing marker in a recording). The recorder normalizes as the other fixtures do (root, LLM
URL, times) and numbers UUIDs and 32-hex ids (`attempt_id`) by first
appearance, so ids line up across files, frames and answers; latencies
and cost timestamps become placeholders.

`test/actor_box/agent_run_http_test.exs` serves the same script
(`ActorBox.Test.FakeLLM`) and replays every step through the router and,
for sockets, a Bandit listener: the same status, content type and body;
the same frames, text for text; the same files after each step (the system
prompt event, the messages, every state update, `base_state.json` with its
stats, `meta.json` with the `initial_message` and `run: false`, the markers
and locks, modes included); and at the end the same LLM requests, body
text byte for byte (key order, compact separators, non-ASCII kept, the
tool declarations). `owner_lease.json` is left out, as in F04.
`test/actor_box/agent_run_test.exs` covers what the recording does not
show: a failing model (`LLMBadRequestError`), a rejected key
(`LLMAuthenticationError`, the SDK's sentence), a call to a tool that is
not ported (`switch_llm`: `NotImplementedError`, after the stats),
`/run` while running (409), a message with `run` during a run (the run
takes another step), the lease held while running and released after, a
conversation stored as `running` loaded as `error`, pydantic's float
format. The `:python` live check runs the recorder on the Python server
again and replays its fresh recording on actor-box.

The agent's data is generated from the SDK (`gen_agent_data.py`,
`priv/python/agent_data.json`): the system prompt template's sections and
model-specific variants, every registered tool's `SystemPromptEvent` entry,
Chat Completions declaration and prompt guidance (with the working
directory as a marker), the built-in tools, the delegation tools as a
scoped launch declares them (one entry per set of offered sub-agents,
with each registered sub-agent's tools), and the model features the
SDK computes for each verified model and for an unknown OpenAI-compatible
one. `ActorBox.Agent.Prompt` and `ActorBox.Agent.Tools` assemble the prompt
and tools from it; `ActorBox.LLM` holds the request side: a
provider-neutral call (`ActorBox.LLM.Call`), adapters behind
`ActorBox.LLM.Adapter` (Chat Completions done; Responses and Anthropic
Messages declared, answering `NotImplementedError`), `:httpc` with TLS
verification against the OS trust store, the SDK's retry policy, and the
metrics (`ActorBox.LLM.Metrics`). The retry policy as recorded:
`num_retries` is the number of attempts in all (0 and 1 are one attempt);
rate limits, server errors, timeouts, dropped connections and
no-response answers (`LLMNoResponseError`: no choice, or a choice with no
text, tool calls, reasoning or thinking blocks and not cut off by the
token cap) are retried; after a no-response answer at temperature 0 the
next attempts are sent at 1.0; every attempt the model answered is
metered when it is answered (`Telemetry.on_response` and the stats
callback fire inside the retry boundary): its stats saved and the stats
update logged before the retry wait, in order, whether the call then
succeeds or fails (an authentication error included). An interrupt during
the wait stops the run there (`paused`, `InterruptEvent`, no further
attempt); a pause during the wait lets the retry go on, as a pause during
the call does. A reply with no visible text (reasoning or thinking blocks
only, or blank and cut off by the token cap) is logged as the agent's
message (blank text kept as one part, a streamed reply's content always
text, `reasoning_content` and the thinking blocks kept) with the SDK's
corrective nudge, and the run takes another step; the next request sends
that message as `content: ""` (blank parts dropped), its thinking blocks
as `thinking_blocks`, with `reasoning_content` only for a model whose
features say `send_reasoning_content`. `test/actor_box/llm/client_test.exs` covers the
retry count for 0 and 3, the temperature after other errors, an answer
reported before the retry wait, thinking blocks (an invalid one is
`LLMResponseError`), streamed content with tool calls, and the message
shapes. `ActorBox.Conversations.Run` is the run:
one process per running conversation, the model called without the state
lock, pause and interrupt landing mid-call.

Not matched:

- The `stats` update is appended by a worker thread in Python, usually
  right before the agent's reply and sometimes after `finished`.
  actor-box always writes it right after the model answers, or, for a
  reply with tool calls, after the reply's `ActionEvent`s and before the
  first result (where Python's lands once the batch releases the state
  lock); the recorder records a scenario again (up to 8 times) until
  Python's order is that one, and says so.
- The retry policy's other stops are not ported: a provider
  `Retry-After` longer than `retry_max_wait` (Python stops retrying), the
  timeout budget (twice the per-attempt `timeout`) and its message, and
  the API-key refresh on a 401. The temperature bump reaches the request
  only where the model takes sampling parameters (Python would also pass
  1.0 to a model whose sampling parameters are dropped; not recorded).
- LiteLLM counts the reasoning tokens of a streamed reply with tiktoken
  when the provider's usage gives none; actor-box records the provider's
  count only (0 then). The streamed reasoning scenario sends
  `completion_tokens_details.reasoning_tokens`.
- An invalid thinking block (a thinking block without text, a redacted
  one without data, another type) fails the call as actor-box's
  `LLMResponseError`; in Python it is pydantic's `ValidationError` from
  `Message.from_llm_chat_message` (not recorded). Secret masking of the
  agent's message (`_mask_secrets`, which drops a masked thinking block's
  signature) is not ported for text, reasoning or thinking blocks.
- Tools other than `finish`, `think`, `task_tracker`, `file_editor`,
  `terminal` and those named in their own sections below (`ask_user`,
  the project and mention tools, ...) are not run. The browser tools (and the terminal where tmux
  is not installed) fail each call as a
  Python tool without an executor does (an internal `AgentErrorEvent`,
  the run goes on); a call to any other tool (`switch_llm`, ...) ends the run `error` with `NotImplementedError` before its events
  are logged, after the call's stats. Calls run one after another, as
  with the SDK's default `tool_concurrency_limit` of 1. The task tracker
  reads `TASKS.json` at each call where Python keeps the list in memory
  from when the agent started (the same unless something else writes the
  file). Confirmation mode and the LLM security analyzer act (see
  "F05, how it was run"); the other analyzers, the critic, `ends_turn` tools and iterative refinement do not
  act. Command hooks do (see "Hooks" below).
- The file editor's binary check is binaryornot's own (translated
  decision tree, extension and signature lists, Python's CJK codecs as
  tables). A file that is neither UTF-8 nor cp1252 is read as latin-1, as
  the tool reads it; the `charset_normalizer` guess the tool tries first
  is not ported, so a file it would read in another encoding (a Big5 or
  Shift-JIS one, say) shows differently.
- Tool calls in a streamed reply are assembled by index as LiteLLM's
  `get_combined_tool_content` does (the last nonempty id, type and name,
  argument pieces joined, `{}` when none came, an index without both an
  id and a name dropped); scenario 32 records a late name and a call with
  no argument text. Images in tool results are dropped from
  the request (vision is off for the recorded model); a model with vision
  would get them in Python. The SDK's `grep` fallback without `rg` or
  `grep` on the path (a Python script) is not ported.
- Autotitle: see "F05, automatic titles".
- A failed call's class follows LiteLLM's status branch and the SDK's
  mapping: 400 and 422 `LLMBadRequestError`, 401 `LLMAuthenticationError`,
  408 and 504 `LLMTimeoutError` (retried), 429 `LLMRateLimitError`, 500 and
  503 `LLMServiceUnavailableError`, 502 `BadGatewayError` (retried), 404
  `NotFoundError`, any other `APIError`; a 400 or 422 whose text reads as
  an authentication failure is `LLMAuthenticationError` (a 403 or 404
  keeps its class). A 4xx or 502 whose text names a content filter
  (`content_policy`, `content filtering policy`, `output blocked by
  content filtering`) is `LLMContentPolicyViolationError`: the agent
  appends the SDK's "rephrase" user message and the run goes on, and a
  title call falls back to the first message. A 2xx answer LiteLLM
  refuses is its `InternalServerError` (status 500), so
  `LLMServiceUnavailableError` and retried: a body that cannot be decoded
  in the encoding `json.loads` detects (UTF-8, UTF-16 or UTF-32, a BOM
  dropped) or is not JSON, JSON that is not an object, an object
  without a list of `choices`, a choice without a message and role. The
  text is LiteLLM's; for a body that does not decode it differs between
  the agent's async call and the title's sync one, as in Python. Not
  matched: for a malformed choice Python's text carries a traceback, and
  actor-box says only `Invalid response object`, and a bad UTF-16 or
  UTF-32 body has a shorter codec message; an answer carrying an
  `error` object is not treated specially. An empty `choices` list is
  still `LLMNoResponseError`. Retries follow `transient_error_condition`: the
  retried classes or a 408, 409, 429 or 5xx status, never an exhausted
  quota (`insufficient_quota`, `usage_limit_reached`, a spent budget). The
  text is LiteLLM's when the error body carries a message, else
  `HTTP <status>: <body>`. Context-window and malformed-history errors
  are told apart and handed to the condenser (see "the condenser" below);
  budgets (`max_budget_per_run`) do not act. Stuck detection
  does (`ActorBox.Agent.StuckDetector`, see "Stuck detection" below).
- A tool executor that raises gives what `ParallelToolExecutor._run_safe`
  gives for unexpected exceptions: an `AgentErrorEvent` "Error executing tool '<name>':
  <message>" classified `internal`, and the run goes on. The message is
  the Elixir exception's, so it differs from whatever Python raises in
  the same spot.
- Only what the recording shows is checked byte for byte: an
  `openai/` model on a custom `base_url`. Reasoning effort, prompt caching
  (`cache_control` markers, which `caching_prompt` adds for Anthropic
  models), `extended_thinking`, Azure's `max_tokens`, `litellm_extra_body`
  and `extra_headers` follow the SDK's `select_chat_options` as read, not
  recorded. LiteLLM's price table is not ported: a cost is recorded only
  from the provider's `usage.cost` or explicit per-token prices.
- Responses and Anthropic Messages (models whose features say
  `uses_responses_api`, `anthropic/` models) answer `NotImplementedError`
  at run time; a provider other than `openai` needs a `base_url`.
- Streaming is read whole: no `progress` frames on the session socket and
  no token callbacks; the reply arrives as one event, as in Python.
- A message's image content, a message from another conversation sent
  over a socket (`sender_conversation_id`; `POST .../events` and a create's
  `initial_message` take it), MCP servers with OAuth and tools
  with parameters answer 501 (or a `NotImplementedError` frame on a socket) before
  anything is logged. A signed-in member's `author` is not recorded on the
  message.
- `:httpc` does not read `HTTPS_PROXY`; a model behind a proxy is not
  reached.
- MCP (stdio, Streamable HTTP and SSE servers): a conversation's servers
  start when its agent first gets ready, side by side, each given 30
  seconds, and stop when it is archived or deleted. Each connection
  probes `server/discover` first (not on SSE) and falls back to
  `initialize` with protocol 2025-11-25. Not ported: the one-second
  startup budget (Python's slow server joins after the
  `SystemPromptEvent`; actor-box waits for it), the 2026-07-28 protocol
  itself, `tools/list_changed`, secrets
  expanded into a call's arguments (they are masked in its output, as with
  every tool), and OAuth (the `/api/mcp/oauth` routes answer 501).
  `POST /api/mcp/test` is ported (see "the MCP server probe" below), and
  so are servers added to one conversation (see "F19, MCP servers added
  to a conversation" below).

### F05, the terminal

Which backend: Python's `TerminalExecutor` uses a tmux pane pool when tmux
is installed (it is here, 3.4) and a subprocess pty otherwise; the agent
server's lifespan sets `TMUX_TMPDIR` to a per-server directory
(`$TMPDIR/openhands-agent-server-<pid>`) when it is unset, and reclaims
stale sockets at start. `ActorBox.Tools.Terminal` drives tmux the same
way (`ActorBox.Tools.Terminal.Tmux`: the same tmux commands with the same
arguments, one tmux process each, as libtmux runs them), so the pane
echoes, wraps (256 columns), keeps history (10,000 lines) and is captured
(`capture-pane -J -pS -`) as in Python, and the session controller
(`TerminalSession.execute`: polling at 20 ms rising to 0.5 s, the PS1
JSON block between `###PS1JSON###` and `###PS1END###`, the echo stripped,
the query filter, the soft timeout of 30 s, the hard timeout, the
continuation prefix, `reset`, the heredoc completion boundary) and the
pool (`_execute_pooled`: one pane per conversation for sequential calls,
the unfinished pane for follow-ups, an independent command interrupting
an unfinished one) are ported line by line. The shell's environment is
the server's, sanitized as the SDK does (no session keys, secret key or
model keys; `AI_AGENT=openhands`; a UTF-8 `LC_CTYPE` when no locale names
UTF-8), without the `erl` launcher's `BINDIR`, `ROOTDIR`, `EMU` and
`PROGNAME`. A conversation's tmux server is killed when it is deleted or
archived and when actor-box stops (`ActorBox.Tools.Terminal.Sessions`,
which also owns `TMUX_TMPDIR` and the stale-socket cleanup).

The SDK reads commands with tree-sitter-bash (the multiple-commands
refusal, the `\;` escape, the heredoc boundary);
`ActorBox.Tools.Terminal.Bash` is a scanner for the same structure,
checked against tree-sitter's answers on 167 commands
(`test/fixtures/terminal_bash_cases.json`, `gen_terminal_bash.py`; quotes,
substitutions, comments, compound commands and groups across lines,
function definitions whose body comes on a later line (`name()` and
`function name`; a group, a subshell, `[[ ]]`, `(( ))` or an `if` as the
body, a loop or `case` there a parse error, as tree-sitter-bash reads
it), line continuations, operators at a line's end, heredocs, parse
errors).
tree-sitter reports parse errors for more inputs than the scanner does;
such inputs fall back the way Python's helpers do (`echo f()` on one
line and more on the next is one such input: Python sends it whole,
actor-box refuses it as two commands).

The state lock during a call: Python's step holds the conversation's
state lock while its tools run (`arun` releases it only for the model
call, secret lookups and stop hooks), and so does actor-box's. Python's
event reads (`search_events`, `count_events`, `get_event`) read the
`EventLog` without that lock; so do actor-box's: while a run is going
here, a writer's `events/search`, `/count`, `/{event_id}` and batch get
only touch the loaded conversation (the idle timer) instead of waking it
under the lock, so they answer during a long command (a unit test times
them during `sleep 4`, and scenario 33 records the count). A pause while
the step's tools run is parked as Python's `_park_or_lock_state` parks
it (`ActorBox.Conversations.Run.park_pause_or_lock/2`): answered at once,
applied when the batch ends, before the next model call. So is a message,
sent on `POST .../events` or on the session socket (scenario 49 and the
session socket's scenario). Waiters take the lock in arrival order, as
with the SDK's `FIFOLock`.

Normalized in the recording, and why: the host name and user the prompt
reports (`{hostname}`, `{username}`) belong to the machine; a
file created with the default mode reads `"{0o666-umask}"` (the recorder
pins its umask to 022; the replay compares with its own umask's default,
since the BEAM cannot set its umask). Pinned rather than normalized, on
both sides: every scenario runs in the same fixed directory,
`/tmp/actor-box-qa-run` (`ROOT` in the recorder, `@root` in the replay;
removed and made again for each scenario, not under TMPDIR, which may be
any length), so a long output is cut at the same point on every machine,
a root piece the cut leaves is the same text (only the whole root reads
`{root}`), and a saved long output's hash name
(`terminal_output_<sha8>.txt`, the hash of the output with its working
directory and interpreter) is recorded as it is. The recorder holds an
flock on `/tmp/actor-box-qa-run.lock` for its whole run and the replay
holds it for each scenario (through util-linux `flock`; without one, as
on macOS, runs are not kept apart), so two runs on one machine wait for
each other. In `pinned_env` (recorder) and `pin_env/1` (replay): the
interpreter the prompt reports, which is part of the text a long output
is cut from and hashed, is an empty executable `{root}/bin/python` put
first on PATH; HOME is an empty
`{root}/home`, so no `~/.bashrc` runs; the locale is C.UTF-8; TMUX and
CDPATH are unset. No command prints a host's own text: the escaped `\;`
step runs `echo x; echo y\;echo z` (no command-not-found message, which
Ubuntu's `command_not_found_handle` words differently), and the failing
command is a subshell that writes its own message and exits 2 instead of
`ls` on a missing file. The replay passes under umasks 022, 002, 027 and
077, as a non-root user, with a long TMPDIR, with another `python` first on PATH and with a
`command_not_found_handle` in `/etc/bash.bashrc`. No timing is normalized: every recorded output is settled when
Python reads it (the timeouts' outputs are what was printed before the
timeout). A heredoc is not in the recording: the boundary command is
typed ahead while the heredoc runs, and whether its echo lands before or
after the output (a blank line once the echo is stripped) depends on
timing in Python's own runs.

Not matched or not ported: the subprocess and PowerShell backends;
terminal tool parameters (`no_change_timeout_seconds`,
`max_observation_wait_seconds`, `env`, `username`, `shell_path`); the
foreground timeout cap (`OH_RUNTIME_IDLE_TIMEOUT_SECONDS`); an interrupt
during a terminal command (Python sends Ctrl+C to the panes; actor-box's
interrupt waits for the state lock the step holds, so it lands after the
call, at the run's next model call or its end); the
recovery after a shell that exits or kills tmux answers with the SDK's
recovery text and a fresh pool but is not recorded; calls run one at a time,
so a second pane (parallel calls) never opens. The `/api/bash/...`
routes and their `bash_events` belong to the agent server's own command
service (`BashEventService`), which the agent's terminal does not write;
see "The bash routes, how it was run".

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_data.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/agent_data.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_run_http.py > $ACTOR_BOX/test/fixtures/agent_run_http.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_file_editor.py > $ACTOR_BOX/test/fixtures/file_editor_cases.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_terminal_bash.py > $ACTOR_BOX/test/fixtures/terminal_bash_cases.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_binaryornot.py > $ACTOR_BOX/lib/actor_box/tools/binary_check.ex
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_cjk_codecs.py > $ACTOR_BOX/lib/actor_box/tools/cjk_codecs.ex
```

### F05, automatic titles

`ActorBox.Conversations.AutoTitle` ports `AutoTitleSubscriber`,
`schedule_auto_title` and the SDK's `title_utils`: after a user message with
text, a conversation with `autotitle` and no title gets one in the
background (one at a time), from `title_llm_profile` when it loads, else
the agent's LLM; the answer loses `<think>` blocks and is cut to 50 code
points; an empty answer, the ACP sentinel or a failed call fall back to the
message, and a failed call also logs a `ConversationErrorEvent`. An answer
is metered when the LLM's usage id is one the conversation registered (the
agent's, or a title profile sharing it; scenario 41 has one with its own)
and logged as a stats update without saving the state, as Python's
telemetry callback does. The title goes to
`meta.json` with a new `updated_at`, and to the search catalog.

An HTTP error from the model now reads as LiteLLM's exception does for an
OpenAI-compatible endpoint (`litellm.InternalServerError:
InternalServerError: OpenAIException - <message>`), when the error body
carries a message, and its class (and so its retries) follows LiteLLM's
status branch (see "Not matched" under F05 above); the checks LiteLLM makes
on the error's text before that branch are not ported.

Not matched: a title profile that fails to load for another reason than
a missing file or a bad value ends Python's job without a title; here it
falls back to the agent's LLM.

### F05, MCP servers over HTTP

The test MCP server (`test/support/mcp/stdio_server.exs --http PORT`)
also serves Streamable HTTP at `/mcp` and the older SSE transport at
`/sse`, and logs every HTTP request it receives. The recorder and the
replay start it on port 47811 for the two scenarios "an MCP server over
Streamable HTTP" (a bearer token and an extra header; the server answers
401 without the token) and "an MCP server over SSE". Both compare the
events and the POSTs the server received, in order: method, path, the
headers that matter (`accept`, `authorization`, `content-type`,
`mcp-protocol-version`, `mcp-session-id`, `x-test`) and the JSON body. That
covers the `server/discover` probe before `initialize` (not on SSE), the
session id, which only the answer to `initialize` sets, and the
negotiated protocol version on every later request. The GET stream,
which Python opens after the handshake and tries twice a second apart,
and the closing DELETE depend on timing. They are checked by an ExUnit
test instead (`test/actor_box/mcp/remote_test.exs`), together with the
transport inferred from the URL and the headers each `auth` strategy
gives.

Not ported: OAuth (refused with 501), the 2026-07-28 protocol (a server
that answers the probe as a modern server is skipped with a warning),
the per-server `timeout` and `sse_read_timeout`, stream resumption, and
redirects. A redirect is not followed. Python follows one on the same
origin and drops the configured headers off it.

`POST /api/mcp/test`, the probe the UI's "Add custom server" dialog runs
before it saves a server, has its own section below.

The client also has ExUnit checks against the same server in its other
modes. Its writes go in order: the tools are listed only once the
`initialized` notification's POST is answered. A tool call's streamed
response counts when it arrives, not when the server ends the stream. A
server that gives no session id gets no GET stream and no DELETE.

### F05, the MCP server probe

`POST /api/mcp/test` (`ActorBox.MCP.Probe`) connects to one candidate
server, lists its tools, optionally calls one tool the caller names, and
closes the connection. `scripts/fixtures/gen_mcp_test_http.py` records
the Python server's answers in 5 scenarios (55 requests) and
`test/actor_box/mcp_test_http_test.exs` replays them, requiring the same
status and JSON body. The MCP server is the test server, over stdio and,
for one scenario, over HTTP on port 47813 (`MCP_TOKEN` set, so a request
without the token is answered 401). With `$MCP_EXTRA_TOOLS` set, the test
server also offers `getenv` and `sleep`, which the probe uses to read back
a substituted value and to time out a tool call. The other scenarios'
tool lists are unchanged.

The request is validated as `MCPTestRequest`, generated into
`priv/python/settings_models.json` like the settings models. That covers
the `type` union, a `type` taken from `transport` or inferred, the
refused top-level `authentication`, `auth` next to an `Authorization`
header, and the bounds on `name` and `timeout`. A blank name is the
default `test-server`. The recording covers 16 refused bodies.

Then, as in Python:

- Encrypted `env` and `headers` values are decrypted with the server's
  cipher.
- `${NAME}` references are expanded from the saved secrets, then the
  server's environment, then the reference's default. A reference that
  nothing resolves fails the probe ("No secret named ..."), all such names
  sorted. A value that is invalid once expanded fails it with the error
  locations only.
- Every value substituted is masked as `<secret-hidden>` in the error and
  in the tool's text, in each form text can echo it: literal,
  JSON-escaped, `+` for a space, percent-encoded. An environment value is
  masked only from 8 characters, and a Basic credential also in its
  base64 form. Errors then go through `redact_text_secrets`
  (`ActorBox.Redact.text_secrets/1`).

The failures and their kinds follow the Python stack:

- `connection`: fastmcp's "Client failed to connect: ...", for a command
  that is not found (`[Errno 2] ...`), a working directory that cannot
  be entered (`[Errno 2]`, `[Errno 20]`), and a server that cannot be
  reached (httpx's "All connection attempts failed").
- `timeout`: the connection and listing take longer than `timeout`. The
  message names the server.
- `unknown`, "MCPError: ...": a JSON-RPC error, including the MCP SDK's
  stand-ins for a rejected POST ("Server returned an error response",
  "Not Found" for a 404 before a session exists, "Session terminated"
  after one), "Connection closed" for a server that exits, and a JSON-RPC
  error from the tool call.
- `unknown`, "HTTPStatusError: ...": an SSE stream that is refused.
- `unknown`, "ValueError: ...": a URL that is not HTTP(S).

A tool call that times out, a tool that is not advertised, and an
in-band error are reported in `tool_result` and do not fail the probe.
The same error texts now come out of the conversations' MCP client, in
its log lines and in a failed tool call's observation.

Not ported: OAuth servers (501, like `/api/mcp/oauth/*`), the probe's log
lines, and a secret store that cannot be read (Python reports it as its
`OSError`; here the text of the error differs).

### F05, skills

The skill loading layer (`ActorBox.Skills`) ports the SDK's
`skills/skill.py` and `skills/utils.py`, plus the public and user tiers of
the server's `skills_service.py`:
- `SKILL.md` (AgentSkills) and legacy `.md` skills, with their triggers
  (keyword, task, path), inputs, resources, `.mcp.json` and validators.
- Third-party files (`AGENTS.md`, `.cursorrules`, `CLAUDE.md`, ...), nested
  ones included.
- User skills (`~/.agents/skills`, `<persistence>/skills`,
  `microagents`, installed skills) and project skills.
- Public skills: a clone of the extensions repository, kept with git
  under `<persistence>/cache/skills` as Python keeps it, or
  `EXTENSIONS_PATH`; `OH_PUBLIC_SKILLS_ENABLED=false` turns them off.
- `to_prompt`, and `discover_profile_skills` with
  `discover_public_skill_names`.

Frontmatter goes through a YAML parser written for this purpose
(`ActorBox.Skills.YAML`), which matches PyYAML's safe loader. No
dependency was added for it.

How it is checked (`gen_skills.py`):
- 437 YAML documents (every frontmatter in the extensions repository, plus
  edge cases), compared with PyYAML's result.
- Loader runs over prepared trees: precedence, duplicates, disabled and
  invalid files, truncated descriptions, the marketplace filter, triggers,
  prompts, and the git cache against a local bare repository.
- The 77 public skills at a fixed commit, compared byte for byte.

Wired into the run:
- A profile launch's catalog is `_select_skills` over the user and public
  skills.
- Project skills are loaded once per process when the agent gets ready,
  ahead of same-named context skills, with the deny-list applied. The
  state's agent is updated, which logs a `ConversationStateUpdateEvent`.
- `_partition_skills` and the model-family gate decide the
  `<REPO_CONTEXT>` and `<SKILLS>` sections.
- `InvokeSkillTool` is attached when an AgentSkills skill can be invoked.
- `get_user_message_suffix` adds keyword knowledge to a user message once
  per skill (`activated_knowledge_skills`).
- A path rule (a `PathTrigger` skill) is added to the first observation
  of an action whose `path` in the workspace it matches
  (`activated_path_rules`).
- `invoke_skill` renders a skill: inline commands run through
  `/bin/sh -c` in the working directory, with a 10 s timeout and a 50 KB
  output cap. The invoked name goes into the state's `invoked_skills`.

Agent-run scenario 36 checks this against Python.

Not ported:
- Ambient plugins (they answer 501).
- Registered-marketplace skills (`auto_load` registrations answer 501).
- YAML that PyYAML accepts but this parser refuses (`!!binary`, complex
  keys, `!!set`/`!!omap`/`!!pairs`, `%` directives); such a skill fails to
  load.

## The /api/skills routes, how it was run

`skills_router.py`: `POST /api/skills` (sandbox, public, user, org and
project skills merged), `GET /catalog`, `POST /sync`, `GET
/marketplace`, and the installed skills (`POST /install`, `GET
/installed`, `GET`/`PATCH`/`DELETE /installed/{skill_name}`, `POST
/installed/{skill_name}/refresh`). Recorded on the Python server in
process (`scripts/fixtures/gen_skills_http.py`,
`test/fixtures/skills_http.json`, 4 scenarios) and replayed by
`test/actor_box/skills_http_test.exs`; the root, `installed_at`, commit ids
and an organization clone's temporary folder are normalized, nothing
else. The installed skills folder (its `.installed.json` included) is
compared at the end of each.

1. merged skills and the catalog: user skills from `~/.agents/skills`,
   `<persistence>/skills` and `microagents`, an untracked installed skill
   (listing it writes `.installed.json`, as Python does), project skills
   overriding a user skill by name, a missing project folder, the
   `work_hosts` sandbox skill (only `WORKER_` URLs), organization
   repositories (`git clone --depth 1`: `skills/` first, then new names
   from `microagents/`, a later repository winning a name, a failed clone
   skipped), `load_org` off, registrations without `auto_load` or with
   registered marketplaces off, body errors (a union `bool | list[str]`
   field, a list, no body), the catalog with each skill's origin.
2. installed skills from local folders: install, the 409 on a second
   install, a ref, a `repo_path` (escaping or missing: 400), a missing
   folder (400), no SKILL.md or a name unlike its folder (422), no
   description, unparseable sources and GitHub shorthands (400), body
   errors (`min_length`); list, get, enable and disable (path and body
   errors together), a forced reinstall keeping `enabled`, refresh (a
   source gone: 400, the copy kept), skills copied in by hand (discovered,
   or skipped when misnamed), a tracked folder removed (dropped on the next
   list), uninstall.
3. installed skills from git repositories (`file://` URLs): a subfolder,
   its sibling from the cached clone (updated without a ref: fetch, then
   reset to the branch), the first again (409), refresh after an upstream
   commit, a subfolder at a branch and its refresh on the remembered
   branch, a branch that differs from main (its refresh follows the
   branch, not main), a missing ref then a refresh, a repository root (named after
   the repository, copied with its `.git`), a missing branch, repository
   or subfolder (400).
4. sync and the marketplace with the public extensions off, and the
   installed routes with no installed folder.

Differences, not recorded:

- Loading registered marketplaces' skills answers 501. (The marketplace
  catalog with the public catalog on is recorded separately: "The public
  marketplace catalogs, how it was run".)
- `sync` with the public extensions on runs the same strict refresh of
  `<persistence>/cache/skills/public-skills`, not recorded here (it needs
  the network).
- A `MarketplaceRegistration`'s `repo_path` checks are not applied to
  request bodies.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_skills_http.py > $ACTOR_BOX/test/fixtures/skills_http.json
```

## The /api/plugins routes, how it was run

`plugins_router.py`: `POST /api/plugins` (the locally available plugins:
user folders, enabled installed plugins and project folders), the installed
plugins (`POST /install`, `GET /installed`, `GET`/`PATCH`/`DELETE
/installed/{plugin_name}`, `POST /installed/{plugin_name}/refresh`) and
`GET /marketplace`. Installed plugins and installed skills share one port
of the SDK's `InstallationManager` (`ActorBox.Extensions.Installation`).
Recorded on the Python server in process
(`scripts/fixtures/gen_plugins_http.py`, `test/fixtures/plugins_http.json`,
4 scenarios) and replayed by `test/actor_box/plugins_http_test.exs`; the
root, `installed_at` and commit ids are normalized, nothing else. The
installed plugins folder (its `.installed.json` included) and the
`PLUGIN_DATA` folders made are compared at the end of each (those by name:
their hash is of a path under the random root, so `cache_path_samples`
pins `get_cache_path` on fixed paths instead).

1. available plugins: both formats. Claude Code: `.plugin/plugin.json`
   before `.claude-plugin/plugin.json`, a manifest inferred from the folder
   name, an author string, a manifest that is not JSON, has a BOM, is a
   list, lacks `name` or has a wrong type (skipped); `skills/` (its own
   `.md` files and subfolders' `SKILL.md`, not deeper files, a README, a
   bad SKILL.md skipped, a symlink out of the plugin denied, sorted by
   source), a root `SKILL.md` plugin, commands (`<plugin>:<command>`, the
   description fallback, a null or numeric description as Python's `str`,
   `Readme.md` and `.MD` kept, `README.md` skipped), the file listing
   (`.git` pruned, a symlinked folder not entered, a symlinked file
   listed). Agent Plugins: `$schema` required and pinned, unknown fields
   and a non-object `extensions` dropped, the name pattern and length,
   `keywords` types, `dev.openhands` commands and `entry_command`; its
   `mcp.json` making `PLUGIN_DATA` only for usable stdio servers (an
   invalid document, an escaping command or cwd, a reserved env name:
   none). Earlier user folders win a name, a project plugin replaces a user
   plugin in place, project folders of the working folder win over its git
   root's; body errors.
2. installed plugins from local folders: install, 409, a ref, a
   `repo_path` (escaping: 400), a missing folder or unparseable source
   (400), an invalid name (inferred or in the manifest) or broken manifest
   (422), an Agent Plugins plugin (its `PLUGIN_DATA` for the source and the
   copy), no manifest; list, get, enable and disable (path and body errors
   together), available plugins leaving out disabled installs and losing a
   name to a user folder, a forced reinstall keeping `enabled`, refresh (a
   broken source: 422, a source gone: 400, the copy kept), an installed
   copy that no longer loads (`skills` and `files` null), plugins copied in
   by hand (discovered, inferred, or skipped when misnamed), a tracked
   folder removed, uninstall.
3. installed plugins from git repositories (`file://` URLs): a subfolder,
   its sibling from the cached clone, refresh after an upstream commit, a
   repository root without a manifest (named after the repository, loaded
   from a copy without `.git` at any depth), its refresh, a missing branch
   or repository (400).
4. the marketplace with the public extensions off, and the installed
   routes with no installed folder.

Differences, not recorded:

- `POST /fetch` (the strict fetch; the UI does not call it) answers 501.
  The marketplace catalog with the public catalog on is recorded
  separately (next section).
- A plugin's hooks, agents and Claude Code `.mcp.json` are not read: no
  route shows them and they leave nothing on disk. Loading plugins into a
  conversation is not ported: a conversation that would load ambient
  plugins answers 501, now only when one actually loads.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_plugins_http.py > $ACTOR_BOX/test/fixtures/plugins_http.json
```

## The public marketplace catalogs, how it was run

`GET /api/skills/marketplace` and `GET /api/plugins/marketplace` with the
public catalog on (`ActorBox.Marketplace`, `ActorBox.Marketplace.Catalogs`).
Both read the clone of the public extensions repository
(`<persistence>/cache/skills/public-skills`). The recorder
(`scripts/fixtures/gen_catalogs_http.py`, `test/fixtures/catalogs_http.json`,
7 scenarios) patches `PUBLIC_SKILLS_REPO` to a local git repository at
`file://{root}/extensions`, and the replay
(`test/actor_box/catalogs_http_test.exs`) sets actor-box's
`:public_skills_repo` application env to the same; nothing else differs.

1. catalogs from the manifest (`.plugin/marketplace.json`): plugins first
   (a relative source resolved under the clone, GitHub and URL source
   objects as `<source>@<ref>/<path>` in the skills catalog, a plugin
   winning a name over a skill), standalone skills as written, an author
   string and extra fields; the plugins catalog keeping only `./plugins/`
   sources, with path, skills and files for a folder in the clone (null for
   one that does not load or is missing); `installed` after installing
   from the catalog's coordinates and after an uninstall; an upstream change
   hidden by the 300 s cache until `POST /api/skills/sync` clears both.
2. catalogs from the fallback `marketplaces/default.json`.
3. a manifest that does not validate and no fallback (empty, and an empty
   result not cached: a fallback committed later shows at once).
4. fallback files that do not validate (empty), or are a list (500, as
   Python's `{**data}` raises).
5. a manifest that is a list (500 on both, the fallback not tried: the
   same `{**data}` error escapes `Marketplace.load`).
6. an unreachable repository (empty).
7. a plugin source object of another type (500 on both, as Python's
   `resolve_plugin_source` raises).

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_catalogs_http.py > $ACTOR_BOX/test/fixtures/catalogs_http.json
```

## The bash routes, how it was run

`bash_router.py` at `/api/bash/...` (the server's own service, in
`OH_BASH_EVENTS_DIR`) and at `/api/conversations/{id}/bash/...` (the
conversation's, in its `bash_events` folder, with its workspace as the
default `cwd`), and the `/sockets/bash-events` socket. Recorded on the
Python server in process (`scripts/fixtures/gen_bash_http.py`,
`test/fixtures/bash_http.json`, 7 scenarios) and replayed by
`test/actor_box/bash_http_test.exs`; ids, times and the time prefix of
event file names are normalized on both sides, nothing else:

1. execute, then search and read: stdout, stderr and an exit code; a
   `cwd`; bytes that are not UTF-8; no output; the search with every
   filter (kind, command id plain and dashed, `order__gt`, both time
   bounds aware and naive, both sort orders), paging and an unknown page
   id, every parameter error at once, a limit over 100; get by id,
   unknown id, the batch (a JSON list in a GET body) and its errors.
2. start, stop and time out: a stopped command reports -15 and the output
   so far; stopping again succeeds, an unknown id is 404, a bad one 422; a
   timeout is -1 with the output before it (a `TERM` trap's own output is
   not read); clearing the events, twice.
3. request bodies and folders: the body errors (missing, wrong types,
   a list, invalid JSON, none), a timeout as text, extra keys; a missing
   folder, a file as `cwd` (the `OSError` text as the output's stderr),
   a missing program.
4. large output: 2.5 MiB of stdout and 1 MiB + 1 of stderr arrive as
   1 MiB-character `BashOutput`s, the last with the rest and the exit code;
   execute joins them.
5. encrypted events (`OH_SECRET_KEY`) beside plaintext files from before,
   a file that is not JSON, one that does not decrypt, an unknown kind and
   a hidden file: the readable ones are served, the rest skipped.
6. a conversation's service: the workspace as default `cwd`, a folder
   inside, outside and relative (422), its own events apart from the
   server's, unknown (404) and archived (410) conversations, a bad
   conversation id (only that error, as the binding fails first).
7. the socket: `resend_mode=all` and the deprecated `resend_all=true`
   resend the stored events; a command frame runs (its `BashCommand` and
   `BashOutput` come back); refused frames answer `BashError` (invalid
   JSON, a validation error worded as pydantic words it, a list, a binary
   frame); an auth frame is skipped.

Differences, not recorded:

- Python decodes each 8 KiB read on its own, so a character split across
  two reads becomes two U+FFFD; actor-box keeps the split bytes for the
  next read.
- A shell killed by a signal the server did not send reports 128+N (the
  port's exit status) where Python reports -N; a stop or timeout reports
  as Python does.
- stdin is closed (`/dev/null`); Python's commands inherit the server's.
- Not ported: the retention loop (`OH_BASH_EVENTS_RETENTION_SECONDS`), the
  `update_last_execution_time` idle tracking, and the scan semaphore.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_bash_http.py > $ACTOR_BOX/test/fixtures/bash_http.json
```

## F09, how it was run

Recorded at `enyst/openhands-agent-server@99d282b` with
`scripts/fixtures/gen_agent_run_http.py` (scenarios "switching the model
of a conversation", "... before the first run", "... while a turn is in
flight", "reposting the model of a conversation without a condenser" and
"reposting the model between turns, then another model under its usage id",
"switching to another model under its usage id while a turn is in flight"
and "reposting a model switched in mid-call before its first call"), replayed by `test/actor_box/agent_run_http_test.exs` against the
same fake model: every answer, file and LLM request must match.

What the replay pins down, as the SDK's `LocalConversation` does it:

- The registry is the loaded conversation's, in memory. A switch fills
  the slot of the LLM's usage id, the agent's other LLMs are registered,
  and a new usage id starts at zero in the stats. `switch_profile` caches
  the profile under `profile:<name>` at the first switch: switching to it
  again after the profile was edited installs the cached copy, until a
  restart.
- A switch before the agent is ready (before the first message in this
  process) adds LLMs to a registry that the stats have not subscribed to
  yet: their usage stays out of the stats (`stats` stays `{}` after the
  run) but is counted in the usage id's session. Re-registered once the
  agent is ready (the same usage id posted with another config), the
  session's counts show and keep counting. This is Python's behaviour,
  kept for parity.
- A condenser whose LLM had the agent LLM's config follows the switch,
  under its own usage id.
- A same-config switch reuses the registered LLM. With a mirroring
  condenser, the condenser gets a new copy sharing the LLM's private state,
  which the LLM's first call settles: the switch is a state update when the
  condenser's old copy was taken before that call (or is its own LLM), and
  not when it was taken after. Without a condenser, only a changed config
  is one.
  A call counts for the LLM still registered under its usage id, not for
  one that a switch replaced while the call was in flight.
- Another model under the same usage id keeps counting in that id's
  ledger: the ledger keeps its `model_name`, and each latency, cost and
  token record names the model registered under the id when the call
  ends (the session's telemetry follows the latest LLM). A call that was
  in flight when the model was switched is labelled with the new model,
  as in Python, even though the old one answered it.
- A required field sent as `null` (`{"llm": null}`, `{"profile_name":
  null}`) is `missing` at that field, as FastAPI reads an embedded body.
- `switch_reasoning_effort` changes the active LLM through `switch_llm`.
  An explicit `null` is kept in `base_state.json` (written last), as
  LLM's serializer does. An effort the caller declared supported
  (`capability_overrides`) is sent after `tools`, as LiteLLM passes
  `allowed_openai_params`.
- `switch_llm`'s tool lists the saved profiles read when the agent's tools
  were made (once per process), not at each step.
- Canvas's conversation picker goes through the model router (below).
- A switch during a turn applies to the next LLM call. The call in flight
  keeps the usage id of the LLM that made it; its detail records take the
  label of the model registered under that id when it ends.

## The `/goal` loop

`POST /api/conversations/{id}/goal`, `/goal/stop` and `/goal/resume`
(Canvas's `/goal [--max N] <objective>`), recorded from the Python server
in thirteen scenarios of `gen_agent_run_http.py` whose names start with "a
goal" (`wait_goal` waits for the loop, then the run).

- The objective goes in as a user message with `sender: "goal"`; after
  each run the agent's own LLM judges the whole log's transcript (system
  prompt left out; no tools, not streamed, no session context; metered in
  the conversation's stats). The verdict is read as `_parse_verdict` reads
  it: unparseable is score 0, not complete.
- Each lifecycle point is a `ConversationStateUpdateEvent` with key
  `goal` (`GoalStatus`): `running` at the start and per round (with that
  round's verdict), then `complete`, `capped` or `interrupted`.
- A model router judges with the route it selects.
- A judge call out when the loop is stopped still finishes and is metered
  (Python's judge thread does); every one still out when the conversation
  closes is dropped ("two stopped judges out at a restart").
- A paused or failed run, a failing judge, `/goal/stop`, or a user's
  message (over HTTP or either socket) ends the loop as `interrupted` (the status logged before the
  message). `/goal/resume` goes on from the last status unless it is
  `complete`/`capped` (400 `no_resumable_goal`), with the resume prompt.
- Errors: empty objective 400, `max_iterations` under 1 422, an unknown
  conversation a bare 404, a loop or run going 409, a full server 429.
- The loop holds a run slot for its life and keeps the conversation
  loaded; closing it (archive, delete, server stop) ends the loop without
  a status, and the next wake marks a status left `active` as
  `interrupted`.
- A round that ends on a question for the user (`ask_user`, `GoalAsked`)
  stops the loop `interrupted` before the judge; the user answers, then
  resumes it. A message during a step's tool calls also ends the loop
  before it is parked; that path is not recorded (it needs a tool that
  blocks).

## The intelligent interface (experimental `intelligent_ui`)

Three scenarios recorded from the Python server (`gen_agent_run_http.py`):
"suggested replies from the helper model", "a message while the helper
model works" (Send answers while the helper call is held open; both the
recorder and the replay check that it overlaps) and "a failing helper
model".

- `GET`/`PATCH /api/settings/intelligent-ui`, `POST
  /api/settings/intelligent-ui/test` and `POST
  /api/conversations/{id}/suggested-replies` answer 404 "The intelligent
  interface is turned off" while the feature is off, before anything else.
  These routes are not in the OpenAPI document; the PATCH body is declared
  in `ActorBox.Contract` and validated against `IntelligentUIUpdate`
  (generated into `settings_models.json`).
- The helper is a saved LLM profile, called statelessly (usage id
  `helper:<purpose>`, 30 s timeout, one retry, `max_output_tokens`), never
  the conversation's model. Its spend and health are in `helper-usage.json`
  next to `settings.json` (seven days kept); two failures in a row hold it
  (`failing`) for ten minutes unless a test call works; today's spend at the
  daily limit pauses it.
- Suggested replies read the log newest first (400 events at most), answer
  nothing while the user spoke last, and are kept per agent message (256 at
  most, oldest dropped first), so asking again makes no call.
- Deliberate difference: overlapping requests for the same agent message
  share one helper call and one charge (Python makes one call per request).
  If the asking request dies, a waiting one asks in its place. Requests for
  other agent messages, and ordinary Send, never wait on it.
- Not ported: board summaries (`summarize_turn`, waiting on projects). A
  model's typical cost is known only for models in the recorded features
  table (Python reads LiteLLM's whole price list), else `null`.

## F06, the condenser

Three scenarios recorded from the Python server (`gen_agent_run_http.py`):
"a condenser summarizing the oldest turns", "compacting a conversation on
request" and "a condensation after the context window overflows".

- The LLM's view applies each `Condensation` (forgotten events dropped, a
  `CondensationSummaryEvent` with id `{id}-summary` placed at the summary
  offset) and notes a trailing `CondensationRequest`.
- `LLMSummarizingCondenser` acts before a step: softly when the view holds
  more than `max_size` events, hard after a request. It keeps `keep_first`
  events and the newest half, cut only where the SDK's manipulation indices
  allow (not inside a batch of tool calls, between a call and its result, or
  inside a tool loop that starts with thinking blocks), and asks its LLM
  with the SDK's `summarizing_prompt` (`priv/python/summarizing_system.txt`).
  A soft condensation that cannot be made is skipped; a hard one falls back
  to the SDK's hard context reset, then `NoCondensationAvailableException`.
- A context-window error from the model (`LLMContextWindowExceedError`) or a
  malformed-history error appends a `CondensationRequest` and continues when
  the condenser handles requests; otherwise the run fails with the error.
- `POST /api/conversations/{id}/condense`: 404 "Conversation not found",
  409 for no condenser or one that does not handle requests (the event
  service's wording), else a request and a condensation over the history
  before any action still waiting for its result, made at once under the
  state lock. A failed summary is a 500.
- Not ported: the condenser's token limit (`max_tokens`), and other
  condenser kinds acting (`NoOpCondenser` and pipelines are kept as data).

## F19, MCP servers added to a conversation

`POST /api/conversations/{id}/mcp` (`AddMCPServersRequest`, Canvas's "Add
MCP"), recorded at `enyst/openhands-agent-server@99d282b` by
`scripts/fixtures/gen_agent_run_http.py` (scenarios "adding an MCP server
to a started conversation" and "adding an MCP server before the first
message") with the test MCP server, and replayed. What it pins down
(`Run.add_mcp_servers`, `ActorBox.MCP.Sessions.start_added/3`, the SDK's
`LocalConversation.add_mcp_servers`):

- On a conversation whose servers have started (its agent got ready in
  this process), the new enabled servers start before the route answers
  200, and their tools are named `{server}_{tool}`, even as the agent's
  only server. A server that does not start is a 400 `Could not start MCP
  server <name>: <first line of the cause>` (secrets masked), the others
  started are closed, and nothing is added.
- Before that (no first message yet, or reopened after a restart), the
  servers are only recorded; they start with the others.
- 400 for a name the agent already has (`MCP server already exists:
  ['x']`), unless that server's startup failed (adding it again retries
  it), for `transport: "sse"`, and for an `ACPAgent`; 422 for a server
  without `command` or `url`, an unknown field, or a non-UUID id; 404 for
  an unknown conversation. A disabled server is stored, not started.
- An added server whose tool would take the name of one the agent has
  (a client tool, a built-in, another server's) is a 400 `Duplicate tool
  names found: {'x'}` (scenario "an added MCP server whose tool name is
  taken"), and two new tools sharing a name a 400 `Duplicate runtime tool
  names found: {'x'}` (`test/actor_box/mcp/sessions_test.exs`); nothing is
  added. Only the tools the agent's `filter_tools_regex` keeps are
  checked, as `add_runtime_tools` drops the others first.
- The agent's `mcp_config` gains the servers (a state update), and once
  the conversation has events their names join `runtime_mcp_servers`.
  When it is reopened, those servers' tools stay prefixed, and only the
  others count for the more-than-one-server prefix rule.
- Encrypted values in the body are decrypted with the server's key.
- A conversation's servers now also stop when it is closed (evicted, or
  the server stops), as Python's do.

Not ported: `${VAR}` expansion in the added servers (as for configured
ones) and OAuth servers (501).

## F09, the model router

`GET`, `PATCH /api/conversations/{id}/model_router` and `POST
.../model_router/routes`, recorded at `enyst/openhands-agent-server@99d282b`
by `scripts/fixtures/gen_agent_run_http.py` (scenarios "the model router
of a conversation" and "the model router when switching the model") and
replayed against the same fake model; the reader cases (not loaded 409,
archived 410, unknown 404, loaded 200) are in
`conversations_lifecycle_http.json`. Canvas's picker adds a saved profile
as a route, then pins it (`switchProfile`). Its composer offers "Add LLM
Profile" and "Add secret" only with both `conversation_configuration_additions_v1`
and `conversation_model_router_routes_v1`, which actor-box now advertises;
the additions capability's other route, `POST
/api/conversations/{id}/secrets`, is ported too (scenario "adding a profile
and secrets from the composer"): the sources join the state's secret
registry in place, so nothing is written (and `GET` does not show them)
until the next change, as in Python; a launched profile's `secret_refs`
gains the names. "Add MCP" also needs `conversation_mcp_install_v1`,
advertised with its route (see "F19, MCP servers added to a
conversation").

What the replay pins down (`ActorBox.LLM.Router`, the SDK's base
`RouterLLM`):

- An agent `llm` with `llms_for_routing` validates as a `RouterLLM`
  (`AgentBase._validate_system_prompt_fields`), with its coercions
  (`model` defaults to `router`, the legacy `routing_mode`) and checks
  (no empty route table, known route names, the selection's
  mode/route pairing), errors at the agent's location as pydantic gives a
  ValidationError raised in a validator. Another `router_name` is refused.
- Adding a route wraps a plain LLM under `base_route_name`; the profile
  is cached under `profile:<name>` like `switch_profile`'s. The route
  name defaults to the profile name when empty, as `or` does.
- A call goes to the pinned route, or the first in automatic mode, and
  the router remembers it in place (`last_selected_route_name`): no state
  update, saved with the next change. The agent update event that holds
  that router shows the route while the conversation stays loaded (the
  SDK's event cache shares the object), not after a restart.
- A mirroring condenser gets the router too, dumped as a plain LLM
  (`model: router`), since only the agent's `llm` and the routes are
  `SerializeAsAny`.
- `switch_reasoning_effort` needs a pinned route and changes that route;
  the conversation's effort fields follow the pinned route, none in
  automatic mode. `switch_llm` replaces the router with a plain LLM.

## F06 and F07, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`.
`scripts/fixtures/gen_conversation_events_http.py` sets up a store with an
in-process Python server: seven conversations created (no initial
message), patched (state updates logged), one archived; then the SDK's own
event classes appended with the SDK's `EventLog` at fixed times: a system
prompt with tools, user and agent messages (text, an image, extended
content, reasoning), terminal, file editor, think and finish actions with
their observations, an agent error, a conversation error and a pause.
Another conversation gets damaged files: an emptied one, a lost one (a hole
in the seqs), truncated JSON, an unknown `kind`, a stray file. A second
server on that store answers 6 scenarios, in order: 97 HTTP requests
(every search filter, both orders, paging with known, unknown and empty
`page_id`, aware, `Z`, date-only and epoch times, every refusal, count, get
of each event class, batch get by `GET` and `POST`, the damaged and archived
conversations, signed tokens: a reader reads the saved log, a writer wakes
the conversation) and 37 WebSocket sessions (operations `auth`, `send`,
`http` and `recv`, each `recv` recording every frame until a second of
quiet, and the close). After each step the conversations directory is
compared with the one before. Times and UUIDs that are not in the store
are normalized; the store's must come back exactly.

`test/actor_box/conversation_events_http_test.exs` lays the store down and
replays every step: the same status, content type and body; over a Bandit
listener, the same frames, text for text (key order and float format
included), and the same close code and reason; and the same files after
each step. Two Python sessions closed with 1008 before accepting (invalid
`resend_mode`, `after_seq`): a real server refuses that handshake with
403, and actor-box does. The steps whose answer depends on the time zone
(an aware or epoch filter is compared in naive local time) are skipped
when the test machine is not on UTC. The `:python` live check lays down
the same store, has actor-box log a state update and answer 11 reads and
replays, the Python server answer them, log its own and answer again, and
actor-box answer once more; every answer must agree
(`check_conversation_events.py`).

The events are the SDK's models as data: `gen_settings_schema.py` adds the
`Event` union to `priv/python/settings_models.json`, and every event is
validated and dumped by `ActorBox.Settings.Model` (search items without
nulls, get and batch with them, as FastAPI dumps a `response_model`). The
log is read as `EventLog` reads it: files sorted by index then id, seq the
on-disk index, the first file of an id wins, an unreadable file replaced by
a `ConversationErrorEvent` stand-in (`UnreadableEventFile`) that search and
the events socket skip and get, batch and the session socket return.

Not matched:

- A reader's frame is refused with `Forbidden` as in Python, and a
  non-JSON frame gets Python's `JSONDecodeError` for a text that does not
  start a JSON value (other decode errors have other messages in Python).
  A writer's frame is validated as a `Message` (pydantic's
  `ValidationError` text) and delivered with a run, as `POST .../events`
  delivers it (F05).
- The session socket's progress frames, its byte budget (1013
  `slow_consumer`, `frame_too_large`) and the subscriber limit come with
  the run. Each socket is one process; frames are sent as they come.
- The stand-in for an unreadable file carries the time it was read, as in
  Python; the fixture normalizes it.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversation_events_http.py > $ACTOR_BOX/test/fixtures/conversation_events_http.json
```

## F14, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`.
`scripts/fixtures/gen_files_http.py` drives the Python server in process
(`create_app`, FastAPI's TestClient) through 17 scenarios (283 requests).
Each lays down a fresh tree in a temporary directory: a home (`HOME`, so
`Path.home()`), the workspace root `srv/workspace` holding the
conversations, bash events and worktree directories, the persistence
directory (`OH_PERSISTENCE_DIR`) and the config file
(`OPENHANDS_AGENT_SERVER_CONFIG_PATH`), and a folder outside the root;
files with fixed mtimes, symlinks in, out and dangling, a FIFO, names with
spaces, quotes and non-ASCII characters. Scenarios move the workspace root
(to `/`, into the conversations directory, to a missing folder, through a
symlink, onto a file), change `HOME`'s spelling, make folders immutable
(`chattr +i`, the only way to refuse root a write) for the permission
errors, and create and archive conversations for the runtime aliases.
`test/actor_box/files_http_test.exs` lays down the same tree and requires
the same status, headers (sorted; `content-length` where actor-box sets
one) and body for every step: JSON with key order, text or bytes, a zip by
its entries in archive order. Afterwards the whole tree must be what
Python left (the server stores' own folders aside). The permission
scenario is skipped where `chattr +i` cannot be set.

The policy (`ActorBox.Files.Policy`) is `file_access.py`'s: the root and
the protected paths resolved as `Path.resolve()` resolves them, `HOME`
read on each request. The multipart parser (`ActorBox.Files.Form`) follows
python-multipart's decisions between a parse error and a quiet result
(leading CR/LF, a preamble, header tokens and limits, a part cut off by the
end of the body, the epilogue) and Starlette's own 400 messages, and runs
before authentication, as FastAPI reads a form body first. OS errors are
worded as `str(OSError)` (Linux errno numbers and glibc messages), with
the level `Path.mkdir(parents=True)` failed at.

Not matched:

- The ETag of a download is the MD5 of the file's bytes, not of the
  mtime and size (see "Static files"); `Last-Modified` matches only to
  the second.
- The trajectory zip has the same entries, order and bytes, but not the
  same container: Erlang's `:zip` stores small files, sets no Unix modes
  and writes DOS times from the archive's build, where Python's
  `zipfile` deflates every file and keeps each file's mtime and mode.
- A multipart body is read with a non-UTF-8 `charset` as Latin-1 (Python
  decodes any codec it knows); `application/x-www-form-urlencoded` is
  decoded with Plug's decoder rather than python-multipart's query-string
  parser (a field without `=` and the field limits are not checked).
- A `HOME` that is a file answers `favorites: []`; Python's `scandir`
  raises and the route answers 500.
- `update_last_execution_time()` is not kept: `server_info.idle_time`
  stays the uptime.
- Paths with exactly two leading slashes are resolved as one slash.
- The uploaded part is copied from a temporary file into place, as
  Starlette's spooled file is; a failure mid-copy truncates the target as
  Python's does (`F14.upload-atomic`).

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_files_http.py > $ACTOR_BOX/test/fixtures/files_http.json
```

## F15, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`.
`scripts/fixtures/gen_git_http.py` builds each scenario's repositories with
shell commands under a pinned git environment (author, committer, dates,
no system config, `HOME` in the root), so commit ids match on every
machine. It then records the Python server's answers in 3 scenarios (59
requests). `test/actor_box/git_http_test.exs` runs the same commands and
requires the same status and JSON body.

The scenarios cover:

- a repository with work in progress: an edit, a deletion, a staged
  rename (DELETED and ADDED), a staged addition, untracked files (one with
  a space and non-ASCII), a file that is not UTF-8, and a file with CRLF
  endings;
- the display base each case picks: HEAD without a remote, an unborn
  HEAD (the empty tree), a branch off a moved `main`, a fully pushed
  branch (its upstream skipped for the fork point with `origin/main`) and
  a dirty one (its upstream kept);
- a folder of repositories: its nested repositories' changes, prefixed;
- the per-file diff, both sides normalized as `"\n".join(splitlines())`,
  and the commit-scoped diff, read from git objects;
- the commit list with `has_more`, and one commit's changes, a root commit
  against the empty tree;
- the refusals: a missing `path` and parameter errors (422), an empty
  `path`, `ref` with `commit`, and unknown refs and commits (400 with
  git's command line); a folder that is not a repository has no changes,
  no commits and a null diff.

`ActorBox.Git` runs git as Python does: `subprocess.run(text=True,
errors="replace")`, so invalid UTF-8 is replaced and `\r\n` becomes
`\n`, with a 30 second timeout. The aliases at
`/api/conversations/{runtime_conversation_id}/git/...` bind the
conversation first, as the file routes do: an invalid id is a 422 with the
route's own parameter errors, an unknown conversation a 404, and a `path`
outside its workspace a 422. A reader gets git data only for a path the
file routes would serve. Every git read that gets past the parameter and
reader checks counts as activity for `/server_info`'s `idle_time`, as do
Python's other marks: a file upload, download or new directory, a bash
command started, executed or stopped, every conversation event but a state
update, a 30 second pulse while a run is in flight, and streamed model
text or reasoning as it arrives (at most every 30 seconds per loaded
conversation, as `_signal_stream_activity` throttles it), and a
change's `path` turns any backslash into `/`, as the SDK's `GitChange`
serializer does, even in a POSIX file name.

Not matched: git's own log lines. No recorded commit is dated in UTC: newer git prints `%aI` there as `Z`, older git as `+00:00`, so the answer depends on the installed git on both servers alike.

## F17, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`, like F18.
`scripts/fixtures/gen_workspaces_http.py` drives the Python server in
process through 29 scenarios (225 requests), each on a fresh persistence
directory, optionally seeded with a `workspaces.json` (or a folder of that
name); `test/actor_box/workspaces_http_test.exs` replays them and requires
the same status, content type and body (key order included), and
afterwards the same `workspaces.json` (mode and exact bytes, `indent=2`
with ASCII escapes) and entries under the persistence directory,
`.workspaces.lock` included. The request bodies and the file are
validated with the pydantic models as data (`WorkspaceItem`,
`WorkspaceParentItem`, `PersistedWorkspaces` and the two request models in
`priv/python/settings_models.json`), including `populate_by_name`: a field
is read under its alias first, then under its own name.

The store's directory is `OH_PERSISTENCE_DIR` when set, otherwise
`.openhands` next to the conversations directory (Python's
`ServerStores.workspace_dir`), not `~/.openhands` as for settings.

Not matched: a query string Plug cannot decode (a malformed `%` escape, or
escapes that are not UTF-8) is refused by the router's
`fetch_query_params` before any route runs, where Starlette decodes it
with replacement characters; this holds for every route, not only
`DELETE /api/workspaces`.

## F18, how it was run

Recorded at `enyst/openhands-agent-server@99d282b`, the commit OpenHands
Experimental pins since 2026-12-28 (`config/defaults.json`,
`agentServerSource.ref`). Both form schemas and every answer below are the
same at `325dc3d`, `637b267` and `d4fef85`, the pins before it; the
settings models are too, but for `SendMessageRequest.message_id`, new at
`99d282b`.
They differ from `d4ad53b`, where the contract files were first taken:
between the two, the server message queue was removed
(`SendMessageRequest` has no `delivery` field, so a conversation diff's
`initial_message` takes no delivery value), and the "Queue messages" experimental feature became client-only, with the
description that says so.

`scripts/fixtures/gen_settings_http.py` drives the Python server in process
(FastAPI's TestClient, the server's own `create_app`) through ten
scenarios, each on a fresh persistence directory: a session key with a
cipher (95 requests: GET in every `X-Expose-Secrets` mode, bad and blank
headers, sparse and invalid diffs, nested null deletes, misc merges, the
conversation diff, pointers that name nothing and pointer clears, the
agent-kind switch both ways, MCP create, patch and delete, secrets CRUD
with every name and value refusal, the experimental switches), no cipher
and no key, signed tokens (a reader loses the LLMs' `extra_headers`, and
is refused exposure, writes and secret values), corrupted files, files of
the wrong shape, an empty file, files under a lost key, and plaintext
files read under a cipher, and stored agent profiles that the id lookup
must pass over (another id, an invalid file name, corrupt JSON, a list, a
byte-order mark, an upper-case copy of the id), and stored LLM profiles
that `active_profile` activates (a plaintext key, a `.json` alias, a key
the cipher cannot read, the switch to an ACP agent).
`test/actor_box/settings_http_test.exs` replays
them against actor-box and requires the same status, content type and body
(key order included) for every request, and at the end the same
`settings.json` and `secrets.json` (mode 0600) and the same entries in the
persistence directory (lock files, and the empty profile folders Python's
stores create when a route touches them).

Normalized on both sides, because they differ from run to run: Fernet
tokens (random IV and time) become `<fernet:PLAINTEXT>` after decryption
with the scenario's key, the clock default
`agent_context.current_datetime` becomes `<now>`, and a 500's `error_id`
becomes `<error_id>`. The form schemas are compared byte for byte.

Then `launch --server-command` (see below), `doctor` (every check passes)
and `map run --file F18 --keep-going`.

Naming a stored agent profile through `PATCH /api/settings` or
`?agent_profile_id=` works since F21 (see below); the F18 harness run above
predates it, as it does F20. Python's experimental-feature
cache (keyed on the file's time and size) is not needed: actor-box reads the
file on every call. The telemetry consent refresh after a misc-settings
change is a no-op, as actor-box sends no telemetry.

## F20 and F23, how it was run

Fixtures checked at `enyst/openhands-agent-server@99d282b`, like F18. The
harness counts in the table come from fresh runs per family on both
servers at `637b267`, with no provider key on either (not rerun at
`325dc3d` or `99d282b`); the rest is the
differential suite below.

`scripts/fixtures/gen_llm_catalog.py` writes `priv/python/llm_catalog.json`
from the installed LiteLLM (1.108.3) with `LITELLM_LOCAL_MODEL_COST_MAP=True`,
so the catalog is LiteLLM's bundled model map, not the live one it fetches
by default (4255 entries bundled against 7722 live on 2026-12-23): the
providers, every supported model (3807), the SDK's verified models in order
and the ChatGPT subscription models. actor-box serves those lists; the
`provider` filter is a port of `extract_model_and_provider`. A Python
server with network access answers from the live map and lists more models.

`scripts/fixtures/gen_profiles_http.py` drives the Python server in
process, as for F18, through 22 scenarios (578 requests), each on a fresh
persistence directory: the catalog (every provider's filter, each list
checked against the snapshot and recorded as length, first entries and
SHA-256); the subscription routes with no login, a stored login and a
corrupt credentials file; provider connections (create, update, rotate,
the null and empty-body refusals, delete with the profile and settings
guards, the limit); connections under a lost key, a previous key, and
plaintext under a new cipher; seven kinds of broken connections file;
profiles (every exposure mode, `.json` aliases, bad names and bodies,
`null` fields, linked connections, agent profiles that reference a profile
through rename and delete, the active pointer through activate, rename and
delete); corrupt profile files; the 50-profile limit; profiles under a
lost and a previous key; no cipher; signed tokens (a reader loses
`extra_headers` and secrets, writes are refused). `test/actor_box/profiles_http_test.exs`
replays them and requires the same status, content type and body (key
order included), and afterwards the same files (content and mode) and
entries under the persistence directory, lock files included.

Normalized on both sides, besides the F18 ones: minted connection ids
become `<conn:N>` (the order they were minted in), `created_at` and
`updated_at` within a day of now become `<now>`, as does the `time` of an
`auth_log.jsonl` line, and a token that pydantic's error report cut short
becomes `<fernet:truncated>`.

Deferred, with a test each that pins the 501: validating a profile against
its provider (the Python server calls the model; the network is blocked
here, so only the answers that come before the call are recorded), starting
a ChatGPT device login, the status of an expired login (Python refreshes it
with the provider), and an LLM built from a stored ChatGPT login (get,
activate and validate of a subscription profile once logged in). Also not
done: the start-up pass that re-encrypts files under
the current key (the replay creates the lock files that pass leaves).

Python behaviours worth knowing, all reproduced:

- `GET /api/profiles/{name}` with no exposure header nulls `api_key` but
  shows the other secrets as `**********`.
- A profile file whose `provider_connection_id` is a number makes
  `GET /api/profiles` a 500 (its summary fails `ProfileInfo`).
- A file that fails validation is reported with pydantic's message, which
  quotes the input, plaintext secrets included, in the 400's detail.
- `GET /api/profiles/x.json` answers with the name `x.json`; activating it
  stores the canonical `x`. Renaming an alias to its own name rewrites the
  agent profiles' references.
- Saving a profile whose fields hold a Fernet token for another key is
  refused, whichever top-level field holds it.
- Switching the agent kind from ACP back to OpenHands resets the LLM to the
  default model.
- A device login's pending state lives in the process's memory, so any
  poll that did not follow a start answers 404.

## F21 and F22, how it was run

Fixtures checked at `enyst/openhands-agent-server@99d282b`, like F18. The
harness counts in the table come from fresh runs per family on both
servers at `637b267`, with no provider key on either (not rerun at
`325dc3d` or `99d282b`); the rest is the
differential suite below.

`scripts/fixtures/gen_agent_profiles_http.py` drives the Python server in
process through 25 scenarios (341 requests), each on a fresh persistence
directory: the basics (seed, save, overwrite, rename, activate, delete,
secrets scoped by `secret_refs`, the settings pointer); body and path
refusals (bad UUIDs as the Rust `uuid` crate reports them, retired tool
switches, tools that take no parameters, unknown schema versions, empty
`available_llm_profile_refs`); six seed variants; the pointer repair; broken
profile files; unreadable settings; the limit; the ACP reset on delete;
signed tokens; no key; no cipher; meta-profiles, broken meta-profile files
and their limit. `test/actor_box/agent_profiles_http_test.exs` replays them
and requires the same status, content type and body (key order included),
and afterwards the same files (content and mode) and entries, lock files
included. `scripts/fixtures/gen_settings_http.py` now also names stored
agent profiles through `PATCH /api/settings` and the secrets query.

Normalized on both sides, besides the F18 ones: every UUID becomes `<id:N>`
(in the order it first shows in an answer, then in the files afterwards),
and the `time` of an `auth_log.jsonl` line becomes `<now>`. A step's
`$PROFILE_ID(name)` is the id stored in `agent-profiles/<name>.json` when
the step runs.

Deferred, with a test each that pins the 501: materializing a stored
profile or a valid draft. Python builds the conversation's launch request
from it, which needs the conversation runtime (Phase 2); the refusals that
come first (bad names, bad bodies, missing or broken profiles, unreadable
settings) are recorded and replayed.

Python behaviours worth knowing, all reproduced:

- Creating a profile mints its id but keeps the client's `revision` (a
  client revision of 9 stays 9); an overwrite keeps the stored id and
  bumps the stored revision. An overwrite replaces the whole profile, so
  fields the body leaves out (`secret_refs`) are reset.
- The seeded `default` agent profile names the LLM profile `default`, which
  is created only when the live LLM is really configured (a non-blank API
  key or base URL, or a subscription login), so the reference can dangle.
- `GET /api/agent-profiles` writes (it seeds and repairs the pointer) for a
  writer, never for a reader.
- A profile file whose `id` is a number makes the list a 500 (its summary
  fails `AgentProfileInfo`); a meta-profile whose `classifier_model` is
  not a string does the same to the meta list (`MetaProfileInfo`).
- Renaming a corrupt profile is a 400 carrying the bare JSON error.
- Activating an agent profile over unreadable settings is a 500 (`Failed to
  activate agent profile`); activating a meta-profile there is a 409.
- Deleting a meta-profile clears the active pointer only on an exact
  string match: deleting `qa` while `qa.json` is active leaves the pointer,
  and deleting `x.json` never clears it.
- Activating a meta-profile under ACP answers 200 with `applied: false`.
- Saving a meta-profile ignores unknown fields; one with neither classes nor
  a `prompt_template` is a 422 at `["body"]`.
- `DELETE /api/agent-profiles/{unknown}` is 200.

## The credential gate, how it was run

The opt-in credential gate of the UI's front (`openhands.sdk.secret.egress`
at `99d282b`, `ActorBox.Secrets.Egress`): a protected credential is stored
as a reference, `gate:v1:NAME:<43 base64url characters>`, which only the
front's gate turns into a short-lived lease, over the Unix socket named by
`OH_EGRESS_SOCKET`. Recorded in process from the Python server:

- Secrets (`settings_http.json`, five scenarios from `gen_settings_http.py`):
  a reference to a supported slot (`GITHUB_TOKEN`, `OPENAI_API_KEY`,
  `OH_HOST_*`) is stored and listed with `scope: "gate:v1"`; its value is
  never read back (422); the description-only PUT `gate:v1:keep` keeps it
  ("Missing gate registration." with nothing to keep); a reference never
  replaces an ordinary value nor the other way round, nor names another
  slot ("Invalid gate reference for this credential."). A secrets file that
  cannot be read or decrypted refuses a slot's read with "Cannot read
  credential gate state." (an ordinary name stays 404), and refuses the
  listing too when the server opted in.
- Provider connections and profiles (`profiles_http.json`, two scenarios
  from `gen_profiles_http.py`): a connection created with a reference gets
  an `ohgate1-` id and must stay a plain OpenAI connection without a custom
  URL; an ordinary connection cannot take a reference; a profile on a
  missing `ohgate1-` connection never falls back to its own inline key.
- The model calls (`agent_run_http.json`, twelve scenarios from
  `gen_agent_run_http.py`, whose `FakeGate` serves the socket at
  `/tmp/actor-box-qa-gate.sock`, as `ActorBox.Test.FakeLLM.start_gate/3`
  does on the replay): an LLM on an `ohgate1-` connection, or holding a
  reference, calls the gate only, never the provider: `POST /mint` with the
  reference, then `POST /openai/v1/chat/completions` with the lease and the
  request's messages and allowed options (`max_tokens` as
  `max_completion_tokens`) for `gpt-4o-mini`. Any other model, a base URL,
  another auth type or API mode (Python's default `auto` included),
  streaming or a fallback; a relative or missing socket path; a refused
  mint or chat call (any status but 200, or no `X-OpenHands-Gate: 1`); a
  mint that is no lease: each fails the run with a `GateError`
  `ConversationErrorEvent`, with no retry. An Agent Profile launch on an
  `ohgate1-` connection turns streaming off (`_launch_stream`): a twelfth
  scenario takes the UI's path (a saved protected connection, a linked
  LLM profile, an agent profile, a launch by id, then a second turn whose
  request carries the first exchange, with cached prompt tokens priced at
  the cache-read rate).
- `gpt-4o-mini` is the one model whose features and LiteLLM prices
  actor-box records beyond the catalog (`gen_agent_data.py`), so a gate
  call is metered as Python meters it. It has vision, so the file editor's
  description gains the image line (`FileEditorTool.create`), as for any
  model whose recorded features say `supports_vision`; images in messages
  are still dropped (see F05).
- The gate client speaks HTTP/1.1 on a fresh connection per request
  (`:gen_tcp` on a `{:local, path}` address, no new dependency); a chunked
  answer, an unmarked answer and a cut connection are covered by
  `test/actor_box/secrets/egress_test.exs`.

A terminal command's lease for an exported `LookupSecret`: see "Lookup
secrets at run time".

## Lookup secrets at run time

A conversation's secrets as the SDK's `SecretRegistry` resolves them
(`ActorBox.Secrets.Registry`), recorded in `agent_run_http.json` (two
scenarios from `gen_agent_run_http.py`; the fake model's server answers
`GET /secret/remote`, the replay's `FakeLLM` too):

- A `LookupSecret` whose URL is one of this server's own
  `/api/settings/secrets/NAME` routes (against `OH_INTERNAL_SERVER_URL`,
  by default `http://127.0.0.1:8000`, loopback names interchangeable) is
  answered from the secrets store without a request
  (`local_secret_resolver`); a stored gate reference becomes a lease minted
  by the gate; a gate slot with nothing stored on an opted-in server is
  "Missing credential gate registration.". Any other URL is fetched with
  the source's headers (`GET`, 30 s, any non-2xx answer a failure; the
  answer decoded as httpx's `response.text` does: the declared charset,
  else UTF-8, undecodable bytes replaced, with UTF-8, ASCII, Latin-1,
  cp1252, UTF-16 and UTF-32 decoded here and any other charset read as
  UTF-8); a
  `gate:v1`-scoped source that does not resolve to a lease is "Protected
  secret requires a local gate lease.".
- Before a tool batch, and before masking a reply that calls no tool,
  every source not resolved yet is resolved (a failure is not tried again
  for 60 s); a command resolves the secrets it names afresh. Every
  resolved value is masked in tool output (the whole observation) and in
  the agent's reply text, reasoning and thinking blocks (a changed block
  loses its signature), whether a command named it or not. A `GateError`
  becomes the command's error observation, and so does a failed export of
  a lease ("Could not prepare the credential gate lease.").
- Resolved values live in memory per conversation, as the registry's
  private `_exported_values` do, so a restart resolves them again.
- The fetch uses OTP's `:httpc` without the environment's proxy settings;
  httpx honours `HTTP(S)_PROXY`.

## Store locks (F20-F23)

The SDK's LLM, agent and provider-connection profile stores guard every
read and write, and the meta-profile store its saves and deletes (listing
and loading meta-profiles take no lock), with
`filelock.FileLock` (an exclusive `flock(2)` on `.profiles.lock`,
`.agent-profiles.lock`, `.meta-profiles.lock` and
`.provider-connections.lock`) and give up after 30 seconds with
`LockTimeout`, which the server answers 503 (`{"detail": "Internal Server
Error", "exception": "503: Profile store is busy. Please retry."}`;
`Meta-profile store is busy. Please retry.` for meta-profiles).
`ActorBox.FileLock` takes the same lock on the same file through a
util-linux `flock(1)` port (the BEAM has no `flock`; its moduledoc says
why and how release works), with the same timeout, messages, log lines,
status and lock-file mode (`0o666` less the umask), re-entrant within a
request process as `FileLock` is within a thread. The wait runs in the
request's own process, so `/alive` and other routes answer meanwhile.
Where `flock` is not on `PATH` (macOS, minimal images), it falls back to
serializing callers inside the VM with no timeout, and another process is
not excluded.

The settings, secrets and workspaces stores (`.settings.lock`,
`.secrets.lock`, `.workspaces.lock`, mode 0600) take the same lock with
`wait: :infinity`: Python's `_file_lock` is a bare `fcntl.flock(LOCK_EX)`
with no timeout, so a write waits for another process as long as it holds
the lock, and never answers 503. A lock file that cannot be opened is an
`OSError` there, which the workspaces routes answer as `OperationFailed`
(500).

`test/actor_box/file_lock_test.exs` covers two holders in the VM, a waiter
woken on release, a holder killed while holding, re-entry, an external
`flock` holder against each store's route (503 body byte for byte, `/alive`
answered during the wait), settings, secrets and workspaces writes that
wait past the profile timeout and then go through, and, tagged `:python`, a Python
`filelock.FileLock` holder against the route and actor-box's lock against
each SDK store's own `_acquire_lock` (`LockTimeout` with the same detail,
and the same lock-file mode). The tests shorten the timeout with the
test-only `:file_lock_timeout_ms` application setting, since Python's 30
seconds is a constant; the harness runs wait the full 30 seconds
(`F20.store-busy`, `F20.store-busy-responsive`, `F21.store-busy`,
`F22.store-busy-responsive`, `F23.store-busy`, `F23.store-busy-responsive`
pass). `F21.launch-store-busy` was not run again since profile launches
were ported; an ExUnit test locks the agent-profile store and gets the
503 `Agent profile store is busy`.

## VS Code

`GET /api/vscode/url` and `/api/vscode/status`, and their per-conversation
forms (`/api/conversations/{id}/vscode/...`, the URL's folder defaulting to
the conversation's working dir), replayed from seven scenarios of
`gen_vscode_http.py` (`test/fixtures/vscode_http.json`): disabled, no
code-server, running, running under `vscode_base_path`, and the port
taken, plus `enable_vscode` and `vscode_port` given as strings (read laxly, as pydantic does, from the environment or the JSON file). `ActorBox.VSCode` starts the Python server's own adapter
(`priv/code_server_proxy.cjs`, copied unchanged) as
`$CODE_SERVER_ROOT/lib/node` in a session of its own, with the sanitized
environment, its JSON config on stdin, and stops the whole group (TERM,
then KILL after 5 s). The stand-in code-server in both the recorder and
the replay saves the config it is given, which is compared too.

## Inbox

`GET /api/inbox` (counts, a group's page, `next_page_id`) and
`POST /api/inbox/{id}/resolve` and `/reopen`, with the tags the server
writes after each turn, replayed from three scenarios of
`gen_agent_run_http.py` ("the inbox: ..."): judged turns that resolve, ask
the user and stay unfinished; the user's resolve and reopen; a judge
answering without JSON and one refused (both leave the turn asking); pages of
one; a new message cancelling a judge still reading the last reply; and a
judge on a saved profile of its own (a Responses model, asked through chat
completions, as `LLM.acompletion` asks it); and a judge on a model LiteLLM
only reaches through `/responses` (`openai/gpt-5.3-codex`: its Responses
bridge, `ActorBox.LLM.ResponsesBridge`, text messages only). The
judge's requests (prompt and call context) are compared byte for byte, and
every `tags` state update in order. These scenarios record no files: the
tag writes race with the run's own events on both servers, so their order
in the log is not fixed. `test/fixtures/inbox_cases.json`
(`gen_inbox_cases.py`) checks the verdict, the reading of the judge's
reply and `ask_line` against the SDK.

Not ported yet: the project-only parts of the outcome subscriber other
than the coordinator's relays (pull requests, summaries), `ask_user` cards
and the critic score (actor-box has no critic, so only the judge
resolves).

## Projects (records and board)

`ActorBox.Projects`, `Projects.Store` and `Projects.API` port the records
and board routes of `projects_router.py`: `GET /api/projects` and
`/summaries`, `POST /api/projects`, `GET`/`PATCH`/`DELETE
/api/projects/{id}`, `POST .../archive`, `GET .../conversations`, `GET
.../usage`, and a member's `DELETE`, `resolve` and `reopen`. All of them
answer 404 "Projects are turned off" while the `projects` feature is off.
`projects.json` is read and written as `FileProjectsStore` does
(`.projects.lock`, `model_dump(mode="json")`, `indent=2`).

Membership follows `ProjectService.member_of`: a `project` tag that names
an existing project, with Projects on. A client cannot start a member (422)
or make a conversation join one through `PATCH` (422), and a member's
reserved tags (`project`, `prs` and the attention tags) keep their values
on a client's tag `PATCH`. A member's attention tags are the server's even
with the inbox off (`tracks?`). Deleting a project moves its members'
history into `.project-deletions/<id>` and removes it, then the project's
files folder; archiving archives every member twice (a worker started
meanwhile), then marks the project.

Recorded against the Python server (`agent_run_http.json`): "projects:
records", "projects: members on the board", "projects: usage of members
that ran" and "projects: an archive a member refuses" (another server's
lease on a member: the archive answers its 409 and the project stays open;
the recorder's `hold_lease` op). Members are made with a `project` tag naming a project
not yet made (an ordinary tag), since the recorder fixes the router's
`uuid4` (`project_ids`; the replay sets `:project_ids` the same way).
Python draws a project's id before it checks the worker profile, so a
refused create uses up an id; actor-box does the same.

A member's `PATCH` keeps its reserved tags in a fixed order where Python
walks a frozenset (hash-seeded).

### A project's coordinator

`POST /api/projects` with `coordinator` starts the coordinator
(`ActorBox.Projects.Coordinator`, `ProjectService.start_coordinator`): the
given agent profile, else the predefined `project-coordinator` profile
(`ActorBox.Projects.Profiles`, made once from the active OpenHands profile
with the terminal, file editor and task tracker, no persona, and the
active LLM profile when the base names an unsaved one), else the active
profile. The launch adds the coordinator's role (`finalize`'s
`project_role`): the `project_coordinator` prompt preset, the `<PROJECT>`
block (name, goal, its own id, `MEMORY.md` cut at 6000 characters; checked
against Python's text on `test/fixtures/project_prompt_cases.json`) and the
project tools (`ask_user` for conversations when that feature is on).
Without a `working_dir` the coordinator works in
`workspace_path/projects/<id>`, which archiving removes. A failed start
drops the record and that folder (422 for a launch failure or no profile),
and a first note that cannot be delivered also deletes the coordinator it
started (Python leaves that conversation behind). A terminal with
parameters (`terminal_type: "subprocess"` and the like) is not ported, so
a profile with one fails here where Python starts it.
`source_conversation_id` starts it on the server's note (sender `system`).
The prompt presets (`project_coordinator`, `project_worker`) are recorded
from the SDK by `gen_agent_data.py`. The coordinator's turns are tagged as
they end, never judged. `server_info` advertises `projects_archive_v1`.

Recorded: "projects: a coordinator" (refusals, the rollback, the profile
made, the first LLM request with the role's prompt and tools, the board).
The recorder fixes `project_service.uuid4` and `project_profiles.uuid4`
(the scenario's `coordinator_ids` and `profile_ids`).

### The workers a coordinator starts

`ActorBox.Projects.Worker` ports `POST /api/conversations/{id}/children`
for a parent that is a project's member (`ProjectService.start_worker`),
and `ActorBox.Tools.Project` the `start_child_conversation` tool that
calls it (openhands-tools `child_conversation/impl.py`: its refusals,
the 300 s limit, the summary with the answer as `json.dumps(indent=2)`).
Only the project's coordinator starts a worker (409). A worker runs the
project's `worker_agent_profile_id`, else the predefined worker profile,
else the active agent profile (an ACP profile does not count; none is a
422). It copies the coordinator's stored configuration (workspace,
policies, secrets, budget), takes only the `project` tag, no client
tools or launch additions, the worker prompt preset with a `<PROJECT>`
block naming its starter, and `PROJECT_WORKER_TOOLS`; the task arrives
from the coordinator, with its sender line. A worker's id comes from the
same seam as a coordinator's (`project_service.uuid4`). A loaded parent
is read without its state lock, since the caller is the coordinator's own
step. A create's `initial_message` now takes `sender_conversation_id`
too, checked as on `POST .../events` (422).

Two deliberate differences: a worker's `title` is checked before the
worker starts (422 with Python's `str(ValidationError)` detail), while
Python saves it after the launch and leaves the refused worker running;
and an existing predefined `project-worker` profile counts only when it
can run in a project (an ACP profile under that name falls through to the
active profile), where Python takes it by name and fails the launch.

Recorded: "projects: the coordinator starts a worker" (a missing task, an
unknown parent, the tool's empty-task refusal, a worker started and its
answer, a worker refused, the worker's run and its update to the
coordinator, the board). The worker's profile points at the fake model's
worker lane.

A worker asked for in a worktree gets one when the coordinator's
workspace has a usable base commit (see "Conversation worktrees"); the
answer's `isolation` says whether it shares the coordinator's folder.

### The project tools

`ActorBox.Tools.Project` runs `list_workers`, `read_worker`,
`message_worker`, `write_artifact`, `read_artifact`, `list_artifacts`,
`resolve_conversation`, `read_project_memory`, `update_project_memory`,
`reply_artifact_comment`, `resolve_artifact_comment` and `list_channels`
(openhands-tools `project/impl.py`). As in Python, each calls the server's
own routes, with the process's internal credential
(`ActorBox.InternalCredential`, drawn at start, kept in memory, accepted
wherever a session key is, as an `internal` principal) and the calling
conversation's id in `X-OpenHands-Conversation`. Python sends them over
HTTP to `OH_INTERNAL_SERVER_URL`; actor-box calls `ActorBox.Router` in
process, in a process of its own so that the 30 s (message: 300 s) limit
holds. The texts, the refusals (`{method} {path} failed ({status}):
{detail}`, Projects off, not in a project, a stale save, an unknown
channel, a memory conflict) and the observations (unset fields left out)
are Python's.

`POST .../events` takes `sender_conversation_id`
(`ActorBox.Conversations.Sender`): the sender must exist and not be the
target (422), a project member may only message its own project's
conversations (422), and the message opens with the sender line (the
project's coordinator, another conversation of the project, or the
generic line) and records `sender: "conversation:<hex>"`. A message
parked during a step keeps its sender. `save_conversation_artifact` reads
a loaded conversation's record without its state lock, as Python does, so
a conversation's own `write_artifact` (its step holds the lock) does not
wait on itself.

Recorded: "projects: the coordinator's tools" (each tool, its refusals,
and messages sent by other conversations; the recorder hands the tools
the scenario's `TestClient`, its answers rebuilt as `httpx` responses).
`message_worker` is recorded only refusing here; "projects: the
coordinator hears back" delivers one.

### The coordinator hears back

`ActorBox.Projects.Wake` ports `project_wake.py`'s relays, which a
member's outcome process (`ActorBox.Inbox.Outcome`) calls, in a worker of
their own, after the member's tags are written:

- A turn ends. A turn the coordinator started wakes it with the member's
  final message (cut at 4,000 characters); a turn the user started is
  saved in the coordinator without a run, for its awareness; a turn
  another conversation started is not passed on. Who started the turn
  comes from the turn's first message, or from the event log.
- A member the coordinator started stops on the user. Waiting for
  confirmation, an error or stuck wake the coordinator (the action, the
  error or the last message follows); a pause is saved without a run.
  A stuck worker is one the run loop's stuck detector stopped (see
  "Stuck detection").
- The user writes to a member: a copy is saved in the coordinator without
  a run. Awareness notes (these copies, and others like them) never start
  a turn of their own (`TurnTracker`'s check).

Each message names the member as its `sender`. A running coordinator gets
the update parked for its current step; a coordinator waiting for
confirmation keeps it for its next run; a full server runs it once a slot
frees; a failed save is tried three times.

Recorded: "projects: the coordinator hears back" (a delivered
`message_worker`, the worker's update and the coordinator's run, the
user's message to a worker and that worker's reply copied without a run,
and an error stop). Workers there use the fake model's worker lane
(`{llm}/worker/v1`, the scenario's `worker_llm`), so a worker and its
coordinator never take each other's replies; the worker's judge answers
on that lane too. The workers are tagged before the project exists, then
the server restarts, because a live conversation is followed from when it
goes live and a client may not create a project's conversation.

Not ported: answers to the coordinator's cards passed on to a member
(`pass_on_answer`), reactions, and the catch-up
after a restart (`reconcile_coordinator_updates`).

### Project memory and a member's transcript

`Projects.Memory` and `Projects.MemoryAPI` port `ProjectMemoryStore` and
its routes: `GET .../memory` (the index first, then topic files by name),
and `GET`, `PUT` and `DELETE .../memory/{name}`. Names are `MEMORY.md` or
lowercase topic names (`memory.md` is refused: 400). A revision is the
first 16 hex digits of the SHA-256 of the file's bytes; a write or delete
whose revision is stale answers 409 with the current file. Files are at
most 64 KiB (413). Writes and deletes need an open project and take the
project's files lock (`projects/.locks/<hex>.lock`, `Projects.Files`),
the same `flock` as Python's `project_files_lock`. One difference: a
file's `updated_at` comes from its mtime in whole seconds, since Erlang's
`File.stat` has no finer mtime; Python gives microseconds.

`GET .../conversations/{conversation_id}/messages` is a member's
transcript: the user's, the agent's and other conversations' messages and
the agent's `finish`, on the active branch, oldest first, each cut at 4000
code points. An archived member stays readable; a reader does not wake a
conversation (409 when it is not loaded, as for other reads).

Recorded: "projects: memory" and "projects: a member's transcript".

### Artifacts, channels and comments

`Projects.Artifacts`, `Projects.Channels`, `Projects.Comments`,
`Projects.ArtifactsAPI` and `Projects.ChannelsAPI` port
`ProjectArtifactStore`, `ChannelStore`, `ProjectCommentStore` and their
routes: artifact list, multipart upload (`file`, optional `name` and
`base_version`), `from-conversation` (a member's workspace file, resolved
inside its working directory), download, versions, one version's download,
`PUT .../channel` and delete; `/api/channels` (list with counts, create,
delete, a channel's artifacts across projects); and comment threads on
Markdown artifacts (list with `outdated` threads, add, resolve, reopen).
The on-disk layout is Python's: the current file, its record in
`artifacts/.meta/<name>.json`, every version in `artifacts/.versions/<name>/`
(the new bytes hard-linked to their numbered copy), comments in
`comments/<name>.json`, channel names in `channels.json`, all records
written as `model_dump_json()`. Downloads are attachments with
`Content-Security-Policy: sandbox`, `X-Content-Type-Options: nosniff` and
`X-Artifact-Version`. `plain_text` (the text a quote is looked for in) is
checked against Python's on `test/fixtures/plain_text_cases.json`.

Recorded: "projects: artifacts and channels" and "projects: artifact
comments". The recorder fixes `project_comments.uuid` (`beef0001…`, which
the replay sets as `:comment_ids`), since a comment id is the start of a
`uuid4`; the replay's forms are built by hand with a fixed boundary, and
`resp_headers` steps compare the named response headers.

## Workspace-session cookie

A Python server and actor-box, both launched by the harness, were sent the
same 23 requests to `/api/auth/workspace-session`: mint and clear, with no
key, a wrong key, only the cookie, and an ignored body; `Host` set to
`localhost`, `[::1]` (with and without a port), a LAN address and a name;
`X-Forwarded-Proto` and `X-Forwarded-Host` in their first-value, bracketed,
unbracketed and empty forms; other methods; and a CORS preflight. Status,
headers and bodies are identical (the random token aside), and again behind
an `OH_WEB_URL` path prefix. With `--jwt-issuer` runs, api and api:read
tokens mint a session whose `Max-Age` ends with the token, and expired,
init-scope, wrong-audience and over-long tokens are 401, on both servers.

The routes that honor the cookie (`/api/conversations/{id}/workspace/...`)
come with conversations in Phase 2, so `F02.workspace-cookie-access`,
`F02.workspace-session-delete` (its jar half) and
`F02.workspace-cookie-root-path` wait for them.

## Static files

A Python server and actor-box, both launched by the harness with the same
`static_files_path`, were sent the same 66 requests: the `/` redirect, every
file type of the fixture, HEAD, directories, `..` and encoded escapes,
links in and out of the directory, NUL and over-long names, every method,
`If-None-Match` and `If-Modified-Since` (all three date forms), single,
multiple, suffix, open and invalid ranges, and `If-Range`. Status, headers
and bodies agree, apart from:

- the `server` header (uvicorn sends one);
- the ETag value: Python's is an MD5 of the modification time and size.
  The BEAM reads modification times in whole seconds, so that formula
  would keep an ETag across a same-length rewrite within one second;
  actor-box's ETag is the MD5 of the file's bytes, so it changes with the
  content (same quoted 32-hex shape; `If-None-Match` and `If-Range` behave
  as in Python, each server with its own ETags);
- the multipart boundary, random in both.

Under the harness, the uninterrupted `F01.static-files` recipe passes every
command up to `capabilities contains tool_catalog_v1`, where it fails (the
capability stays empty until the tool catalog exists), so the runner skips
the rest. Its remaining commands (the redirect without `index.html`, the
404 for `/static/`, the missing directory that mounts nothing, and the
reset) were then run by hand against the same run, and passed. That is a
manual check, not a recipe pass.

The OpenAPI document's `/` becomes `root_redirect` while static files are
mounted, as in Python. Python builds its document at the first request, so
its schema count depends on what the process loaded by then (570 or 624
at `d4ad53b`); actor-box always serves the fully loaded document (636
schemas at `99d282b`).

Two server-wide header fixes came with this: Bandit's response compression
is off (it added `vary: accept-encoding`, and Python never compresses), and
Plug's default `cache-control` is no longer sent.

## Request bodies

FastAPI reads a JSON body before any dependency runs, so invalid JSON is a
422 (or a 400 for bytes that are not UTF-8) before authentication or the
dormant gate, and validation errors come after them. actor-box keeps that
order. `test/fixtures/pyjson_cases.json` (62 documents through Python's
`json.loads`) and `test/fixtures/init_request_fastapi.json` (70 bodies
through FastAPI with the server's 422 handler) are the references; see
`scripts/fixtures/README.md` to regenerate them.

A body sent without a JSON content type stays bytes in FastAPI, and the
server's 422 handler then fails to serialize it, so the client gets a 500
(`Object of type bytes is not JSON serializable`). actor-box gives the same
answer.

## Under the harness

`enyst/openhands-agent-server` PR 65 lets the verify skill launch another
implementation: `launch --server-command CMD --server-dir DIR` runs it with
the same private home, config file, keys and ports as the Python server,
and the expected build SHA is that checkout's HEAD (actor-box reports it
from `OPENHANDS_BUILD_GIT_SHA`, as Python does). The runs above used:

```sh
control-agent-server launch --new --server-dir ~/actor-box \
  --server-command 'mix actor_box.serve --host {host} --port {port}' \
  --server-env PATH=/opt/otp-29.2.1/bin:/opt/elixir-1.20.5/bin:/usr/local/bin:/usr/bin:/bin \
  --server-env LANG=C.UTF-8 --server-env ELIXIR_ERL_OPTIONS=+fnu --server-env MIX_HOME=$HOME/.mix
control-agent-server doctor
control-agent-server map run --file F01 --keep-going
```

Add `--no-auth --deferred-init` for F03. The harness gives the server its
own HOME, so Mix needs `MIX_HOME`. `--server-env` values stay for the run's
life, also across `restart --reset-config`, which drops `--env`.

## Contract files

Taken from the Python server at `enyst/openhands-agent-server@99d282b`
(version 1.67.0), the commit OpenHands Experimental pins
(`config/defaults.json`, `agentServerSource.ref`). Regenerate them with
`scripts/fixtures/gen_contract.py` and `gen_routes.py` (see
`scripts/fixtures/README.md`); run at `d4ad53b`, both reproduce that
older snapshot byte for byte. From `325dc3d` to `99d282b` the document
changed in one place: `SendMessageRequest` gained `message_id` (a resend
under the same id is saved once), and `POST
/api/conversations/{conversation_id}/events` describes the new 409 for an
outside person's message while a step waits for confirmation; `routes.json`
and `reader_routes.txt` are the same. Every recorded fixture regenerates
the same at `99d282b` apart from its random values (ids, Fernet tokens,
times, temporary paths), and `agent_run_http.json` gains the two
`message_id` scenarios. The rest of that range is the opt-in credential
gate (`gate:v1` references): see "The credential gate, how it was run". From `637b267`
to `325dc3d` only verify-skill documents changed. From
`d4ad53b` to `637b267` the server message queue went away (the two `queued_messages` routes and the `QueuedMessage` schema),
project artifacts gained versions, comments and a channel, `/api/channels`
arrived (those routes are left out of the OpenAPI document, as in Python),
and the tool schemas gained the channel and artifact-comment tools:

- `priv/contract/openapi.json`: the bytes a running Python server serves at
  `/openapi.json` (166 paths, 199 operations, 636 schemas, status and `/v1` routes
  included), without the `servers` entry, which both servers append when
  `OH_WEB_URL` has a path. actor-box serves these bytes as they are. It is
  not the smaller public document the Python release tooling exports.
  FastAPI builds the document on its first request and keeps it, and the
  tool schemas in it depend on which tools were loaded by then: a dormant
  Python server can serve fewer (570 schemas at `d4ad53b`, 624 when fully
  loaded there). The snapshot is the fully loaded one.
- `priv/contract/routes.json`: every local-mode route in registration order
  (270 entries; as `control-agent-server map routes` lists them, Docker-runtime
  routes left out, and a later duplicate of a method and path dropped, since
  it is never reached), plus
  the `HEAD` methods FastAPI registers for `/openapi.json`, `/docs`,
  `/docs/oauth2-redirect` and `/redoc`.
- `priv/contract/reader_routes.txt`: the routes an `api:read` token may call
  (`tests/agent_server/reader_routes.txt` in the Python repository).

`/docs` and `/redoc` are FastAPI's generated HTML pages; the Python feature
map leaves them unmapped, and actor-box answers them with 501 for now.

## Conversation mentions

`ActorBox.Tools.ConversationMentions` runs `find_conversations` and
`read_conversation` (openhands-tools `conversation_mentions/impl.py`).
A profile can pick either; a project's coordinator has both and its
workers `read_conversation`. As in Python, they read this server's own
routes with the internal credential, in process:

- `find_conversations` pages through `GET /api/conversations/search`
  (100 a page, newest activity first, at most 5 pages) for titles that
  hold every word of the query, lower-cased as `str.lower()` does (with
  the final sigma), leaving out the calling
  conversation; each line is a mention link, the status and the minute it
  was last active.
- `read_conversation` takes the first id in its text (a mention or a bare
  id, with or without dashes), reads the record and the latest messages,
  agent actions and message edits, and shows the latest `limit` messages
  and `finish` texts oldest first, each cut at 2000 code points. An unknown
  id is "There is no conversation <hex>."

A refused request reads "the server answered <status>: <detail>", one
that takes longer than 30 seconds "the server did not answer within 30
seconds", as in Python.

Recorded: "conversation mentions: find and read" (a query in another case
and order, the latest two, no match, a mention in a sentence, an upper-case
id, a long message cut, a conversation with no messages, an unknown id,
text with no id, a limit out of range). The recorder normalizes the
"last active" minute as `{time}`.

## Ordinary child conversations

`POST /api/conversations/{id}/children` for a parent outside a project
(`ConversationService.start_child_conversation`) is
`Lifecycle.start_child/3`. As in Python, the child is the parent's
stored configuration (secrets, client tools, plugins, hooks, tags,
limits) and its resolved agent, copied, with only `current_datetime`
set again. The copy gets a new id, the requested title, no metrics,
fresh times, `parent_conversation_id`, no fork fields, and `worktree`
set when a worktree was asked for. The parent's `max_budget_per_run`
carries over. The child starts with a fresh history: `task` is its first
user message, sent by `conversation:<parent hex>`, and its run starts
before the answer. A full server answers 429 before anything is written.
The answer is a `StartChildConversationResponse` with the child's status,
title, its working directory and its isolation.

A loaded parent is read without its state lock, because the caller is
usually the parent's own `start_child_conversation` call, whose step
holds it.

With `isolation: "worktree"` (the default), the child gets a worktree of
its own when the parent's workspace has a usable base commit, with the
default options, and its agent gets the worktree guidance (see
"Conversation worktrees"). Otherwise it shares the parent's folder, as
in Python (for example a clone of an empty origin).

The child's stored `hook_config` is copied into its metadata, and its
hooks run as any conversation's (see "Hooks").

Recorded: "children: an ordinary child conversation". A parent's tool
starts a child, with `finish` in the same reply so that only the child
asks the model next. A second child is started through the route with
shared isolation. An unknown parent gets 404 and a missing task 422.
"children: no base commit, the child shares the folder" asks for the
default worktree in a repository whose origin cannot be fetched and has
no commit. The
recorder fixes the child ids through `conversation_service.uuid4`, but
only for calls from `start_child_conversation`; the replay uses
`:child_ids`.

## Stuck detection

`ActorBox.Agent.StuckDetector` ports the SDK's `StuckDetector`, which the
run loop asks before each step of a conversation with `stuck_detection`
on (the default; `LocalConversation._check_stuck_or_nudge`). It reads the
last 20 events of the active branch (more for a wide action-error
streak), after the last user message and after the point a stuck
conversation was resumed, with the SDK's default thresholds: the same
action and observation 4 times; the same failing call more than 3 times
(at exactly 3 the model gets one `environment` nudge per streak); 3
agent messages in a row; two actions and observations alternating, 6 of
each. A stuck pattern sets `stuck` and ends the run; a run of a stuck
conversation starts a fresh window (`mark_resumed`). The detector's
memory lives with the loaded conversation, as the SDK keeps it on its
`LocalConversation`. Events compare as Python's `==` compares them:
objects by key, whatever order the model wrote the keys in, lists in
order, a boolean as the number it equals (`True == 1 == 1.0`). Which tools declare a `summary` of their own (kept when invalid
calls are compared; for a client or MCP tool, read from its input
schema) is remembered from the last step's tools, so the first check of
a run treats none as declaring one.

Recorded: "stuck: the same action and observation four times" (and a
resume that finishes), "stuck: a failing call is nudged, then stops the
run", "stuck: two actions alternating", "stuck: detection off", "stuck:
reordered arguments are the same call", "stuck: a client tool's own
summary", "stuck: true and 1 are the same value", "stuck: false and 0 are
the same failing call".

## Decision cards (`ask_user`)

With the experimental `ask_user` feature on at launch, the agent gets the
`ask_user` tool (a project's coordinator gets its `for_conversation`
variant). Recorded in `agent_run_http.json` (the `ask_user:` scenarios):

- The call is validated as `AskUserAction`: more than four options
  (`maxItems`, pydantic's `too_long`) or a `recommended` past the last
  option (`_recommended_exists`) is a validation error the agent reads in
  the same turn; no card is shown.
- The call is the card. Its observation says the question is shown, or,
  when an option's label is blank (`str.strip`), is an error the agent
  reads and goes on from.
- A successful call ends the turn (`ends_turn`): the run ends `finished`
  after the batch. A second successful call in the same response has its
  observation replaced by the `_ONE_TURN_ENDER` error, so one response asks
  one question.
- A lone `ask_user` call is not held for confirmation (read-only and
  ending the turn, `_only_ends_turn`); beside another call, the batch waits
  as usual.
- `POST /api/conversations/{id}/ask_user/answer` (`AskUserAnswerRequest`):
  an archived conversation is 410 and an unknown one 404 before the body is
  read; a bad path id lists its error twice (two dependencies read it);
  then the body (422), then the feature (409 `Decision cards are turned
  off`, or `Cannot read the settings file to check the feature flag` when
  the settings file cannot be read). The question must be the pending one (`find_pending_ask_back` over
  the active branch: the user's own message, or a message saved after an
  `AskUserAnswerEvent`, closes it), else 400; so must the option. Neither
  an option nor words is pydantic's `AskUserAnswerEvent` error (400, its
  wording checked in `ask_user_test.exs`, since it quotes the random ask
  id). The `AskUserAnswerEvent` is saved (its `None` fields left out), then
  the message the agent reads (`[Answer to your question: "..."]`, the
  option, the words) is sent as the user's, which ends a `/goal` loop
  going, and the agent runs (429 with the message saved when the server is
  full). The answer is the event, with its `None` fields.
- Replay and recorder resolve `{ask:NAME}` in a step to the id of the
  latest `ask_user` call saved in that conversation.

Not ported yet: the inbox's handling of cards (the turn tracker's pending
question and a tap's `picked` line), a coordinator passing an answer on to
a member (`pass_on_answer`), and `for_conversation` relays.

## Reactions

Recorded in `agent_run_http.json` (the `reactions:` scenarios); the server
advertises `conversation_reactions_v1`, which Canvas needs before it shows
them.

- `POST /api/conversations/{id}/reactions` (`ReactionRequest`): archived
  410, unknown 404, then the body (422; the emoji is one of six
  shortcodes), as the ask_user route. Under the state lock the target is
  found on the active branch (`walk_back(until=...)`, which now ends at
  that event): by id, or the agent's latest message or `finish`. No such
  message, a non-message, or no agent message yet is a 400 with Python's
  words. The event keeps the end of the message's text as the user sees it
  (after its latest `MessageEditEvent` on the active branch, `message_text`;
  500 code points, `target_text_clipped`). It does not run the agent.
- While tool calls of the latest batch wait for their results
  (`waiting_actions`, a confirmation), the reaction is held back in memory
  (answered with `parent_id` null) and saved, restamped, right after the
  result that answers the last call. Closing the conversation forgets it,
  as Python's does.
- The agent reads a user's reaction as a user message (`[The user reacted
  👍 to this message:]` and the ending, with the clipped marker when cut),
  merged with the user messages around it. Its own reactions stay out of
  its view.
- `react` / `unreact`: without `message_id` (blank counts as none) the
  user's latest message on the active branch; by id, a message the agent
  sees (the condensed view). The `ReactionObservation` is followed by the
  agent's `ReactionEvent` in the same step. Errors are error observations.

Not ported yet: the inbox's reaction signal (the turn tracker's
`user_reacted`) and a member's reaction relayed to its project's
coordinator (`relay_user_reaction`).

## Conversation worktrees

`worktree: true` on `POST /api/conversations` (Canvas's "new worktree"
mode, with `worktree_options` when the user picked a base or a branch
prefix), `isolation: "worktree"` for a child or a project worker:
`ActorBox.Conversations.Worktree` ports `_plan_conversation_worktree`,
`_create_conversation_worktree` and
`local_storage.remove_conversation_worktree`.

- Plan. No worktree when the workspace is not in a Git repository.
  The start point is `HEAD` for base `head`; `ref` for base `ref`, after
  a `git fetch origin` when there is an origin; otherwise origin's
  default branch after a fetch (`refs/remotes/origin/HEAD`), then a local
  `main`, then `master`, then `HEAD`. A fetch has 60 seconds and never
  prompts; a failed one only logs and keeps the cached refs. When the
  start point is no commit, there is no worktree, except for base `ref`,
  where it is Python's uncaught `GitCommandError` (500). Whether a fetch
  records origin's default branch depends on the git version
  (`fetch.followRemoteHEAD`), on both servers alike.
- The worktree is `<conversation_worktree_root>/<id>/<repository
  name>`, the active workspace the original one's place inside it, and
  the branch `branch_prefix` + the id. The agent's system-message suffix
  gets Python's guidance text (original workspace, worktree root, active
  workspace, branch, the base).
- Create, after the agent is launched: the parent folder made; an
  earlier registered worktree at that place removed with `git worktree
  remove --force` (only that entry, never a global prune), or a plain
  folder there removed; an existing branch of that name deleted; then
  `git worktree add -b`. The stored workspace is the active one.
- Remove. Archive (every archive, so a second one retries a failed
  removal), delete of a loaded conversation (best effort, after its
  history) and a project's delete of its members remove the folder under
  the root that holds the workspace, unless another conversation that is
  not archived works in it. The worktrees' repositories are found
  through `git rev-parse --git-common-dir` and pruned after the folder
  is gone (`--no-optional-locks`, no fsmonitor, the sanitized
  environment); the branches stay. A failed removal answers 500 "Failed
  to remove the conversation's worktree" for an archive and a project
  delete.
- Every worktree step runs under one lock, as Python's `_worktree_lock`.

Recorded (the recorder's `git` setup commands, run with a pinned git
environment on both sides; the worktree root under `ws/`, so the tree
snapshot shows each checkout):
"worktrees: a conversation in its own worktree, archived; another
deleted" (a workspace below the repository's top, default base `main`
while a topic branch is checked out, the guidance in the system prompt,
base `head` with a branch prefix, archive twice, delete),
"worktrees: from origin's default branch, and from a ref" (a clone whose
origin gained a commit after the clone; base `ref` on `origin/release`),
and "worktrees: a child in its own worktree".
`test/actor_box/conversations/worktree_plan_test.exs` covers the fetch
(once per plan, an unreachable origin, an origin that gains its first
commit), a worktree made again over an old one, its removal with the
record pruned and the branch kept, and a missing `ref` (the 500's
message).

A fork works in its source's folder, worktree or not; the removal skips a
folder another conversation that is not archived still works in, so
archiving either one leaves the other's checkout.

## Hooks

`hook_config` on `POST /api/conversations` and `POST /api/hooks`:
`ActorBox.Conversations.Hooks` ports the SDK's `hooks` package for
command hooks (`HookConfig`, `HookMatcher`, `HookExecutor`,
`HookManager`, `HookEventProcessor`) and the agent server's
`hooks_service.load_hooks`.

- `POST /api/hooks`: the project's `.openhands/hooks.json` and the
  user's `$OH_PERSISTENCE_DIR/hooks.json` (each optional), merged with the
  project's matchers first; a file that does not validate or holds no
  hook is left out; `hook_config: null` when none is left. The legacy
  `{"hooks": ...}` wrapper and PascalCase event names are read as Python
  reads them. The answer writes `async` (the alias), as does a
  conversation's `hook_config` in the info answers; saved state and
  events keep `async_`.
- The conversation's hooks load with its plugins (once per server
  process): the `hook_config` state update, then the SessionStart hooks;
  their additional context becomes one environment message right after
  the system prompt.
- A user message runs the UserPromptSubmit hooks before it is saved:
  their context extends the message, a block is kept in
  `blocked_messages` and the next step ends the turn (`finished`)
  without calling the model (that step counts toward `max_iterations`).
  An action runs the PreToolUse hooks before
  it is saved: a block is kept in `blocked_actions`, and the batch
  answers it with a `UserRejectObservation` (`rejection_source: "hook"`)
  instead of running it; a blocked finish does not finish. An
  observation runs the PostToolUse hooks (they cannot block). Each hook
  leaves a `HookExecutionEvent` before the event it ran for, which keeps
  the parent it had before its hooks ran, as Python's tree stamps it.
- Stop hooks run when a run would end `finished` (not while a decision
  card waits), with the state lock released; a pause or a message
  meanwhile wins. A denial sends "[Stop hook feedback] <context or
  reason>" to the model and the run goes on.
- A hook is `/bin/sh -c <command>` in the workspace, the `HookEvent` JSON
  on stdin, the sanitized environment plus `OPENHANDS_PROJECT_DIR`,
  `OPENHANDS_SESSION_ID`, `OPENHANDS_EVENT_TYPE`, `OPENHANDS_TOOL_NAME`
  and `PLUGIN_ROOT`. The exit code sets success (0) and exit 2 blocks;
  whatever the exit code, a JSON object on stdout may give `decision`
  (`deny` blocks), `reason`, `additionalContext` and `continue` (false
  blocks). It runs in a session of its own, so a
  timeout ("Hook timed out after N seconds") stops what it started:
  TERM, then KILL a second later. An async hook is started and not
  waited for; it is stopped at its timeout.
- Not ported: prompt and agent hooks (an LLM's verdict; 501 at launch),
  SessionEnd hooks (Python runs them when a conversation closes), and
  plugins' hooks (plugins answer 501).

`HookDefinition`'s schema reports `command` as required for clients,
while the model defaults it to `""`; `gen_settings_schema.py` validates
by the model, so a prompt hook without a command validates as in
Python.

Recorded: "hooks: the route" (both files, either off, no project dir,
an unknown event, an empty file, a prompt hook without a prompt, no
file, a bad body), "hooks: session start and user prompt hooks" (context
at session start and on a message, a blocked message), and "hooks: tool
hooks and a stop hook" (a denied and an allowed action, a failing
PostToolUse hook, a Stop hook that refuses the first finish), and "hooks: a blocked
message at the iteration limit" (the run ends after the blocked step, so
the Stop hook does not run).

## Forking

`POST /api/conversations/{id}/fork` (Canvas's "branch from here", with
`from_event_id`): `Lifecycle.fork/3` ports `fork_conversation` and
`LocalConversation.fork`.

- The fork copies the source's events: all of them, with the source's
  HEAD; or, with `from_event_id`, the branch up to that event (its path
  to the root, root first), with HEAD there. Event files keep their ids
  and are renumbered from 0. An event whose parent's file is lost links
  to the event before it, as the branch walk bridges.
- Its stored configuration is the source's (`conversation_id`,
  `initial_message`, secrets, client tools, hooks and the rest included),
  with a new id, the request's `title`, its `tags` (or none), fresh times,
  `forked_from_conversation_id` and `forked_from_event_id`; `metrics`
  null when `reset_metrics` (the default).
- Its state is a new one (`idle`, no `last_user_message_id`) with the
  source's agent, workspace, budget and limits, then the source's
  activated skills and path rules, agent state, ambient plugin records,
  runtime MCP servers and secrets; stats start empty unless
  `reset_metrics` is false. Running it goes on from the copied history.
- A taken id is 409 ("Conversation with id ... already exists"), an
  unknown source 404 ("Source conversation not found"), an unknown
  `from_event_id` 404 ("Unknown from_event_id: ..."). Without a body the
  fork gets a random id. Tags go through the same server-owned tag check
  as a create.
- The source is read under its state lock, so a fork taken during a
  step waits for the step to end, as Python's does.

Without a secret key the saved agent's API key is redacted. Python's
fork loads its agent from that saved state, so its run fails with the
invalid-key error. actor-box gives the fork the source's agent as loaded,
so it runs until the server restarts (then the same error, as for any
conversation saved without a key). The recordings set a key.

Recorded: "fork: the whole conversation" (a title and tags, the fork run
on with the source's history, a taken id, an unknown source) and "fork:
from an event, keeping metrics" (an unknown event, the branch at a user
message, run again).
