# shellcheck shell=bash
# Node.js: сервер, служба и Nginx настоящие по поведению, вместо node - ответчик на Python.
app_port() { AP=$((10000 + (RANDOM + BASHPID) % 20000)); export WS_APP_WAIT=10; }
app_code() { # приложение: отвечает версией, адресом и заголовками
    cat > "$F/var/www/$1/public/server.js" <<'P'
import http.server, os, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        b = "|".join([sys.argv[1], s.path, s.headers.get("X-Forwarded-Proto", "-"), s.headers.get("X-Forwarded-For", "-"), s.headers.get("Authorization", "-"), s.headers.get("Upgrade", "-"), os.environ.get("DB_NAME", "-"), os.environ.get("MY", "-")]).encode()
        s.send_response(200); s.send_header("Content-Length", str(len(b))); s.end_headers(); s.wfile.write(b)
    def log_message(s, *a): pass
http.server.HTTPServer((os.environ["HOST"], int(os.environ["PORT"])), H).serve_forever()
P
}
body() { local c; c=$(code "$@"); cat "$T/body"; }
t_n_app() {
    server; app_port; sok --yes site add a.ru --profile node --db mariadb --port $AP; has "nodejs.org"; has "Node.js v24.24.0 установлен"; has "ws app install a.ru"
    [[ $(readlink "$F/opt/node/24") == v24.24.0 && $(stat -c %a "$F/opt/node") == 755 ]] || fail "установка"; want 502 a.ru /
    local u=$F/etc/systemd/system/ws-app-a_ru.service p; grep -q "PORT=$AP" "$u" && grep -q 'ProtectSystem=strict' "$u" && grep -q 'npm start --silent' "$u" || fail "$(cat "$u")"
    sno --yes app restart a.ru; has "нет файла package.json"
    app_code a.ru; echo '{}' > "$F/var/www/a.ru/public/package.json"; : > "$F/var/www/a.ru/public/package-lock.json"
    sok --yes app install a.ru; has "приложение работает"; grep -q 'npm ci --include=dev' "$F/npm.log" || fail "$(cat "$F/npm.log")"
    p=$(body a.ru "/x?y=1" -H 'X-Forwarded-For: 6.6.6.6' -H 'Upgrade: websocket'); [[ $p == "v24.24.0|/x?y=1|http|127.0.0.1|-|websocket|ws_a_ru|-" ]] || fail "$p"
    p=$(secret a.ru db_password); grep -q "^DATABASE_URL=mysql://ws_a_ru:$p@127.0.0.1:3306/ws_a_ru$" "$F/etc/ws/env/a.ru" || fail "env"; [[ $(stat -c %a "$F/etc/ws/env/a.ru") == 600 ]] || fail "права env"
    ! grep -rqs -- "$p" "$CALLS" "$u" "$F/var/log/ws" || fail "пароль виден"
    echo MY=5 > "$F/etc/ws/custom/a.ru.env" 2>/dev/null || { mkdir -p "$F/etc/ws/custom"; echo MY=5 > "$F/etc/ws/custom/a.ru.env"; }; sok app restart a.ru; [[ $(body a.ru /) == *"|5" ]] || fail "свои переменные"
    sok --yes site close a.ru; want 401 a.ru /; p=$(body a.ru / -u "ws:$(secret a.ru http_password)"); [[ $p == *"|127.0.0.1|-|"* ]] || fail "пароль входа передан приложению: $p"
    local s; s=$(fsnap); : > "$CALLS"; sleep 1; sok --yes deploy; [[ $s == "$(fsnap)" ]] || fail "$(diff <(echo "$s") <(fsnap))"; ! grep -q 'systemctl \(restart\|enable\|daemon\)' "$CALLS" || fail "$(cat "$CALLS")"
    sok --yes site remove a.ru; [[ ! -e $u && ! -e $F/web.ws-app-a_ru.service && -e $F/var/www/a.ru/public/server.js ]] || fail "служба осталась"
}
t_n_update() {
    server; app_port; sadd a.ru node --port $AP --start server.js; app_code a.ru; sok app restart a.ru; sok app update; has "свежая"
    NODE_NEW=.2 sok app update; has "v24.25.0 установлен"; [[ $(body a.ru /) == v24.25.0* && -d $F/opt/node/v24.24.0 ]] || fail "$(body a.ru /)"
}
t_n_rollback() { # сбой веб-сервера: новая служба убрана, прежняя работает
    server; app_port; sadd a.ru node --port $AP --start server.js; app_code a.ru; sok app restart a.ru; local u=$F/etc/systemd/system/ws-app-a_ru.service s; s=$(cat "$u")
    APP_FAIL=1 sok --yes site set a.ru --start npm:x; has "приложение не запустилось"; APP_FAIL=1 sok --yes deploy; sok --yes site set a.ru --start server.js; want 200 a.ru /
    PHP_FAIL=1 sno --yes site add b.ru --profile php; [[ $s == "$(cat "$u")" ]] || fail файл; want 200 a.ru /
    sok --yes site set a.ru --start npm:serve; grep -q 'npm run serve' "$u" || fail "команда"; sok --yes site set a.ru --profile static; [[ ! -e $u ]] || fail "служба статического сайта"; want 200 a.ru /
}
t_n_checks() {
    server; sno --yes site add a.ru --profile node --start '../x.js'; has "запуск (start)"; sno --yes site add a.ru --profile node --start 'a.js;id'; sno --yes site add a.ru --profile php --port 3001; has "не использует port"
    sno --yes site add a.ru --profile node --port 80; has "от 1024"; sadd a.ru node; sadd b.ru node; sok site show b.ru; has "port = 3002"; sno --yes site set b.ru --port 3001; has "одинаковый порт"
    BADSHA=1 sno --yes server set --node 24,26; [[ ! -e $F/opt/node/26 ]] || fail "чужая версия"; sok --yes server set --node 24; sno app logs c.ru; sadd c.ru static; sno app restart c.ru; has "не приложение"
}
