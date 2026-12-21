"""Record Python's json.loads verdict on raw request bodies, as Starlette's
request.json() sees them (bytes in), for ActorBox.PyJSON's tests.

Each case is {"in": <latin-1 view of the bytes>, then one of
  "ok": <canonical form of the value>,
  "error": <JSONDecodeError msg>, "pos": <char index>,
  "exception": <other exception type, e.g. UnicodeDecodeError>}.
The canonical form keeps key order and spells floats with repr().
"""
import json, sys


def canon(v):
    if isinstance(v, dict):
        return "{" + ",".join(canon(k) + ":" + canon(x) for k, x in v.items()) + "}"
    if isinstance(v, list):
        return "[" + ",".join(canon(x) for x in v) + "]"
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=True)
    if isinstance(v, bool) or v is None:
        return json.dumps(v)
    if isinstance(v, int):
        return str(v)
    return repr(v)


cases = [b'', b' ', b'not json', b'{} x', b'{"a":', b'{a:1}', b'{"a" 1}', b'{"a":1 "b":2}',
         b'{"a":1,}', b'[1,]', b'[1 2]', b'"abc', b'"a\nb"', b'"a\\x"', b'"\\u12"',
         b'"\\ud83d\\ude00"', b'"\\ud83d"', b'\xef\xbb\xbf{}', b'\xff', b'NaN', b'-Infinity',
         b'[Infinity]', b'1e400', b'-1e400', b'1e-400', b'1.5E+3', b'-0', b'-0.0', b'01', b'1.',
         b'.5', b'-', b'tru', b'nul', b'{"a":1,"a":2,"b":3}', '{"\u00e9":"\u00fc"} x'.encode(),
         '"\u00e9\u00e9" y'.encode(), b'[1,2', b'{"a":[}', b'{"a"', b'{', b'[', b'"\x00"',
         b'"\t"', b'  {"a" : 1 }  ', b'{"a":1,"b"}', b'{"a":1, }', b'[1, ]', b'1 2',
         b'12345678901234567890123', b'0.1', b'1e16', b'1e15', b'123456789012345678.0',
         b'0.0001', b'0.00001', b'-1.5e-7', b'[true,false,null]', b'"\\/\\b\\f\\n\\r\\t\\"\\\\"',
         '"\u2028\U0001F600"'.encode(), b'{"b":1,"a":{"d":[],"c":{}}}', b'\t\n\r 7 \r\n\t']
out = []
for c in cases:
    entry = {"in": c.decode("latin-1")}
    try:
        entry["ok"] = canon(json.loads(c))
    except json.JSONDecodeError as e:
        entry["error"], entry["pos"] = e.msg, e.pos
    except Exception as e:
        entry["exception"] = type(e).__name__
    out.append(entry)
json.dump(out, sys.stdout, ensure_ascii=False, indent=1)
print()
