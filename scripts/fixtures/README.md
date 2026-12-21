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
