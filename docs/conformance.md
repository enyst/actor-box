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
| F18 Settings and secrets | Under the harness 27 of 40 entries pass (Preconditions included): defaults, both schemas, auth, the LLM patch, every exposure mode, round trips, agent, conversation and misc diffs, rejected bodies, the agent-kind switch, secret upsert, list, read, delete and names, encryption at rest, the SDK's `RemoteWorkspace`, the experimental list, unreadable and missing files, no cipher, any key string, empty and placeholder values, the secret-name contract, a lost key and a supported rotation. Fail: the bullets that create LLM or agent profiles or activate them (F20, F21 and F22 routes: 501), two whose secret count is off because an earlier failed bullet left its secret behind, conversations (`F18.experimental-switch`) and projects (`F18.experimental-file-changes`). Two fail against the Python server too: `F18.upgrade-from-release` finds no `v*` tag in a checkout whose remote is not `origin`, and `F18.corrupted-files` expects 409 for the retired `conversation_reactions` switch, which Python answers 404 (`Unknown experimental feature`) | see below |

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

## F18, how it was run

Recorded at `enyst/openhands-agent-server@637b267`, the commit OpenHands
Experimental pins since 2026-12-23 (`config/defaults.json`,
`agentServerSource.ref`). The settings models, both form schemas and every
answer below are the same at `d4fef85`, the pin before it. They differ from
`d4ad53b`, where the contract files below were taken: between the two, the
server message queue was removed (`SendMessageRequest` has no `delivery`
field, so a conversation diff's `initial_message` takes no delivery value),
and the "Queue messages" experimental feature became client-only, with the
description that says so.

`scripts/fixtures/gen_settings_http.py` drives the Python server in process
(FastAPI's TestClient, the server's own `create_app`) through nine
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
byte-order mark, an upper-case copy of the id). `test/actor_box/settings_http_test.exs` replays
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

What actor-box does not do yet: activating a stored LLM profile, or naming
a stored agent profile, through `PATCH /api/settings` or `?agent_profile_id=`
answers 501, since the profile stores are not ported. The id lookup itself
is Python's (`str(data.get("id"))` over the well-named, readable JSON objects
in `agent-profiles/`), so only an id that a stored profile carries answers
501; a name or id that matches nothing gets Python's 404, as does a missing meta-profile, and a
stored meta-profile that validates is applied. Python's experimental-feature
cache (keyed on the file's time and size) is not needed: actor-box reads the
file on every call. The telemetry consent refresh after a misc-settings
change is a no-op, as actor-box sends no telemetry.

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
schemas at `637b267`).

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

Taken from the Python server at `enyst/openhands-agent-server@637b267`
(version 1.67.0), the commit OpenHands Experimental pins
(`config/defaults.json`, `agentServerSource.ref`). Regenerate them with
`scripts/fixtures/gen_contract.py` and `gen_routes.py` (see
`scripts/fixtures/README.md`); both reproduce the earlier `d4ad53b` files
byte for byte. From `d4ad53b` to `637b267` the server message queue went
away (the two `queued_messages` routes and the `QueuedMessage` schema),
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
