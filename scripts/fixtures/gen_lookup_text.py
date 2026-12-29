"""Writes `test/fixtures/lookup_text.json`: how httpx's `response.text`
decodes a LookupSecret's answer, for Content-Type spellings of the charsets
actor-box decodes, an unknown charset and none, as `SecretSource.get_value`
returns it. (Other codecs Python knows, ISO-8859-15 say, are read as UTF-8
by actor-box: not recorded.)

Run with the agent-server's venv:

  $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_lookup_text.py > $ACTOR_BOX/test/fixtures/lookup_text.json
"""

import base64
import json
import sys
from importlib.metadata import version

import httpx

CAFE = b"caf\xe9"
CASES = [
    ("text/plain; charset=IBM819", CAFE),
    ("text/plain; charset=iso-8859-1", CAFE),
    ("text/plain; charset=ISO_8859-1:1987", CAFE),
    ("text/plain; charset=\"Latin-1\"", CAFE),
    ("text/plain; charset=l1", CAFE),
    ("text/plain; charset=csISOLatin1", CAFE),
    ("text/plain; charset=cp819", CAFE),
    ("text/plain; charset=windows-1252", b"\x80\x81\x93q\x94"),
    ("text/plain; charset=CP1252", b"\x80"),
    ("text/plain; charset=US-ASCII", CAFE),
    ("text/plain; charset=ANSI_X3.4-1968", CAFE),
    ("text/plain; charset=utf8", "café".encode()),
    ("text/plain; charset=UTF-8", b"bad-\xff-\xe2\x82"),
    ("text/plain; charset=utf-8-sig", b"\xef\xbb\xbfcaf\xc3\xa9"),
    ("text/plain; charset=utf-16", b"\xff\xfec\x00a\x00"),
    ("text/plain; charset=UTF-16BE", b"\x00c\x00a"),
    ("text/plain; charset=utf-16le", b"c\x00a\x00"),
    ("text/plain; charset=utf-32", b"\xff\xfe\x00\x00c\x00\x00\x00"),
    ("text/plain; charset=utf-32-be", b"\x00\x00\x00c"),
    ("text/plain; charset=no-such-codec", "café".encode()),
    ("text/plain", b"plain-\xff"),
    ("application/octet-stream", "café".encode()),
]


def main():
    out = {
        "generated_from": {"httpx": version("httpx")},
        "cases": [
            {
                "content_type": ct,
                "body": base64.b64encode(body).decode(),
                "text": httpx.Response(200, headers={"content-type": ct}, content=body).text,
            }
            for ct, body in CASES
        ],
    }
    json.dump(out, sys.stdout, indent=1, ensure_ascii=False)
    print()


if __name__ == "__main__":
    main()
