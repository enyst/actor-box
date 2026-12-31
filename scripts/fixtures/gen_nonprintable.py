"""The code points Python's str.isprintable() rejects, as ranges.

`repr` escapes these (\\xhh, \\uhhhh, \\Uhhhhhhhh); actor-box's
`Validators.py_repr` reads the ranges at compile time.

    python -I scripts/fixtures/gen_nonprintable.py > priv/python/nonprintable.json
"""

import json
import sys
import unicodedata

ranges = []
start = None
for code in range(0x110000):
    blocked = not chr(code).isprintable()
    if blocked and start is None:
        start = code
    elif not blocked and start is not None:
        ranges.append([start, code - 1])
        start = None
if start is not None:
    ranges.append([start, 0x10FFFF])

json.dump(
    {"generated_from": {"python": sys.version.split()[0], "unicode": unicodedata.unidata_version}, "ranges": ranges},
    sys.stdout,
    separators=(",", ":"),
)
sys.stdout.write("\n")
