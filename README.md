# actor-box

An Elixir port of the [OpenHands Agent Server](https://github.com/enyst/openhands-agent-server):
the same REST and WebSocket API, served from the BEAM, where every
conversation, every socket and every running tool is its own supervised
process.

The Python server stays the reference. actor-box keeps its public contract
(`priv/contract/openapi.json`, exported from the Python server at version
1.67.0), so the [OpenHands Experimental](https://github.com/enyst/openhands-experimental)
UI and the existing verification harnesses can drive either one.

## Status

Phase 0 has started. What runs today:

- `GET /alive`, `/health`, `/ready`, `/server_info` and `/` with the Python
  server's bodies.
- `GET /openapi.json`, the contract served verbatim.
- Session-key auth on `/api/*` (`X-Session-API-Key` or `Authorization: Bearer`),
  401 with the same body as the Python server.
- First-frame WebSocket auth on `/sockets/bash-events`, closing with 4001 on a
  bad key.
- Every other contract route answers 501 with a plain explanation, never a
  silent 404.

Against this spike, the Python repository's own `control-agent-server doctor`
passes all its checks, and the F01 family of its feature map passes 4 of its
first 5 bullets (the 5th, `server_info` capabilities, is real missing work).

The full plan is in [PLAN.md](PLAN.md); the toolchain and dependency policy is
in [SECURITY.md](SECURITY.md).

## Run it

```sh
scripts/install-toolchain.sh          # Erlang/OTP 29.2.1 + Elixir 1.20.5, checksum-verified
export PATH=/opt/otp-29.2.1/bin:/opt/elixir-1.20.5/bin:$PATH
export LANG=C.UTF-8 ELIXIR_ERL_OPTIONS=+fnu

mix deps.get
mix test
SESSION_API_KEY=change-me PORT=8000 mix run --no-halt
```

Configuration uses the Python server's environment variable names
(`SESSION_API_KEY`, `OH_SESSION_API_KEYS_0..n`, `HOST`, `PORT`), so its
launchers and harnesses work unchanged.

## Drive it with the Python repository's harness

From a checkout of `openhands-agent-server`:

```sh
export PATH="$PWD/.agents/skills/verify-agent-server/scripts:$PATH"
export ACTOR_KEY=change-me
export AGENT_SERVER_VERIFY_RUN=$(control-agent-server attach \
  --url http://127.0.0.1:8000 --key-env ACTOR_KEY --name actor-box --print-run)
control-agent-server doctor
control-agent-server map run --file F01
```

## License

Proposed: MIT, keeping the OpenHands contributors' notice, since this is a
port of MIT-licensed code. See the open questions in PLAN.md.
