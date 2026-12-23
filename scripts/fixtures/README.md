# Test fixtures from the Python server

`test/fixtures/jwt_joserfc.json` holds tokens signed by joserfc (the Python
server's JWT library) and the Python server's own verdict on each
(`verify_token`, at the fixture's fixed `now`). actor-box's tests require the
same verdicts. Regenerate from a checkout of `openhands-agent-server` with
its environment synced (`uv sync`):

```sh
cd /tmp   # keep the checkout's modules off the path except through the venv
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_jwt.py > $ACTOR_BOX/test/fixtures/jwt_joserfc.json
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/expect_jwt.py $ACTOR_BOX/test/fixtures/jwt_joserfc.json
```

The fixture's private key exists only so a later test can sign new cases;
it protects nothing.

## Static files

`test/fixtures/static_starlette.json` records Starlette's `Range` header
parsing and Python's `mimetypes` guesses (built-in tables only);
`priv/python/mimetypes.json` holds those tables for the server, which then
reads the system's `mime.types` files as Python does:

```sh
cd /tmp
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_static.py > $ACTOR_BOX/test/fixtures/static_starlette.json
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_mime.py > $ACTOR_BOX/priv/python/mimetypes.json
```

## Request bodies

`test/fixtures/pyjson_cases.json` records Python's `json.loads` on raw
request bytes (value, or error message and position).
`test/fixtures/init_request_fastapi.json` records FastAPI's answer to
`InitRequest` bodies, through a one-route app with the agent server's own
422 handler. Regenerate both the same way:

```sh
cd /tmp
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_pyjson.py > $ACTOR_BOX/test/fixtures/pyjson_cases.json
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_validation.py \
  $ACTOR_BOX/scripts/fixtures/init_request_cases.json > $ACTOR_BOX/test/fixtures/init_request_fastapi.json
```

## Cipher

`test/fixtures/cipher_sdk.json` holds Fernet tokens the SDK's `Cipher` made
under a current and a previous key, one made from fixed parts (timestamp and
IV) that actor-box must reproduce byte for byte, and tokens it must refuse:

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_cipher.py > $ACTOR_BOX/test/fixtures/cipher_sdk.json
```
