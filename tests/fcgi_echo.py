# Вместо PHP-FPM: отвечает «файл|параметры|адрес», чтобы проверить правила Nginx.
import os, socket, struct, sys
path = sys.argv[1]
os.chdir(os.path.dirname(path))  # путь к сокету ограничен 108 байтами
s = socket.socket(socket.AF_UNIX); s.bind(os.path.basename(path)); s.listen(16)
def exact(c, n):
    b = b""
    while len(b) < n:
        x = c.recv(n - len(b))
        if not x: raise EOFError
        b += x
    return b
while True:
    c, _ = s.accept(); params = b""
    try:
        while True:
            _, t, rid, n, pad, _ = struct.unpack("!BBHHBB", exact(c, 8)); d = exact(c, n); exact(c, pad)
            if t == 4: params += d
            if t == 5 and n == 0: break
        p = {}; i = 0
        def ln():
            global i
            v = params[i]; i += 1
            if v > 127: v = struct.unpack("!I", params[i-1:i+3])[0] & 0x7fffffff; i += 3
            return v
        while i < len(params):
            a = ln(); b = ln(); p[params[i:i+a].decode()] = params[i+a:i+a+b].decode(); i += a + b
        body = "%s|%s|%s\n" % (p["SCRIPT_NAME"], p["QUERY_STRING"], p["REQUEST_URI"])
        out = ("Content-Type: text/html\r\n\r\n" + body).encode()
        c.sendall(struct.pack("!BBHHBB", 1, 6, rid, len(out), 0, 0) + out + struct.pack("!BBHHBB", 1, 3, rid, 8, 0, 0) + b"\0" * 8)
    except EOFError: pass
    c.close()
