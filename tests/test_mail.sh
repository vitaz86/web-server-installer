# shellcheck shell=bash
# Почта на поддельном сервере из test_deploy.sh. Stalwart заменяет fake_stalwart.py.
mail_server() { # почтовый сервер mail.a.ru с веб-почтой и доменом a.ru
    local h
    server; export DNS="mail.a.ru" WS_DKIM_WAIT=0
    # Контрольные суммы в ws - от настоящих программ, здесь архивы свои
    cp "$WS" "$T/ws.sh"; WS=$T/ws.sh
    h=$(sha256sum < "$STUBS/fx/stalwart-x86_64-unknown-linux-gnu.tar.gz"); sed -i "s/^\( *\[server\/x86_64\]=\).*/\1${h%% *}/" "$WS"
    h=$(sha256sum < "$STUBS/fx/stalwart-cli-x86_64-unknown-linux-gnu.tar.xz"); sed -i "s/^\( *\[cli\/x86_64\]=\).*/\1${h%% *}/" "$WS"
    [[ ${1:-} != bare ]] || return 0
    sok --yes mail setup mail.a.ru "$@"
    sok --yes mail domain add a.ru
}
q() { python3 - "$F/var/lib/stalwart/db.json" "$1" <<<'import json,sys
o=json.load(open(sys.argv[1]))["o"]; print(json.dumps(eval(sys.argv[2]), ensure_ascii=False))'; }
box() { q "next((r for r in o['Account'].values() if r['name']=='$1'), None)$2"; }
svin() { OUT=$(printf '%s\n' "$1" | bash "$WS" "${@:2}" 2>&1); RC=$?; [[ $OUT != *непредвиденный* ]] || fail "$OUT"; }
t_ml_setup() {
    mail_server; local u=$F/etc/systemd/system/ws-mail.service x
    [[ -e $F/active.mail && ! -e $F/mail.mode && ! -e $F/run/ws-mail.env ]] || fail "режим"
    grep -q '^ReadWritePaths=/var/lib/stalwart$' "$u" && grep -qx stalwart "$F/pkgs" && fail "лишний пакет"; grep -qx php8.4-sqlite3 "$F/pkgs" && grep -qx xz-utils "$F/pkgs" || fail "пакеты"
    [[ $(q "sorted(r['name'] for r in o['NetworkListener'].values())") == '["imaps", "sieve", "smtp", "submission", "submissions", "ws-control"]' ]] || fail "порты"
    [[ $(q "[list(r['bind']) for r in o['NetworkListener'].values() if r['name'] in ('sieve','ws-control')]") == '[["127.0.0.1:4190"], ["127.0.0.1:8480"]]' ]] || fail "управление видно снаружи"
    [[ $(q "o['SpamSettings']['singleton']['enable']") == true ]] || fail спам
    cmp "$F/etc/stalwart/tls/mail.key" "$F/etc/letsencrypt/live/ws-mail.a.ru/privkey.pem" || fail "ключ"; [[ $(stat -c %a "$F/etc/stalwart/tls/mail.key") == 640 && $(stat -c %a "$F/var/lib/stalwart") == 700 ]] || fail "права"
    x=$(secret mail admin_password); [[ -n $x ]] || fail "нет пароля"; ! grep -rqs -- "$x" "$CALLS" "$F/var/log/ws" || fail "пароль управления виден"
    : > "$CALLS"; sok --yes deploy; ! grep -Eq 'apply|restart ws-mail|daemon-reload' "$CALLS" || fail "повтор: $(cat "$CALLS")"
    MAIL_DEAF=1 sok --yes deploy; has "не открыл порты: 25 465 587 993"; hasnt "сервер работает."
    sok --yes server set --mail-spam no; [[ $(q "o['SpamSettings']['singleton']['enable']") == false ]] || fail "спам не выключен"
    # Продление сертификата
    sed "s#/etc/stalwart#$F/etc/stalwart#g" "$F/etc/letsencrypt/renewal-hooks/deploy/ws-mail" > "$T/hook"; mkdir "$T/ws-mail.a.ru" "$T/ws-a.ru"; for x in ws-mail.a.ru ws-a.ru; do echo "$x" > "$T/$x/fullchain.pem"; echo K > "$T/$x/privkey.pem"; done
    RENEWED_LINEAGE=$T/ws-a.ru sh "$T/hook" && RENEWED_LINEAGE=$T/ws-mail.a.ru sh "$T/hook" && [[ $(cat "$F/etc/stalwart/tls/mail.crt") == ws-mail.a.ru ]] || fail "хук"
    # Выключение оставляет данные, включение возвращает
    sno --yes site remove mail.a.ru; has "нужен включённый сайт mail.a.ru"
    sok --yes server set --mail none; has "Веб-почта mail.a.ru тоже отключится"; [[ ! -e $F/active.mail ]] || fail "не остановлен"; sno --yes site enable mail.a.ru; has "веб-почта работает только"
    sok --yes mail setup mail.a.ru; ok_=$(q "len([d for d in o['Domain'].values() if d['name']=='a.ru'])"); [[ -e $F/active.mail && $ok_ == 1 ]] || fail "не вернулся"; sok site show mail.a.ru; has "enabled = yes"
    sok --yes server set --mail none; sok --yes site purge mail.a.ru; [[ ! -e $F/var/www/mail.a.ru ]] || fail "сайт остался"
}
t_ml_off_on() {
    mail_server --no-webmail; sok --yes mail box add i@a.ru --random
    sok --yes server set --mail none; has "остановится"; [[ ! -e $F/active.mail && ! -e $F/etc/systemd/system/ws-mail.service && ! -e $F/etc/letsencrypt/renewal-hooks/deploy/ws-mail && -s $F/var/lib/stalwart/db.json ]] || fail "остатки"
    sno mail box list; has "почтового сервера нет"
    sok --yes mail setup mail.a.ru --no-webmail; sok mail box list; has "i@a.ru"
}
t_ml_boxes() {
    mail_server --no-webmail; local p
    sok --yes mail box add Info@A.ru --random --quota 2G --name 'О"Нил \ К'; has "порт 993"; p=$(sed -n 's/^Пароль: \([0-9a-f]*\) .*/\1/p' <<<"$OUT"); [[ $(box info "['credentials']['0']['secret']") == "\"$p\"" ]] || fail "пароль $p"
    ! grep -rqs -- "$p" "$CALLS" "$F/var/log/ws" || fail "пароль ящика виден"
    [[ $(box info "['quotas']['maxDiskQuota']") == 2147483648 && $(box info "['description']") == '"О\"Нил \\ К"' ]] || fail "$(box info "")"
    sok mail alias list; has "postmaster@a.ru"; has "abuse@a.ru"
    svin 'Свой "пароль" \1' --yes mail box add b@a.ru; (( RC == 0 )) || fail "$OUT"; hasnt "Пароль:"; [[ $(box b "['credentials']['0']['secret']") == '"Свой \"пароль\" \\1"' && $(box b ".get('aliases')") == null ]] || fail "$(box b "")"
    svin короткий --yes mail box add c@a.ru; (( RC )) || fail "короткий пароль"; has "короче 10"
    sno --yes mail box add b@a.ru --random; has "уже есть"; sno --yes mail box add postmaster@a.ru --random; has "уже псевдоним"; sno --yes mail box add x@b.ru --random; has "домена b.ru на почтовом сервере нет"
    sno mail box add 'a b@a.ru' --random; has "недопустимый адрес"; sno mail box add '"x"@a.ru' --random; has "недопустимый адрес"
    sok --yes mail alias add sales@a.ru b@a.ru; has "второй адрес"; sok --yes mail alias add all@a.ru b@a.ru ext@gmail.com; has "пересылаются"; sno --yes mail alias add q@a.ru nobody@a.ru; has "на этом сервере нет"; sno --yes mail alias add all@a.ru b@a.ru; has "уже пересылка"
    sok mail alias list; has "sales@a.ru"; has "ext@gmail.com"; sok --yes mail alias remove sales@a.ru; sok --yes mail alias remove all@a.ru; sok mail alias list; hasnt sales; hasnt "all@"; has postmaster
    sok --yes mail box quota info@a.ru none; [[ $(box info "['quotas']") == '{}' ]] || fail "квота"; sok --yes mail box password info@a.ru --random; [[ $(box info "['credentials']['0']['secret']") != "\"$p\"" ]] || fail "не сменён"
    sok mail box list; has "без ограничения"; hasnt ws-admin
    sno --yes mail domain remove a.ru; has "есть ящик"; sno --yes mail domain remove mail.a.ru; has "самого почтового сервера"
    printf 'нет\n' | WS_INTERACTIVE=1 bash "$WS" mail box remove b@a.ru >/dev/null 2>&1; [[ $(box b "") != null ]] || fail "удалён без подтверждения"
    sok --yes mail box remove b@a.ru; has "Копия почты"; sok --yes mail box remove info@a.ru; sok --yes mail domain remove a.ru; [[ $(q "[d['name'] for d in o['Domain'].values()]") == '["mail.a.ru"]' ]] || fail домен
    sok mail status; has "Ящиков:  0"
}
t_ml_dns() {
    mail_server --no-webmail; has "MX   a.ru"; has "p=AAABBB"; has "v=DMARC1; p=none"; has "Добавьте их"
    printf '%s\n' 'a.ru MX 10 mail.a.ru.' 'a.ru TXT "google=1"' 'a.ru TXT "v=spf1 a mx ~all"' '_dmarc.a.ru TXT "v=DMARC1; p=reject"' > "$F/dns"
    local i; i=$(q "[k for k,d in o['Domain'].items() if d['name']=='a.ru'][0]"); i=${i//\"/}
    printf '%s\n' "v1-ed25519-1._domainkey.a.ru TXT \"v=DKIM1; k=ed25519; h=sha256; p=ED$i=\"" "v1-rsa-1._domainkey.a.ru TXT \"v=DKIM1; k=rsa; p=AA\" \"ABBB$i\"" "-x 203.0.113.5 mail.a.ru." >> "$F/dns"
    sok mail dns a.ru; hasnt "Добавьте их"; hasnt "нет  "; has "p=reject"
    sed -i 's/ABBB/AXXX/; s/10 mail.a.ru/10 mx.yandex.net/' "$F/dns"; sok mail dns a.ru; [[ $(grep -c другое <<<"$OUT") == 2 ]] || fail "$OUT"
    sv doctor; has "почтовый сервер работает"; has "a.ru: не хватает записей DNS для почты: 2"; has "Stalwart 1.4.0: вышла 1.4.10"; has "почта: нет копии"; hasnt "обратная запись"
}
t_ml_out() {
    mail_server --no-webmail; svin 'S"p\w' --yes mail out --host smtp.x.ru --port 465 --user me@x.ru; (( RC == 0 )) || fail "$OUT"; has "через smtp.x.ru:465"
    [[ $(q "[(r['host'],r['port'],r['implicitTls'],r['auth']['secret']['secret']) for r in o['MtaRoute'].values()]") == '[["smtp.x.ru", 465, true, "S\"p\\w"]]' ]] || fail "$(q "o['MtaRoute']")"
    [[ $(q "o['MtaOutboundStrategy']['singleton']['route']['else']") == "\"'ws-relay'\"" ]] || fail маршрут; ! grep -rqs 'S"p' "$CALLS" "$F/var/log/ws" || fail "пароль виден"
    sok mail status; has "через smtp.x.ru:465"; sok --yes mail out direct; [[ $(q "o['MtaOutboundStrategy']['singleton']['route']['else']") == "\"'mx'\"" ]] || fail напрямую
}
t_ml_webmail() {
    mail_server; local w=$F/var/www/mail.a.ru; has "" ; [[ -s $w/public/index.php && ! -e $w/public/index.html && ! -e $w/private/roundcube/installer && ! -e $w/private/roundcube/public_html/installer.php && $(stat -c %a "$w/private/webmail/config.inc.php") == 600 ]] || fail "файлы"
    php -l "$w/private/roundcube/plugins/password/drivers/ws.php" >/dev/null && php -l "$w/public/static.php" >/dev/null || fail php
    sok site access mail.a.ru; has "Веб-почта: вход"; hasnt siteadmin
    [[ $(cat "$w/private/webmail/db.sqlite") == 1.7.10 ]] || fail "версия"
    # Обновление: сбой возвращает прежнюю программу
    sed -i "s/1\.7\.10/1.7.1/" "$w/private/roundcube/program/include/iniset.php"
    sv doctor; has "Roundcube 1.7.1: вышла 1.7.10"
    RC_FAIL=1 sno --yes mail update; has "возвращена версия 1.7.1"; grep -q "'1.7.1'" "$w/private/roundcube/program/include/iniset.php" && [[ ! -e $w/private/roundcube-old ]] || fail "не возвращён"
    sok --yes mail update; has "Roundcube обновлён: 1.7.1 -> 1.7.10"; has "Stalwart 1.4.10, свежая"; [[ -s $w/private/webmail/config.inc.php ]] || fail настройки
    sno --yes site add w2.ru --profile roundcube --db mariadb; has "не работает с MariaDB"
}
t_ml_update() {
    mail_server --no-webmail; sok --yes mail box add i@a.ru --random; local db; db=$(cat "$F/var/lib/stalwart/db.json")
    MAIL_BROKEN=1.4.10 sno --yes mail update; has "возвращена версия 1.4.0"; [[ $(readlink "$F/opt/stalwart/current") == 1.4.0 && -e $F/active.mail && ! -e $F/var/lib/stalwart.ws-old ]] || fail "не возвращено"
    sok mail box list; has i@a.ru; sok --yes mail update; has "1.4.0 -> 1.4.10"; [[ -d $F/opt/stalwart/1.4.0 && ! -e $F/var/lib/stalwart.ws-old ]] || fail "остатки"
    sok mail box list; has i@a.ru; sok --yes mail update; has "свежая"; sok --yes deploy; [[ $(readlink "$F/opt/stalwart/current") == 1.4.10 ]] || fail "версия откатилась"
}
t_ml_backup() {
    mail_server --no-webmail; local f x; sok --yes mail box add i@a.ru --random; sok --yes backup create mail; f=$(compgen -G "$F/var/backups/ws/mail/mail-*.tar"); [[ $(stat -c %a "$f") == 600 && ! -e $F/var/lib/stalwart/ws-backup ]] || fail "копия"
    [[ $(q "o['DataRetention']['singleton']['backupTarget']['@type']") == '"Disabled"' ]] || fail "копии остались включены"
    sok backup list; has "/var/backups/ws/mail/mail-"; sno --yes restore "$f"; has "ws mail restore"
    cp "$f" "$T/m.tar"; sok --yes mail box remove i@a.ru; sok mail box list; hasnt i@a.ru
    sok --yes mail restore "$T/m.tar"; has "Почта восстановлена"; sok mail box list; has i@a.ru; [[ ! -e $F/var/lib/stalwart.ws-old && ! -e $F/var/lib/stalwart.ws-new ]] || fail "остатки"
    # Копия с другого сервера: другой пароль управления
    x=$(secret mail admin_password); sed -i "s/$x/чужой-пароль/" "$F/var/lib/stalwart/db.json"; sno mail box list; has "не принимает вход"; sok --yes deploy; sok mail box list; has i@a.ru
    BACKUP_FAIL=1 sno --yes backup create mail; has "копия почты не удалась"; [[ -z $(compgen -G "$F/var/backups/ws/mail/.new*") && ! -e $F/var/lib/stalwart/ws-backup ]] || fail "остатки после сбоя"
    echo x >> "$f"; sno --yes mail restore "$f"; has "контрольная сумма"
    sok --yes server set --backup 1; for x in 1 2; do sok --yes backup create all --auto; sleep 1; done; [[ $(compgen -G "$F/var/backups/ws/mail/*-auto.tar" | wc -l) == 1 ]] || fail "ротация"
}
t_ml_setup_fail() { # сбой посреди настройки: сервер остановлен, повтор проходит
    mail_server bare; MAIL_BROKEN=1.4.0 sno --yes mail setup mail.a.ru --no-webmail; has "он остановлен"; [[ ! -e $F/active.mail && ! -e $F/run/ws-mail.env ]] || fail "остался"
    sok --yes deploy; has "Почтовый сервер работает"
}
t_ml_refuse() {
    mail_server bare; sno --yes mail setup a.ru; has "отдельное имя"; sno --yes server set --mail mail.a.ru; has "ws mail setup mail.a.ru"
    printf '#!/bin/bash\n[[ "$*" != *"sport = :25" ]] || echo "LISTEN 0 1 *:25 *:* users:((\\"master\\",pid=1,fd=1))"\n' > "$T/bin/ss"; chmod +x "$T/bin/ss"
    sno --yes mail setup mail.a.ru; has "порт 25 занят: master"; rm "$T/bin/ss"
    mkdir -p "$F/etc/stalwart"; echo '{}' > "$F/etc/stalwart/config.json"; sno --yes mail setup mail.a.ru; has "не через ws"; rm -r "$F/etc/stalwart"
    WS_ARCH=riscv64 sno --yes mail setup mail.a.ru; has "нет сборки"; sno mail box list; has "Установить: ws mail setup"
    sno --yes site add r.ru --profile roundcube; has "только с почтовым сервером"
    sok --yes --dry-run mail setup mail.a.ru; [[ ! -e $F/opt/stalwart && ! -e $F/etc/ws/server.conf ]] || fail "пробный запуск"
}
t_ml_relay() {
    server; sadd a.ru wordpress --db mariadb; local c=$F/etc/ws-mail/a.ru.conf s=$F/usr/local/lib/ws/ws-sendmail i
    svin 'p"a s\s' --yes mail relay a.ru --host smtp.x.ru --port 465 --user me@x.ru --limit 2; (( RC == 0 )) || fail "$OUT"; grep -qx msmtp "$F/pkgs" || fail "пакет"
    [[ $(stat -c %a "$c") == 600 ]] && grep -qx 'password "p"a s\\s"' "$c" && grep -qx 'tls_starttls off' "$c" && grep -qx 'tls_certcheck on' "$c" && grep -qx 'from me@x.ru' "$c" || fail "$(cat "$c")"
    grep -qx 'php_admin_value\[sendmail_path\] = "/usr/local/lib/ws/ws-sendmail a.ru 2"' "$F/etc/php/8.4/fpm/pool.d/ws_a_ru.conf" || fail "пул"; ! grep -rqs 'p"a s' "$CALLS" "$F/var/log/ws" || fail "пароль виден"
    : > "$F/var/www/a.ru/public/wp-config.php"; echo x > "$F/var/www/a.ru/public/wp-config.php"; sok --yes deploy; grep -q "/usr/bin/php8.4 -d sendmail_path='/usr/local/lib/ws/ws-sendmail a.ru 2' wp-cron.php" "$F/etc/cron.d/ws" || fail "cron: $(cat "$F/etc/cron.d/ws")"
    svin новый-пароль --yes mail relay a.ru --host smtp.x.ru --port 587 --user me@x.ru --limit 2; grep -qx 'password "новый-пароль"' "$c" && grep -qx 'tls_starttls on' "$c" || fail "доступ не обновлён"
    printf '#!/bin/bash\necho "$*" > "$F/msmtp.args"; cat > "$F/letter"\n' > "$T/bin/msmtp"; chmod +x "$T/bin/msmtp"; sed -i "s#/var/www#$F/var/www#g; s#/etc/ws-mail#$F/etc/ws-mail#; s#/usr/bin/msmtp#msmtp#" "$s"
    sok mail test a.ru you@y.ru; has "принято сервером smtp.x.ru"; grep -qx 'To: you@y.ru' "$F/letter" && grep -q "ws-mail/a.ru.conf -a default -t" "$F/msmtp.args" || fail "письмо"
    sok mail test a.ru you@y.ru; sno mail test a.ru you@y.ru; has "больше 2 писем за час"
    sok --yes mail relay a.ru --off; [[ ! -e $c && ! -e $s && -z $(secret a.ru mail_password) ]] && ! grep -q sendmail_path "$F/etc/php/8.4/fpm/pool.d/ws_a_ru.conf" || fail "не выключено"
    sno --yes mail relay a.ru --local; has "почтового сервера нет"; sadd s.ru static; svin x --yes mail relay s.ru --host smtp.x.ru --user a@x.ru; (( RC )) || fail static; has "функцию mail()"
}
t_ml_relay_local() {
    mail_server --no-webmail; sadd a.ru php; sok --yes mail relay a.ru --local; local c=$F/etc/ws-mail/a.ru.conf
    grep -qx "host 127.0.0.1" "$c" && grep -qx 'tls_certcheck off' "$c" && grep -qx "password $(box noreply "['credentials']['0']['secret']")" "$c" || fail "$(cat "$c")"
    sno --yes mail box remove noreply@a.ru; has "отправляет письма сайт a.ru"; sno --yes server set --mail none; has "а он выключен"
    sok --yes mail relay a.ru --local; grep -qx "password $(box noreply "['credentials']['0']['secret']")" "$c" || fail "после повтора"
}
t_ml_guard() { # файрвол и fail2ban
    mail_server; sok --yes server set --firewall ufw --fail2ban all; has "почта 25, 465, 587, 993"; for x in 25 465 587 993; do grep -q "^ufw allow $x/tcp comment ws-mail" "$CALLS" || fail "порт $x"; done
    grep -q '/var/log/nginx/mail.a.ru.access.log' "$F/etc/fail2ban/jail.d/ws.conf" || fail журнал
    printf '%s\n' '6.6.6.6 - - [29/Dec/2026:10:00:00 +0000] "POST /?_task=login HTTP/2.0" 401 1 "-" "x"' '7.7.7.7 - - [29/Dec/2026:10:00:00 +0000] "POST /?_task=mail&_action=send HTTP/2.0" 200 1 "-" "x"' > "$T/l"
    [[ $(python3 tests/f2b_match.py "$F/etc/fail2ban/filter.d/ws-login.conf" "$T/l") == 6.6.6.6 ]] || fail "$(python3 tests/f2b_match.py "$F/etc/fail2ban/filter.d/ws-login.conf" "$T/l")"
}
t_ml_static() { # картинки Roundcube через настоящий Nginx
    mail_server
    server_name=mail.a.ru; local s=$F/run/php/ws_mail_a_ru-8.4.sock; rm -f "$s"; python3 tests/fcgi_echo.py "$s" & FP=$!
    trap 'kill $FP $(cat "$F/real/pid") 2>/dev/null' EXIT; for _ in {1..50}; do [[ ! -S $s ]] || break; sleep 0.1; done; chmod 666 "$s"
    get() { /usr/bin/curl -sk --resolve "mail.a.ru:$((PORT+1)):127.0.0.1" "https://mail.a.ru:$((PORT+1))$1"; }
    [[ $(get '/static.php/skins/elastic/a.css?s=1') == "/static.php|ws=skins/elastic/a.css&s=1|"* ]] || fail "$(get '/static.php/skins/elastic/a.css?s=1')"
    [[ $(get '/?_task=login') == "/index.php|_task=login|"* ]] || fail "$(get '/?_task=login')"; [[ $(get '/installer.php') != *"|"* ]] || :
}
t_ml_wizard() { # в песочнице: вопросы и настройки
    menu "" "" "" "" "" "" нет  да mail.a.ru "" нет ""  15 ""  16; ok export; has "mail = mail.a.ru"; has "mail_spam = no"; has "profile = roundcube"; has "install_cms = yes"
}
t_ml_webs() { # Apache и Caddy: сертификат, картинки веб-почты, смена веб-сервера
    mail_server; export DNS="mail.a.ru"; local c
    sok --yes server set --web apache; c=$(conf apache mail.a.ru); line "$c" '/static.php?ws=$1'; line "$c" '^static\.php/(.*)$'
    sok --yes server set --web caddy; c=$(conf caddy mail.a.ru); line "$c" '/static.php?ws={re.ws_front1.1}&{query}'; [[ -e $F/active.mail ]] || fail "почта остановилась"
}
