"""Record the Python server's own verdict (verify_token) for each fixture token."""
import json, sys
import joserfc._rfc7519.claims as claims
from openhands.agent_server.jwt_auth import AuthPublicKey, verify_token

path = sys.argv[1]
fx = json.load(open(path))
claims._generate_now = lambda: fx["now"]
keys = [AuthPublicKey(kid=fx["keys"]["es"]["kid"], public_key=fx["keys"]["es"]["public_pem"], issuer="https://canvas.test", audience="agent-server"),
        AuthPublicKey(kid=fx["keys"]["ed"]["kid"], public_key=fx["keys"]["ed"]["public_jwk"], issuer="https://canvas.test", audience="agent-server")]
expected = {}
for name, token in fx["tokens"].items():
    v = verify_token(token, keys, max_lifetime_seconds=3600, leeway_seconds=30)
    expected[name] = None if v is None else {"kid": v.kid, "subject": v.subject, "scopes": sorted(v.scopes), "expires_at": v.expires_at, "name": v.name}
fx["python_verdicts"] = expected
json.dump(fx, open(path, "w"), indent=1)
print({k: (v["scopes"] if v else None) for k, v in expected.items()})
