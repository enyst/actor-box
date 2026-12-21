"""Sign JWT fixtures with joserfc (the Python server's library) for actor-box tests."""
import json, sys
from joserfc import jwt, jwk

NOW = 1_800_000_000
es = jwk.ECKey.generate_key("P-384")
ed = jwk.OKPKey.generate_key("Ed25519")
other = jwk.ECKey.generate_key("P-384")

def tok(key, kid, alg="ES384", **over):
    claims = {"iss": "https://canvas.test", "aud": "agent-server", "sub": "github:1",
              "name": "QA Member", "scope": "api", "nbf": NOW - 60, "iat": NOW - 60, "exp": NOW + 600}
    for k, v in over.items():
        if v is None: claims.pop(k, None)
        else: claims[k] = v
    return jwt.encode({"alg": alg, "kid": kid}, claims, key, algorithms=[alg])

out = {
  "now": NOW,
  "keys": {
    "es": {"kid": "es-1", "public_jwk": json.dumps(es.as_dict(private=False)), "public_pem": es.as_pem(private=False).decode()},
    "ed": {"kid": "ed-1", "public_jwk": json.dumps(ed.as_dict(private=False)), "public_pem": ed.as_pem(private=False).decode()},
    "es_private_jwk": json.dumps(es.as_dict(private=True)),
  },
  "tokens": {
    "es_api": tok(es, "es-1"),
    "es_read": tok(es, "es-1", scope="api:read"),
    "es_init": tok(es, "es-1", scope="init"),
    "es_aud_list": tok(es, "es-1", aud=["other", "agent-server"]),
    "ed_api": tok(ed, "ed-1", alg="EdDSA"),
    "expired": tok(es, "es-1", nbf=NOW - 3000, iat=NOW - 3000, exp=NOW - 100),
    "within_leeway": tok(es, "es-1", nbf=NOW - 600, iat=NOW - 600, exp=NOW - 10),
    "not_yet": tok(es, "es-1", nbf=NOW + 300, iat=NOW, exp=NOW + 900),
    "too_long": tok(es, "es-1", nbf=NOW - 60, exp=NOW + 7200),
    "wrong_aud": tok(es, "es-1", aud="someone-else"),
    "wrong_iss": tok(es, "es-1", iss="https://evil.test"),
    "no_exp": tok(es, "es-1", exp=None),
    "no_nbf": tok(es, "es-1", nbf=None),
    "unpermitted_scope": tok(es, "es-1", scope="api admin"),
    "no_scope": tok(es, "es-1", scope=None),
    "unknown_kid": tok(es, "nope"),
    "other_key_same_kid": tok(other, "es-1"),
    "iat_future": tok(es, "es-1", iat=NOW + 600),
  },
}
t = out["tokens"]["es_api"].split(".")
sig = t[2]
out["tokens"]["tampered"] = ".".join([t[0], t[1], ("A" if sig[0] != "A" else "B") + sig[1:]])
json.dump(out, sys.stdout, indent=1)
