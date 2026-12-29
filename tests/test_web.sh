# shellcheck shell=bash
# Apache, Caddy, MySQL, PostgreSQL. Сам PostgreSQL настоящий, Apache и Caddy заменены.
conf() { case $1 in apache) echo "$F/etc/apache2/sites-enabled/ws-site-$2.conf";; caddy) echo "$F/etc/caddy/ws/$2.caddy";; esac; }
urls() { python3 tests/check_conf.py "$1" "$(conf "$1" a.ru)" || fail "$1 $2: $(python3 tests/check_conf.py "$1" "$(conf "$1" a.ru)" </dev/null)"; }
line() { grep -Fq -- "$2" "$1" || fail "нет «$2» в:"$'\n'"$(cat "$1")"; }
deny_all_cms() {
    local w=$1 p; server; sok --yes server set --web "$w"; sadd a.ru static
    for p in joomla wordpress modx opencart drupal prestashop php static; do
        sok --yes site set a.ru --profile $p
        { printf '%s\n' '- /.env' '- /.git/config' '- /.htaccess' '- /a/dump.SQL' '- /x.phtml' '- /x.phar/a' '+ /.well-known/security.txt' '+ /' '+ /about/us' '+ /a.css'
          case $p in
            joomla) printf '%s\n' '- /images/x.php' '- /images/a/X.PHP' '- /images/x.php/y' '- /administrator/cache/x.php' '- /htaccess.txt' '+ /administrator/index.php' '+ /api/v1/a' '+ /images/a.png';;
            wordpress) printf '%s\n' '- /wp-content/uploads/2026/x.php' '+ /wp-content/plugins/a/x.php' '+ /wp-login.php';;
            modx) printf '%s\n' '- /core/config/config.inc.php' '- /core' '+ /corella' '- /assets/files/x.php' '+ /manager/index.php';;
            opencart) printf '%s\n' '- /system/config/x' '- /image/x.php' '- /a.twig' '- /a.txt' '+ /robots.txt' '- /b/robots.txt' '- /php.ini' '+ /admin/index.php';;
            drupal) printf '%s\n' '- /core/lib/x.php' '- /vendor/a.css' '- /sites/default/files/x.php' '- /sites/default/services.yml' '- /composer.json' '+ /core/install.php' '+ /update.php' '+ /core/a.css';;
            prestashop) printf '%s\n' '- /app/config/parameters.php' '- /img/x.php' '- /modules/a/vendor/x.php' '- /var/logs/x' '- /themes/a.tpl' '+ /modules/a/ajax.php' '+ /admin123abc/index.php' '+ /img/a.png';;
            static) printf '%s\n' '- /x.php' '- /x.php/a';;
          esac; } | urls "$w" "$p"
    done
}
t_w_apache_rules() { deny_all_cms apache; }
t_w_caddy_rules() { deny_all_cms caddy; }
t_w_apache() {
    server; DNS="a.ru www.a.ru" sok --yes server set --web apache; DNS="a.ru" sadd a.ru modx --db mariadb --ssl
    local c=$(conf apache a.ru); line "$c" 'SetHandler "proxy:unix:/run/php/ws_a_ru-8.4.sock|fcgi://localhost"'; line "$c" 'RewriteRule ^(.*)$ /index.php?q=$1 [B,QSA,L]'
    line "$c" 'https://a.ru%{REQUEST_URI} [R=301'; line "$c" "AuthUserFile /etc/apache2/ws/a.ru.htpasswd"; line "$c" "/etc/letsencrypt/live/ws-a.ru/fullchain.pem"
    [[ ! -e $F/etc/apache2/sites-enabled/000-default.conf && -e $F/etc/apache2/mods-enabled/proxy_fcgi.load && -e $F/etc/apache2/mods-enabled/ssl.load && -s $F/etc/ws/ssl/default.invalid.key ]] || fail "модули или страница"
    line "$F/etc/letsencrypt/renewal-hooks/deploy/ws-apache" "reload apache2"; ! grep -q ^Listen "$F/etc/apache2/conf-enabled/ws.conf" || fail "порт дважды"
    grep -n 'mask apache2\|install .*apache2' "$CALLS" | head -1 | grep -q 'systemctl mask' || fail "пакет запустился бы сам"
    local s; s=$(fsnap); : > "$CALLS"; sleep 1; DNS=a.ru sok --yes deploy; [[ $s == "$(fsnap)" ]] || fail "$(diff <(echo "$s") <(fsnap))"; ! grep -Eq 'systemctl (reload|restart|enable|disable|mask)|a2enmod' "$CALLS" || fail "$(cat "$CALLS")"
    mkdir -p "$F/etc/apache2/sites-enabled"; echo "ServerAlias x b.ru" > "$F/etc/apache2/sites-enabled/my.conf"; sno --yes site add b.ru --profile static; has "уже описан"
    : > "$F/etc/apache2/mods-enabled/php8.3.load"; sno --yes deploy; has "mod_php"
}
t_w_caddy() {
    server; sok --yes server set --web caddy; has "dl.cloudsmith.io"; DNS="a.ru www.a.ru" sadd a.ru opencart --db mariadb --ssl
    local c=$(conf caddy a.ru) p; line "$c" 'rewrite @ws_front1 /index.php?_route_={re.ws_front1.1}&{query}'; line "$c" 'redir https://{host}{uri} 301'; line "$c" "tls /etc/caddy/ws-certs/a.ru.crt"
    cmp "$F/etc/caddy/ws-certs/a.ru.key" "$F/etc/letsencrypt/live/ws-a.ru/privkey.pem" || fail "ключ"; [[ $(stat -c %a "$F/etc/caddy/ws-certs/a.ru.key") == 640 ]] || fail "права ключа"
    line "$F/etc/caddy/ws/a.ru.auth" 'ws $2a$14$'; [[ $(stat -c %a "$F/etc/caddy/ws/a.ru.auth") == 640 ]] || fail "права пароля"; line "$F/etc/caddy/Caddyfile" "admin unix//"
    for p in http_password db_password; do ! grep -rqs -- "$(secret a.ru $p)" "$CALLS" "$F/var/log/ws" || fail "$p виден"; done
    grep -qx ws_a_ru "$F/groups.caddy" && grep -qx www-data "$F/groups.caddy" || fail "группы"
    # Хук продления: выполняется как есть, с путями теста
    sed "s#/etc/caddy#$F/etc/caddy#" "$F/etc/letsencrypt/renewal-hooks/deploy/ws-caddy" > "$T/hook"; mkdir -p "$T/ws-a.ru" "$T/ws-z.ru"; echo NEW > "$T/ws-a.ru/fullchain.pem"; echo K > "$T/ws-a.ru/privkey.pem"
    RENEWED_LINEAGE=$T/ws-a.ru sh "$T/hook" && [[ $(cat "$F/etc/caddy/ws-certs/a.ru.crt") == NEW ]] || fail "хук"; RENEWED_LINEAGE=$T/ws-z.ru sh "$T/hook" || fail "чужой сертификат"
    DNS="a.ru www.a.ru" sok --yes deploy; local s; s=$(fsnap); : > "$CALLS"; sleep 1; DNS="a.ru www.a.ru" sok --yes deploy; [[ $s == "$(fsnap)" ]] || fail "$(diff <(echo "$s") <(fsnap))"
}
t_w_caddy_foreign() { server; mkdir -p "$F/etc/caddy"; echo "my.ru {}" > "$F/etc/caddy/Caddyfile"; sno --yes server set --web caddy; has "не через ws"; [[ $(cat "$F/etc/caddy/Caddyfile") == "my.ru {}" ]] || fail "затёрт"; }
t_w_switch() { # nginx -> apache -> caddy -> nginx, сертификат переживает смену
    server; DNS="a.ru www.a.ru" sadd a.ru joomla --ssl; cp "$F/etc/letsencrypt/live/ws-a.ru/privkey.pem" "$T/key"; : > "$CALLS"
    export DNS="a.ru www.a.ru"; sok --yes server set --web apache; has "Nginx остановлен"; [[ ! -e $F/active.nginx && -e $F/active.apache2 && ! -e $F/etc/nginx/conf.d/ws-site-a.ru.conf && ! -e $F/etc/nginx/ws/a.ru.htpasswd ]] || fail "остатки Nginx"
    [[ ! -e $F/etc/letsencrypt/renewal-hooks/deploy/ws-nginx ]] || fail "старый хук"
    BUSY=apache2 sok --yes server set --web caddy; [[ ! -e $F/active.apache2 && -e $F/active.caddy ]] || fail caddy; BUSY=caddy sok --yes server set --web nginx; https 401 a.ru;
    want 301 a.ru /; ! grep -q ^certbot.*certonly "$CALLS" || fail "сертификат запрошен заново"; cmp "$T/key" "$F/etc/letsencrypt/live/ws-a.ru/privkey.pem" || fail ключ; [[ ! -e $F/var/lib/ws/web-switch ]] || fail "осталась отметка"
}
t_w_switch_fails() { # новый не запустился или не принял настройки: прежний работает
    server; sadd a.ru static; WEB_BAD=1 sno --yes server set --web apache; has "не принял настройки"; want 200 a.ru /; ! grep -q 'disable --now nginx' "$CALLS" || fail "остановлен зря"
    WEB_FAIL=1 sno --yes deploy; has "Nginx снова запущен"; want 200 a.ru /; [[ -e $F/active.nginx && -e $F/etc/nginx/conf.d/ws-site-a.ru.conf && ! -e $F/active.apache2 ]] || fail "не вернулся"
    sok --yes server set --web nginx; want 200 a.ru /
    echo "server{}" > "$F/etc/nginx/conf.d/my.conf"; sno --yes server set --web caddy; has "сайты не из ws: /etc/nginx/conf.d/my.conf"
}
t_w_switch_killed() { # обрыв, когда работает уже новый сервер, а файлы вернулись к прежним
    server; sadd a.ru static; echo "nginx apache" > "$F/var/lib/ws/web-switch"; systemctl disable --now nginx; systemctl enable --now apache2
    BUSY=apache2 sok --yes deploy; [[ -e $F/active.nginx && ! -e $F/active.apache2 ]] || fail "службы"; want 200 a.ru /
}
t_w_symlink() { # ссылка на чужой файл не открывается
    server; sadd a.ru static; local p=$F/var/www/a.ru/public; echo own > "$p/own.txt"; ln -s own.txt "$p/good.txt"; ln -s /etc/hostname "$p/evil.txt"; ln -s /etc "$p/etc"
    want 200 a.ru /good.txt; [[ $(code a.ru /evil.txt) == 40[34] && $(code a.ru /etc/hostname) == 40[34] ]] || fail "чужой файл отдан: $(cat "$T/body")"
}
t_w_mysql() {
    server; sadd a.ru wordpress --db mysql; grep -q '^mysql ' "$CALLS" && ! grep -q '^mariadb' "$CALLS" || fail "не тот клиент"; grep -qx mysql-server "$F/pkgs" || fail пакет; [[ -e $F/active.mysql ]] || fail служба
    sno --yes site add b.ru --profile php --db mariadb; has "нельзя поставить вместе"
}
t_w_mysql_debian() { server debian 13 trixie; sno --yes site add a.ru --profile php --db mysql; has "в Debian нет такого пакета"; }
pg_start() {
    mkdir -p "$F/pg"; local b=/usr/lib/postgresql/16/bin; [[ -x $b/initdb ]] || fail "нужен PostgreSQL 16"
    "$b/initdb" -D "$F/pg/data" -U postgres -A scram-sha-256 --pwfile=<(echo root) --no-sync -E SQL_ASCII --locale=C >/dev/null || fail initdb
    printf 'local all postgres trust\nlocal all all scram-sha-256\n' > "$F/pg/data/pg_hba.conf"
    "$b/postgres" -D "$F/pg/data" -k "$F/pg" -c listen_addresses= -c fsync=off >"$F/pg/log" 2>&1 </dev/null &
    local i; for i in {1..80}; do /usr/bin/pg_isready -q -h "$F/pg" && return; sleep 0.2; done; fail "PostgreSQL: $(tail -5 "$F/pg/log")"
}
as() { PGPASSWORD=$(secret "$1" db_password) /usr/bin/psql -X -qAt -v ON_ERROR_STOP=1 -h "$F/pg" -U "$2" -d "$3" -c "$4" 2>&1; }
t_w_postgresql() { # настоящий PostgreSQL
    server; pg_start; sadd a.ru joomla --db postgresql --install-cms; has "установлен. Вход"; grep -q -- '--db-type=pgsql' "$F/cms.log" || fail "тип базы: $(cat "$F/cms.log")"; grep -qx php8.4-pgsql "$F/pkgs" || fail "нет php-pgsql"
    sadd b.ru php --db postgresql; local x
    x=$(as a.ru ws_a_ru ws_a_ru "CREATE TABLE t(x text); INSERT INTO t VALUES ('Ёж'); SELECT lower(x) FROM t;") && [[ $x == ёж ]] || fail "владелец: $x"
    ! x=$(as a.ru ws_a_ru ws_b_ru "SELECT 1") && [[ $x == *"permission denied"* ]] || fail "сайт видит чужую базу: $x"
    x=$(secret a.ru db_password); ! grep -rqs -- "$x" "$CALLS" "$F/var/log/ws" || fail "пароль виден"
    sok --yes deploy; [[ $x == "$(secret a.ru db_password)" ]] || fail "пароль сменился"; sok --yes db password a.ru; [[ $x != "$(secret a.ru db_password)" && $(as a.ru ws_a_ru ws_a_ru "SELECT x FROM t") == Ёж ]] || fail "новый пароль"
    sok --yes site reset a.ru; [[ $(as a.ru ws_a_ru ws_a_ru "SELECT count(*) FROM pg_tables WHERE schemaname='public'") == 0 ]] || fail "не очищена"; tar -xzOf "$F"/var/backups/ws/sites/a.ru-*-before.tar.gz db.sql | grep -q Ёж || fail "копия пуста"
    as a.ru ws_a_ru ws_a_ru "CREATE TABLE z(x int)"; sno --yes deploy; has "уже есть таблицы"
}
t_w_both_db() { server; pg_start; sadd a.ru modx --db mariadb; sadd b.ru php --db postgresql --db-name shop; ok_=$(secret b.ru db_name); [[ $ok_ == shop && -e $F/db/ws_a_ru ]] || fail "базы"; sno --yes site add c.ru --profile wordpress --db postgresql; has "не работает с PostgreSQL"; }
t_w_firewall() { # длинный список правил не должен обрывать проверку
    server; sadd a.ru static; ! grep -q 'ufw allow' "$CALLS" || fail "файрвол выключен, а правила добавлены"
    UFW=1 sok --yes deploy; grep -q 'ufw allow 80/tcp' "$CALLS" && grep -q 'ufw allow 443/tcp' "$CALLS" || fail "порты не открыты"
}
t_w_fw_enable() { # порт SSH открывается раньше, чем включается файрвол
    server; export SSH_PORT="2222 2200" SS_T='LISTEN 0 128 0.0.0.0:2022 0.0.0.0:* users:(("sshd",pid=1,fd=3))\nLISTEN 0 128 127.0.0.1:6010 0.0.0.0:* users:(("sshd",pid=2,fd=3))\nLISTEN 0 128 *:25 *:* users:(("master",pid=3,fd=3))\nLISTEN 0 128 [::1]:631 [::]:* users:(("cupsd",pid=4,fd=3))' SS_U='UNCONN 0 0 0.0.0.0:51820 0.0.0.0:*\nUNCONN 0 0 10.0.0.2%eth0:68 0.0.0.0:* users:(("systemd-network",pid=5,fd=3))'
    sok --yes --dry-run server set --firewall ufw; [[ ! -e $F/ufw.rules && ! -e $F/ufw.on ]] || fail "пробный запуск изменил файрвол"
    sok --yes server set --firewall ufw; has "SSH 2022, 2200, 2222, 80, 443"; has "закроются: 25/tcp (master), 51820/udp."; has "Файрвол включён"
    grep -qx ufw "$F/pkgs" || fail "пакет ufw"; [[ -e $F/ufw.on ]] || fail "не включён"
    local p on; on=$(grep -n 'ufw --force enable' "$CALLS" | cut -d: -f1)
    for p in 2222 2200 2022 80 443; do (( $(grep -n "ufw allow $p/tcp" "$CALLS" | head -1 | cut -d: -f1) < on )) || fail "порт $p открыт после включения"; done
    ! grep -q '6010\|631\|ufw allow 25' "$F/ufw.rules" || fail "лишний порт: $(cat "$F/ufw.rules")"
    # Повтор не открывает SSH заново: владелец мог ограничить его своим адресом
    : > "$CALLS"; sok --yes deploy; ! grep -q 'ufw allow 2\|ufw --force' "$CALLS" || fail "$(cat "$CALLS")"
    sok --yes server set --firewall none; has "останется включённым"; [[ -e $F/ufw.on ]] || fail "выключен без спроса"
}
t_w_fw_refuse() { # всё, что может закрыть доступ, оставляет файрвол выключенным
    server; export SSH_NONE=1; sok --yes server set --firewall ufw; has "порт SSH определить не удалось"; [[ ! -e $F/ufw.on ]] || fail "включён без порта SSH"
    SSH_CONNECTION="1.1.1.1 5 2.2.2.2 2345" UFW_LOSE=1 sok --yes deploy; has "не сохранилось"; [[ ! -e $F/ufw.on ]] || fail "включён без правила"
    unset SSH_NONE; echo "ufw deny from any to any port 22" > "$F/ufw.rules"; sok --yes deploy; has "запрещающие правила"; [[ ! -e $F/ufw.on ]] || fail "включён с запретом"
    rm "$F/ufw.rules"; UFW_FAIL=1 sok --yes deploy; has "ufw не включился"; has "Готово"
    sok --yes deploy; [[ -e $F/ufw.on ]] || fail "не включён"; rm "$F/ufw.on"; sv doctor; has "файрвол ufw выключен"
    sno --yes server set --firewall iptables; has "ufw или none"
}
t_w_fw_other() { server; echo netfilter-persistent > "$F/pkgs"; sno --yes server set --firewall ufw; has "другой файрвол: iptables"; ! grep -q 'apt-get.* install' "$CALLS" || fail "начал установку"; }
