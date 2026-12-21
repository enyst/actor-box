"""Record Starlette's verdicts for ActorBox.Static and ActorBox.Mime tests:
FileResponse._parse_range_header on Range headers (file size 20), and
mimetypes.guess_type on file names with Python's built-in tables only
(no system mime.types, which differ per machine).

  cd /tmp && python -I .../gen_static.py > .../test/fixtures/static_starlette.json
"""
import json, mimetypes, sys

from starlette.responses import FileResponse, MalformedRangeHeader, RangeNotSatisfiable

SIZE = 20
headers = [
    "bytes=0-4", "bytes=15-", "bytes=-5", "bytes=-500", "bytes=5-500", "bytes=0-1, 5-6",
    "bytes=0-5, 3-8", "bytes=5-6,0-1", "bytes=0-1,2-3", "bytes=20-30", "bytes=19-19",
    "items=0-1", "bytes", "bytes=", "bytes=a-b", "bytes=5-2", "BYTES = 0-1", " bytes=0-1",
    "bytes=0-1,,", "bytes=-", "bytes=1", "bytes=-0", "bytes=+1-2", "bytes=1_0-12",
    "bytes= 3 - 4 ", "bytes=0-0", "bytes=-20", "bytes=-21", "bytes=21-", "bytes=1.0-2",
    "bytes=0-1,a-b", "bytes=0-1, 30-40", "bytes=10-5,0-1", "bytes=0-1=2",
]
ranges = []
for h in headers:
    try:
        ranges.append({"header": h, "ok": [list(r) for r in FileResponse._parse_range_header(h, SIZE)]})
    except MalformedRangeHeader as e:
        ranges.append({"header": h, "malformed": e.content})
    except RangeNotSatisfiable:
        ranges.append({"header": h, "unsatisfiable": True})

db = mimetypes.MimeTypes(filenames=())
names = ["a.html", "a.HTML", "a.htm", "a.js", "a.mjs", "a.json", "a.css", "a.svg", "a.svgz",
         "a.png", "a.wasm", "a.woff2", "a.map", "a.md", "a.txt", "README", ".bashrc", "..x",
         "a.tar.gz", "a.tgz", "a.TGZ", "a.gz", "a.Z", "a.z", "a.tar.Z", "a.json.br",
         "a.b.c", "dir.d/file", "a.", "a.tar.bz2", "a.tbz2", "a.xz", "a.txz", "a.pdf", "a.ico"]
mime = [{"path": "/srv/" + n, "type": db.guess_type("/srv/" + n)[0]} for n in names]

json.dump({"size": SIZE, "ranges": ranges, "mime": mime}, sys.stdout, indent=1)
print()
