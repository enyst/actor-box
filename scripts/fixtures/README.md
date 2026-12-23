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

## Settings

`priv/python/settings_models.json` is the settings models as data, for
`ActorBox.Settings.Model`: the validation JSON schema of `PersistedSettings`
(descriptions and UI metadata dropped; the free-form `str` branch that
`SkipJsonSchema` hides from the published schema shown), and per model what
the schema cannot say: fields a dump leaves out, computed fields, the
`extra` policy, `SecretField` options, `default_factory` values (as the
input that validates to them; the clock factory of
`AgentContext.current_datetime` as a marker), the compact MCP serializer,
and the constants the migrations need. `test/fixtures/settings_pydantic.json`
records what `PersistedSettings.from_persisted` and `FileSettingsStore` make
of settings files: dumps in each secret mode, pydantic's errors, the
exceptions, the store's verdicts, and the bytes of a plaintext save.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_schema.py > $ACTOR_BOX/priv/python/settings_models.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings.py > $ACTOR_BOX/test/fixtures/settings_pydantic.json
```

The same model data covers the bodies of the settings routes
(`MCPServerPatch`, `SecretCreateRequest`) and `secrets.json` (`Secrets`,
`CustomSecret`).

The settings routes: `priv/python/agent_settings_schema.json` and
`priv/python/conversation_settings_schema.json` are the bytes the Python
server serves for the two form schemas (the generator checks that two
exports agree); `test/fixtures/settings_http.json` records the Python
server's answers to the settings, secrets and experimental-feature routes,
scenario by scenario (see the script's docstring and docs/conformance.md):

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_schemas.py $ACTOR_BOX/priv/python
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_http.py $ACTOR_BOX > $ACTOR_BOX/test/fixtures/settings_http.json
```

The cross-check, the Python server's `FileSettingsStore` loading a
`settings.json` that actor-box wrote (`check_settings_store.py`), runs as the
test tagged `:python`:

```sh
ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
```

## Contract files

`priv/contract/openapi.json` is the document a fully loaded Python server
serves (FastAPI builds it on the first request; the script waits for the
tool preload first), without its `servers` entry. `priv/contract/routes.json`
is the local-mode route table in registration order. `reader_routes.txt`
is copied from the checkout. Check out the commit OpenHands Experimental
pins (`config/defaults.json`, `agentServerSource.ref`) first.

`gen_contract.py` needs Chromium where the Python browser tool finds it (on
the `PATH`, in the standard install locations, or in a Playwright browser
cache such as `PLAYWRIGHT_BROWSERS_PATH`): the server's tool preload starts the
browser tool, and when that fails the server carries on with a smaller
document (579 schemas instead of 636 at `637b267`). The script then exits 1
and prints nothing. Write each file next to its destination and rename it
only after the script succeeds, so a failed run leaves the old file alone:

```sh
cd /tmp
C=$ACTOR_BOX/priv/contract
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_contract.py > $C/openapi.json.new &&
  mv $C/openapi.json.new $C/openapi.json || rm -f $C/openapi.json.new
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_routes.py > $C/routes.json.new &&
  mv $C/routes.json.new $C/routes.json || rm -f $C/routes.json.new
cp $AGENT_SERVER/tests/agent_server/reader_routes.txt $ACTOR_BOX/priv/contract/
```

Every other fixture in this folder regenerates unchanged at `637b267`.
