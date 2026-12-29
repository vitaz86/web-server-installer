# Вместо Apache и Caddy: отдаёт только файлы проверки ws, остальное - 404.
import http.server, sys
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a): super().__init__(*a, directory=sys.argv[2])
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path.startswith("/.well-known/acme-challenge/"): super().do_GET()
        else: self.send_error(404)
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
