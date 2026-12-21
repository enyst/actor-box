"""Write Python's built-in mimetypes tables (no system files read), for
ActorBox.Mime. The server then reads the same system mime.types files
Python's mimetypes.init reads, in the same order, over these defaults.

Run with the Python the contract was taken from, from outside the repo:
  cd /tmp && python -I .../gen_mime.py > .../priv/python/mimetypes.json
"""
import json, mimetypes, sys

db = mimetypes.MimeTypes(filenames=())
json.dump(
    {
        "python": sys.version.split()[0],
        "knownfiles": mimetypes.knownfiles,
        "suffix_map": db.suffix_map,
        "encodings_map": db.encodings_map,
        "types_map": db.types_map[True],
    },
    sys.stdout,
    indent=1,
    sort_keys=True,
)
print()
