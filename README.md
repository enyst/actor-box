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
- Status routes, `server_info`, and `/openapi.json` served verbatim.

The checks so far: `control-agent-server doctor` passes, and 25 of the F02
recipes that do not need a conversation pass against actor-box; the rest of
F02 waits for conversations (Phase 2). Token verification is tested against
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
OH_SESSION_API_KEYS_0=change-me mix actor_box.serve --port 8000
```

`mix actor_box.serve` takes the Python server's `--host` and `--port`, and
configuration uses its file and environment variable names, so its launchers
and harnesses work unchanged.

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
