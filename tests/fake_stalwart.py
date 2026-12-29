#!/usr/bin/env python3
# Заменитель stalwart-cli и stalwart для тестов: хранит записи в $F/var/lib/stalwart/db.json
# и отказывает там же, где настоящие (проверено на Stalwart 1.4.0 и stalwart-cli 2.0.2).
import json, os, shutil, sys
F, a = os.environ["F"], sys.argv[1:]
DB = F + "/var/lib/stalwart/db.json"
def die(m): print("error: " + m); sys.exit(1)
if a[0].startswith("--config="):  # сервер: загрузка копии
    if a[1] != "--restore-backup" or os.listdir(F + "/var/lib/stalwart"): die("data directory is not empty")
    shutil.copy(F + a[2] + "/db.json", DB); sys.exit()
if a[0] == "--version": print("stalwart-cli 2.0.2"); sys.exit()
with open(os.environ["CALLS"], "a") as f: f.write("stalwart-cli %s\n" % " ".join(a))
if not os.path.exists(F + "/active.mail"): die("connection refused")
db = json.load(open(DB)) if os.path.exists(DB) else {"n": 0, "o": {}}
o = db["o"]
user, pw = os.environ["STALWART_USER"], os.environ["STALWART_PASSWORD"]
domain = lambda i: o["Domain"][i]["name"]
email = lambda r: r["name"] + "@" + domain(r["domainId"])
if os.path.exists(F + "/mail.mode"): good = open(F + "/mail.mode").read() == f"{user}:{pw}"
else: good = any(email(r) == user and r["credentials"]["0"]["secret"] == pw and r.get("roles", {}).get("@type") == "Admin" for r in o.get("Account", {}).values())
if not good: die("authentication failed (HTTP 401)")
KNOWN = "Domain Certificate SystemSettings NetworkListener Account AllowedIp Tracer DataRetention SpamSettings MtaInboundThrottle MtaRoute MtaOutboundStrategy MailingList DkimSignature Task QueuedMessage".split()
def save(): json.dump(db, open(DB, "w"), indent=1)
def view(k, i):
    r = dict(o[k][i], id=i)
    if k in ("Account", "MailingList"): r["emailAddress"] = email(r)
    if k == "Account": r.setdefault("usedDiskQuota", 27642)
    if k == "Domain":
        n = r["name"]; q = '"'
        r["dnsZoneFile"] = f"v1-ed25519-1._domainkey.{n}. IN TXT \"v=DKIM1; k=ed25519; h=sha256; p=ED{i}=\"\nv1-rsa-1._domainkey.{n}. IN TXT (\n    \"v=DKIM1; k=rsa; h=sha256; p=AAA\"\n    \"BBB{i}\"\n)\n{n}. IN TXT \"v=spf1 mx -all\"\n{n}. IN MX 10 x.\n"
    return r
def check():
    seen = set()
    for k in ("Account", "MailingList"):
        for r in o.get(k, {}).values():
            for e in [email(r)] + [email(x) for x in r.get("aliases", {}).values()]:
                if e in seen: die("create failed (primaryKeyViolation)")
                seen.add(e)
            for c in r.get("credentials", {}).values():
                if len(c["secret"]) < 8: die("Password is too weak")
    if len({r["name"] for r in o.get("Domain", {}).values()}) != len(o.get("Domain", {})): die("primaryKeyViolation")
def add(k, v):
    db["n"] += 1; i = f"i{db['n']}"; o.setdefault(k, {})[i] = v
    if k == "Domain":
        for x in ("a", "b"): o.setdefault("DkimSignature", {})[i + x] = {"domainId": i}
    return i
if a[0] == "query":
    if a[1] not in KNOWN: die("unknown object")
    want = a[a.index("--fields") + 1].split(",") if "--fields" in a else None
    for i in o.get(a[1], {}):
        r = view(a[1], i); print(json.dumps({k: v for k, v in r.items() if not want or k in want or k == "id"}, separators=(",", ":")))
elif a[0] == "get": print(json.dumps(view(a[1], a[2])))
elif a[0] == "create" and a[1] == "Task/StoreMaintenance":
    t = o["DataRetention"]["singleton"]["backupTarget"]
    if t["@type"] != "FileSystem" or os.environ.get("BACKUP_FAIL"):
        o.setdefault("Task", {})[f"t{len(o.get('Task', {}))}"] = {"@type": "StoreMaintenance", "status": {"@type": "Failed", "failureReason": "Backups are disabled"}}; save()
    else:
        d = F + t["path"] + "/backup-20261229T000000Z"; os.mkdir(d); shutil.copy(DB, d + "/db.json"); open(d + "/manifest.json", "w").write("{}")
    print("Created Task x")
elif a[0] == "delete":
    i = a[a.index("--ids") + 1]
    if a[1] == "Domain" and any(r.get("domainId") == i for k in ("Account", "MailingList", "DkimSignature") for r in o.get(k, {}).values()): die("Object is linked (objectIsLinked)")
    del o[a[1]][i]; save()
elif a[0] == "apply":
    refs = {}
    def deref(v):
        if isinstance(v, dict): return {k: deref(x) for k, x in v.items()}
        if isinstance(v, str) and v.startswith("#"): return refs[v[1:]]
        return v
    for line in open(a[a.index("--file") + 1], encoding="utf8"):
        if not line.strip(): continue
        p = json.loads(line); t, k, v = p["@type"], p["object"], p["value"]
        if k not in KNOWN: die(f"unknown object {k}")
        s = o.setdefault(k, {})
        if t == "update": s.setdefault(p.get("id", "singleton"), {}).update(deref(v))
        elif t == "create":
            for n, r in v.items(): refs[n] = add(k, deref(r))
        else:
            if t == "reconcile": s.clear()
            for n, r in v.items():
                r = deref(r); hit = next((i for i, x in s.items() if all(x.get(m) == r.get(m) for m in p["matchOn"])), None)
                if hit: s[hit].update(r)
                refs[n] = hit or add(k, r)
        check()
    save(); print("Done")
else: die("unknown command")
