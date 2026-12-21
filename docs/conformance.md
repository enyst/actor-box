# Conformance

What actor-box passes of the Python server's own verification, family by
family (feature-map IDs from `openhands-agent-server`'s `verify-agent-server`
skill, at `d4ad53b`). "Recipes" counts the commands of a family that were
run against actor-box; "blocked" ones need something not ported yet.

| Family | Status | Evidence |
|---|---|---|
| F01 Server status | doctor passes; liveness, health, readiness pass; `server_info` capabilities are empty on purpose until features exist | `control-agent-server doctor`, `map run --file F01` |
| F02 Authentication | 25 recipe commands pass (HTTP key rules, every socket rejection and close code, legacy socket keys, the 10 s auth timeout, all CORS cases). Blocked: the bullets that need a conversation, bash commands, the workspace cookie, restarts | see below |
| F03 Deferred init | The dormant and init bullets that need no conversation match the Python server byte for byte (35 of 36 probes identical; the 36th is `/v1/models` after init, not ported). Blocked: webhooks, bash, the events socket, worktrees, run limits (Phase 2), the child launcher, restarts (harness `launch`) | see below |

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

## Harness changes needed

Both belong in `enyst/openhands-agent-server`, in a verify-skill PR:

1. `launch --server-command`, so actor-box runs under the harness like the
   Python server (restarts, `--jwt-issuer`, `--no-auth`, state and logs).
2. Recipes compare `build_git_sha` with the Python checkout's HEAD; under
   another implementation they should compare with that server's own.

## Contract files

Taken from the Python server at `enyst/openhands-agent-server@d4ad53b`
(version 1.67.0), the commit OpenHands Experimental pins:

- `priv/contract/openapi.json`: the bytes a running Python server serves at
  `/openapi.json` (168 paths, 624 schemas, status and `/v1` routes
  included), without the `servers` entry, which both servers append when
  `OH_WEB_URL` has a path. actor-box serves these bytes as they are. It is
  not the smaller public document the Python release tooling exports.
  FastAPI builds the document on its first request and keeps it, and the
  tool schemas in it depend on which tools were loaded by then: a dormant
  Python server can serve fewer (570 schemas at the same commit). The
  snapshot is the fully loaded one.
- `priv/contract/routes.json`: every local-mode route in registration order
  (`control-agent-server map routes`, Docker-runtime routes left out), plus
  the `HEAD` methods FastAPI registers for `/openapi.json`, `/docs`,
  `/docs/oauth2-redirect` and `/redoc`.
- `priv/contract/reader_routes.txt`: the routes an `api:read` token may call
  (`tests/agent_server/reader_routes.txt` in the Python repository).

`/docs` and `/redoc` are FastAPI's generated HTML pages; the Python feature
map leaves them unmapped, and actor-box answers them with 501 for now.
