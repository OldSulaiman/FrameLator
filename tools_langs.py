# Extracts the translation core's language table (core/src/langs.rs) into JSON for the app.
import re, sys, json
src = open(sys.argv[1]).read()
consts = {k: v.replace('\\"', '"') for k, v in re.findall(r'const (\w+): &str = "((?:[^"\\]|\\.)*)";', src)}
out = []
for m in re.finditer(r'lang!\(\s*"([^"]*)",\s*"([^"]*)",\s*"([^"]*)",\s*(true|false),\s*"([^"]*)",\s*"([^"]*)",\s*"([^"]*)",\s*"([^"]*)",\s*(None|Some\("([^"]*)"\)),\s*(\w+|"(?:[^"\\]|\\.)*")\)', src):
    f = m[11]
    fonts = json.loads(f) if f.startswith('"') else consts[f]
    out.append(dict(code=m[1], name=m[2], native=m[3], rtl=m[4] == "true", google=m[5], azure=m[6], deepl=m[7], libre=m[8], local=m[10], fonts=fonts))
needs = {c: [int(x, 16) for x in re.findall(r'0x([0-9A-Fa-f]+)', chars)] for c, chars in re.findall(r'\("(\w+)", &\[([^\]]*)\]\)', src)}
print(json.dumps({"langs": out, "needs": needs}, ensure_ascii=False))
