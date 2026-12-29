# actor-box

An Elixir port of the [OpenHands Agent Server](https://github.com/enyst/openhands-agent-server):
the same REST and WebSocket API, served from the BEAM, where every
conversation, every socket and every running tool is its own supervised
process.

The Python server stays the reference. actor-box keeps its public contract
(`priv/contract/`, taken from the Python server at version 1.67.0, see
[docs/conformance.md](docs/conformance.md#contract-files)), so the [OpenHands Experimental](https://github.com/enyst/openhands-experimental)
UI and the existing verification harnesses can drive either one.

## Status

Phase 0 (bootstrap) is under way. What runs today:

- Configuration with the Python server's rules: the JSON config file plus
  `OH_*` environment variables (`OH_SESSION_API_KEYS_0`, `OH_AUTH_PUBLIC_KEYS_0_KID`,
  `OH_ALLOW_CORS_ORIGINS_0`, `..._IS_NONE`, ...), and its bind rules.
- The full route table from the contract: unknown paths 404, wrong methods
  405 with `Allow`, and every route not ported yet answers 501 with a plain
  sentence.
- Authentication: session keys in `X-Session-API-Key` only; signed tokens
  (ES384, EdDSA) in `Authorization: Bearer`, with read and write roles and
  the write log; the same on WebSockets (first frame, deprecated query and
  header, 4001 closes, token expiry).
- CORS exactly as the Python server answers it.
- Status routes, `server_info`, and `/openapi.json` served byte for byte.
- Deferred init (`OH_DEFERRED_INIT`): the dormant gate (503 on `/api`, `/v1`,
  the app backends and every socket), `GET`/`POST /api/init` with its key,
  validation, rollback on failure, and the delivered keys, secret, root
  path and environment taking effect.
- Request bodies read as FastAPI reads them: JSON with Python's `json`
  rules and error positions, validated against the contract's own schemas
  with pydantic's coercions and its 422 errors, secrets redacted.
- Static files (`static_files_path`): the `/static` mount and the `/`
  redirect, with Starlette's ranges, ETags and 304 answers.
- Settings and secrets (Phase 1): `GET`/`PATCH /api/settings` with every
  `X-Expose-Secrets` mode and sparse diffs, the two form schemas, the MCP
  server routes, the secrets store and its routes, and the experimental
  switches, matching the Python server's answers and files.
- The front's opt-in credential gate (`OH_EGRESS_SOCKET`): `gate:v1`
  references in the secrets store and on `ohgate1-` provider connections,
  never read back, and model calls for them sent only through the gate's
  Unix socket (a minted lease, then the chat call), as the Python SDK's
  `egress` client does.
- The workspace registry (`GET`/`POST`/`DELETE /api/workspaces`,
  `POST`/`DELETE /api/workspaces/parents`), with `workspaces.json` kept as
  the Python server keeps it.
- Conversation reads (Phase 2, step 1): `GET /api/conversations/search`,
  `/count`, the batch `GET /api/conversations?ids=` and
  `GET /api/conversations/{id}` list and show the conversations a Python
  server left in `conversations_path` (`meta.json`, `base_state.json`),
  broken ones included, with `ConversationInfo` validated and serialized
  by the SDK's own models as data.
- The conversation lifecycle (Phase 2, step 2):
  `POST /api/conversations`, `PATCH`,
  `DELETE`, `POST .../archive` and `GET .../agent_final_response`, writing
  `meta.json`, `base_state.json`, `archived.json`, the event log's state
  updates and pauses, and the owner lease as the Python server does.
- Conversation events without a run (Phase 2, step 3): event search,
  count, get and batch get (`GET .../events/search`, `/count`,
  `/{event_id}`, `GET .../events` with a JSON body, `POST .../events/batch`)
  and the events and session WebSockets (`/sockets/events/{id}`,
  `/sockets/session/{id}`: snapshot, replay by time or seq, live state
  updates, pause on archive, close codes), with the SDK's event models
  generated as data.
- The first agent turn, text only (Phase 2, step 4): an `initial_message`,
  `POST .../events`, `POST .../run`, `/pause`, `/interrupt` and a message
  on either socket run the agent: the system prompt and tool declarations
  generated from the SDK, an OpenAI-compatible Chat Completions call
  (`ActorBox.LLM`, over OTP's `:httpc`; Responses and Anthropic Messages
  adapters are declared but not done), the agent's reply, status
  transitions, token and cost stats, the lease held while running.
  Executing tool calls comes next; a reply that calls a tool ends the run
  in `error` for now.
- The workspace-session cookie (`POST`/`DELETE /api/auth/workspace-session`):
  a random, in-memory, hour-long session that never outlives the minting
  token, with Python's exact `Set-Cookie` per secure context and root path.

The checks so far: `control-agent-server doctor` passes; 25 of the F02
recipes that do not need a conversation pass against actor-box; a dormant
actor-box and a dormant Python server give byte-identical answers to 35
deferred-init requests. The rest of F02 and F03 waits for conversations
(Phase 2). Token verification is tested against
tokens signed by joserfc, the Python server's library, and must reach the
Python server's own verdict on each. See [docs/conformance.md](docs/conformance.md).

The full plan is in [PLAN.md](PLAN.md); the toolchain and dependency policy is
in [SECURITY.md](SECURITY.md).

## Run it

```sh
scripts/install-toolchain.sh          # Erlang/OTP 29.2.1 + Elixir 1.20.5, checksum-verified
export PATH=/opt/otp-29.2.1/bin:/opt/elixir-1.20.5/bin:$PATH
export LANG=C.UTF-8 ELIXIR_ERL_OPTIONS=+fnu

mix deps.get
mix test
```

`mix actor_box.serve` takes the Python server's `--host` and `--port`, and
configuration uses its file and environment variable names, so its launchers
and harnesses work unchanged. Like the Python server, `server_info` reports
the build from `OPENHANDS_BUILD_GIT_SHA` and `OPENHANDS_BUILD_GIT_REF`.
There are two modes, as in the Python server.

### Member sign-in (the intended mode)

This is how actor-box is meant to run behind the OpenHands Experimental UI.
People sign in through the UI's front, which issues short-lived signed tokens;
actor-box only trusts the front's public key and has **no shared session
key**:

```sh
OH_AUTH_PUBLIC_KEYS_0_KID=<kid from the front's JWKS> \
OH_AUTH_PUBLIC_KEYS_0_PUBLIC_KEY='<the front's public JWK or PEM>' \
OH_AUTH_PUBLIC_KEYS_0_ISSUER=<the front's public URL> \
OH_AUTH_PUBLIC_KEYS_0_AUDIENCE=agent-server \
OH_SECRET_KEY=<random secret, for encrypting saved secrets> \
mix actor_box.serve --port 8000
```

`api` tokens write and `api:read` tokens read. In this mode the server
refuses to start with a session key configured, or without `OH_SECRET_KEY`,
exactly as the Python server does.

### Standalone with a shared key (development and harnesses)

```sh
OH_SESSION_API_KEYS_0=change-me mix actor_box.serve --port 8000
```

One shared key, sent in `X-Session-API-Key`. This is the Python server's
standalone mode, used by the verify harness and by agents. It is not the
deployment default behind the UI, which no longer uses a shared key.

## Drive it with the Python repository's harness

From a checkout of `openhands-agent-server`:

```sh
export PATH="$PWD/.agents/skills/verify-agent-server/scripts:$PATH"
export ACTOR_KEY=change-me   # the key the server was started with
export AGENT_SERVER_VERIFY_RUN=$(control-agent-server attach \
  --url http://127.0.0.1:8000 --key-env ACTOR_KEY --name actor-box --print-run)
control-agent-server doctor
control-agent-server map run --file F01
```

## License

Proposed: MIT, keeping the OpenHands contributors' notice, since this is a
port of MIT-licensed code. See the open questions in PLAN.md.
