# Какие адреса заблокировал бы фильтр: f2b_match.py ФИЛЬТР ЖУРНАЛ. Упрощённая замена fail2ban-regex:
# дата вырезается из строки, <HOST> заменяется шаблоном адреса.
import re, sys
conf = re.sub(r"\n[ \t]+", "\n+", open(sys.argv[1], encoding="utf8").read()).split("\n")
rules, key = [], ""
for line in conf:
    if line.startswith("+"): rules += [line[1:]] if key == "failregex" else []
    elif "=" in line and not line.startswith("#"):
        key, value = (x.strip() for x in line.split("=", 1))
        if key == "failregex": rules.append(value)
rules = [re.compile(r.replace("<HOST>", r"(?P<h>\d+\.\d+\.\d+\.\d+|[0-9a-f:]*:[0-9a-f:]+)", 1)) for r in rules]
date = re.compile(r'"ts":\d{10}|\d{4}/\d\d/\d\d \d\d:\d\d:\d\d|\d\d/\w{3}/\d{4}:\d\d:\d\d:\d\d [+-]\d{4}|\w{3} \w{3} \d\d \d\d:\d\d:\d\d\.\d+ \d{4}')
for line in open(sys.argv[2], encoding="utf8"):
    line = date.sub("", line.rstrip("\n"), count=1)
    m = next((m for m in (r.search(line) for r in rules) if m), None)
    if m: print(m["h"])
