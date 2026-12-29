# Разбор конфигов Apache и Caddy: вложенность блоков и запреты адресов.
# check_conf.py apache|caddy ФАЙЛ; адреса на stdin: «- адрес» запрещён, «+ адрес» разрешён
import re, sys
kind, text = sys.argv[1], open(sys.argv[2], encoding="utf8").read()
def bad(m): print(m); sys.exit(1)
denied = []
if kind == "apache":
    stack = []
    for n, l in enumerate(text.splitlines(), 1):
        l = l.strip()
        if l.startswith("</"):
            if not stack or stack.pop() != l[2:-1]: bad(f"строка {n}: лишнее {l}")
        elif l.startswith("<"):
            if not l.endswith(">"): bad(f"строка {n}: {l}")
            stack.append(l[1:-1].split()[0])
    if stack: bad(f"не закрыто: {stack}")
    denied = [(re.compile(x), None) for x in re.findall(r'<LocationMatch "(.*)">', text)]
else:
    depth = 0
    for n, l in enumerate(text.splitlines(), 1):
        l = re.sub(r"`[^`]*`", "", l.strip())
        if l.startswith("#"): continue
        depth += (l.endswith("{")) - (l == "}")
        if depth < 0: bad(f"строка {n}: лишняя скобка")
    if depth: bad("скобки не сходятся")
    used = set(re.findall(r"^\s+\w[\w ]* (@ws_\w+)", text, re.M)); have = set(re.findall(r"^\s+(@ws_\w+) ", text, re.M))
    if used != have: bad(f"условия: описаны {have - used}, использованы {used - have}")
    if re.search(r"path_regexp.*\(\?[!=<]", text): bad("Go не понимает просмотр вперёд")
    for name, body in re.findall(r"(@ws_(?:dot|deny\d+)) \{\n(.*?)\n    \}", text, re.S):
        no = re.search(r"not path (\S+)", body)
        denied.append((re.compile(re.search(r"`(.*)`", body)[1]), no and no[1].rstrip("*")))
for l in sys.stdin:
    want, url = l.split()
    got = any(r.search(url) and not (no and url.startswith(no)) for r, no in denied)
    if got != (want == "-"): bad(f"{url}: {'запрещён' if got else 'разрешён'}, ожидалось наоборот")
