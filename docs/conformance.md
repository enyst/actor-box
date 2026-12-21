# Conformance

What actor-box passes of the Python server's own verification, family by
family (feature-map IDs from `openhands-agent-server`'s `verify-agent-server`
skill, at `d4ad53b`). "Recipes" counts the commands of a family that were
run against actor-box; "blocked" ones need something not ported yet.

| Family | Status | Evidence |
|---|---|---|
| F01 Server status | doctor passes; liveness, health, readiness pass; `server_info` capabilities are empty on purpose until features exist | `control-agent-server doctor`, `map run --file F01` |
| F02 Authentication | 25 recipe commands pass (HTTP key rules, every socket rejection and close code, legacy socket keys, the 10 s auth timeout, all CORS cases). Blocked: the bullets that need a conversation, bash commands, the workspace cookie, restarts | see below |
| F03 Deferred init | not started | |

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

## Harness changes needed

Both belong in `enyst/openhands-agent-server`, in a verify-skill PR:

1. `launch --server-command`, so actor-box runs under the harness like the
   Python server (restarts, `--jwt-issuer`, `--no-auth`, state and logs).
2. Recipes compare `build_git_sha` with the Python checkout's HEAD; under
   another implementation they should compare with that server's own.

## Contract files

Taken from the Python server at `enyst/openhands-agent-server@d4ad53b`
(version 1.67.0), the commit OpenHands Experimental pins:

- `priv/contract/openapi.json`: the document a running Python server serves
  at `/openapi.json` (168 paths, status and `/v1` routes included), without
  the `servers` entry, which both servers add when `OH_WEB_URL` has a path.
  It is not the smaller public document the Python release tooling exports.
- `priv/contract/routes.json`: every local-mode route in registration order
  (`control-agent-server map routes`, Docker-runtime routes left out), plus
  the `HEAD` methods FastAPI registers for `/openapi.json`, `/docs`,
  `/docs/oauth2-redirect` and `/redoc`.
- `priv/contract/reader_routes.txt`: the routes an `api:read` token may call
  (`tests/agent_server/reader_routes.txt` in the Python repository).

`/docs` and `/redoc` are FastAPI's generated HTML pages; the Python feature
map leaves them unmapped, and actor-box answers them with 501 for now.
