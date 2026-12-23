"""Fernet tokens from the SDK's Cipher, for ActorBox.Cipher's tests.

Run with the agent-server's venv:
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I scripts/fixtures/gen_cipher.py > test/fixtures/cipher_sdk.json
"""

import base64
import json
import sys

from cryptography.fernet import Fernet
from pydantic import SecretStr

from openhands.sdk.utils.cipher import Cipher

KEY = "actor-box test key: not a secret"
OLD = "an older key"
PLAINTEXTS = ["", "sk-test-123", "é ✅ unicode", "x" * 15, "y" * 16, "z" * 100]

current = Cipher(KEY)
old = Cipher(OLD)
cases = []
for text in PLAINTEXTS:
    cases.append({"key": "current", "plaintext": text, "token": current.encrypt(SecretStr(text))})
    cases.append({"key": "old", "plaintext": text, "token": old.encrypt(SecretStr(text))})

# Fixed timestamp and IV, so the Elixir encoder must match byte for byte.
raw_key = base64.urlsafe_b64encode(__import__("hashlib").sha256(KEY.encode()).digest())
fixed = Fernet(raw_key)._encrypt_from_parts(b"sk-fixed", 1_700_000_000, b"\x01" * 16).decode()

token = current.encrypt(SecretStr("tamper"))
raw = bytearray(base64.urlsafe_b64decode(token))
raw[-1] ^= 1
tampered = base64.urlsafe_b64encode(bytes(raw)).decode()

json.dump(
    {
        "key": KEY,
        "previous": OLD,
        "cases": cases,
        "fixed": {"plaintext": "sk-fixed", "timestamp": 1_700_000_000, "iv_byte": 1, "token": fixed},
        "invalid": [tampered, "", "not a token", token[:-4], "gAAAAA"],
        "rotated_is_current": Cipher(KEY, [OLD]).is_current(Cipher(KEY, [OLD]).rotate(cases[3]["token"])),
    },
    sys.stdout,
    ensure_ascii=False,
    indent=1,
)
print()
