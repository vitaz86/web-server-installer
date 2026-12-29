# shellcheck shell=bash
# Копии, восстановление, клонирование, перенос, удаление, диагностика.
BKD() { echo "$F/var/backups/ws/sites"; }
last() { local a=("$(BKD)/$1"-2*"${2:-}".tar.gz); LAST=${a[-1]}; [[ -f $LAST ]] || fail "нет копии $1"; }
rowset() { echo "$2" > "$F/row.$1"; }
row() { [[ $(cat "$F/row.$1") == "$2" ]] || fail "в базе $1: $(cat "$F/row.$1"), ожидалось $2"; }
no_junk() { local x; x=$(find "$F/var/backups/ws/sites" "$F/var/www" \( -name '.new.*' -o -name '.clone.*' -o -name '*.part' -o -name '.old-*' -o -name ws-restore \)); [[ -z $x ]] || fail "остатки: $x"; }
second() { stop_all; OLDF=$F; T=$T/2; mkdir -p "$T"; server "$@"; } # другой, чистый сервер

t_b_restore() {
    cms joomla; rowset ws_a_ru один; echo old > "$P/page.html"; sok --yes backup create a.ru; has "Перенесите её"; last a.ru
    [[ $(stat -c %a "$LAST") == 6?0 && $(stat -c %a "$(BKD)") == 700 && -s $LAST.sha256 ]] || fail "права копии"; no_junk
    sok backup list a.ru; has "${LAST##*/}"; sok backup check "${LAST##*/}"; has "таблиц: 70"; ! compgen -G "$F/db/*ws_check*" >/dev/null || fail "временная база осталась"
    ! grep -q DEFINER "$F/import" || fail "DEFINER"
    rowset ws_a_ru два; echo new > "$P/page.html"; echo x > "$P/extra"; sok --yes db password a.ru; local p; p=$(secret a.ru db_password)
    sno restore "$LAST"; has "терминала нет"; row ws_a_ru два
    sok --yes restore "$LAST"; row ws_a_ru один; [[ $(cat "$P/page.html") == old && ! -e $P/extra && $(stat -c %a "$P") == 750 ]] || fail "файлы"; no_junk
    grep -q "public \$password = '$p'" "$P/configuration.php" && grep -q "smtppass = 'other'" "$P/configuration.php" || fail "$(cat "$P/configuration.php")"
    last a.ru -before; tar -xzOf "$LAST" db.sql | grep -q 'row два' || fail "нет копии прежнего"; ! grep -rqs -- "$p" "$CALLS" "$F/var/log/ws" || fail "пароль виден"
    # Сбой загрузки базы возвращает всё как было
    rowset ws_a_ru три; echo three > "$P/page.html"; last a.ru; IMPORT_FAIL=1 sno --yes restore "$(ls "$(BKD)"/a.ru-*.tar.gz | grep -v before | head -1)"; has "возвращаю прежнее"; row ws_a_ru три; [[ $(cat "$P/page.html") == three && $(stat -c %a "$P") == 750 ]] || fail "не вернулось"; no_junk
}
t_b_clean_server() { # восстановление там, где ещё ничего нет, на MySQL вместо MariaDB
    cms wordpress; rowset ws_a_ru один; local p; p=$(secret a.ru db_password); sok --yes backup create all; last a.ru; cp "$LAST" "$LAST.sha256" "$T/"; local f=$T/${LAST##*/}
    second; sok --yes server set --db mysql; : > "$F/cms.log"; sok --yes restore "$f"; hasnt "будет установлен WordPress"; row ws_a_ru один; [[ $(secret a.ru db_password) == "$p" && $(secret a.ru cms_state) == "done" ]] && ! grep -Eq '"core","(download|install)"|config' "$F/cms.log" || fail "$(cat "$F/cms.log")"
    [[ -s $F/var/www/a.ru/public/wp-config.php ]] || fail файлы; ! grep -q 'M!999999' "$F/import" || fail sandbox; sok site show a.ru; has "db = mysql"; has "install_cms = yes"; grep -q wp-cron "$F/etc/cron.d/ws" || fail cron
    sok --yes restore "$f" --as b.ru; has "ws site open"; sok site show b.ru; has "locked = yes"; has "db_name = ws_b_ru"; grep -Fq '"search-replace","//a.ru","//b.ru"' "$F/cms.log" || fail "$(cat "$F/cms.log")"; grep -q "ws_b_ru" "$F/var/www/b.ru/public/wp-config.php" || fail "настройки"
}
clone() { # clone ПРОФИЛЬ ФАЙЛ_НАСТРОЕК
    cms "$1"; no_leaks; rowset ws_a_ru один; local s; s=$(cd "$F/var/www/a.ru" && find public private -type f -exec sha256sum {} + | sort)
    sok --yes site clone a.ru test.a.ru; has "закрыт паролем"; Q=$F/var/www/test.a.ru; row ws_test_a_ru один; want 401 test.a.ru /; no_junk
    [[ $s == "$(cd "$F/var/www/a.ru" && find public private -type f -exec sha256sum {} + | sort)" ]] || fail "источник изменён"
    C=$(cat "$Q/public/$2"); local x; for x in "$(secret a.ru db_password)" "ws_a_ru" "$F/var/www/a.ru/"; do [[ $C != *"$x"* ]] || fail "осталось $x: $C"; done
    [[ $C == *"'$(secret test.a.ru db_password)'"* && $C == *"'ws_test_a_ru'"* ]] || fail "нет нового доступа: $C"; php -l "$Q/public/$2" >/dev/null || fail "$C"
}
t_b_clone_joomla() { clone joomla configuration.php; ! grep -q test.a.ru "$F/etc/cron.d/ws" || fail "cron клона"; sok --yes site open test.a.ru; grep -q test.a.ru "$F/etc/cron.d/ws" || fail "cron после открытия"; }
t_b_clone_wordpress() { clone wordpress wp-config.php; log '"search-replace","\\/\\/a.ru","\\/\\/test.a.ru"'; }
t_b_clone_modx() { clone modx core/config/config.inc.php; [[ $C == *"dbname=ws_test_a_ru;"* && $C == *"http_host='test.a.ru'"* && $C == *"$Q/public/core/"* ]] || fail "$C"; }
t_b_clone_opencart() { clone opencart config.php; C+=$(cat "$Q/public/admin/config.php"); [[ $C != *"//a.ru/"* && $C == *"http://test.a.ru/admin/"* && $C == *"$Q/private/storage/"* && -d $Q/private/storage/logs ]] || fail "$C"; }
t_b_clone_drupal() { clone drupal sites/default/settings.php; [[ $C == *"?test\\.a\\.ru\$"* && $C == *"$Q/private/drupal/config"* && $C == *"'password' => 'other'"* ]] || fail "$C"; [[ $(stat -c %a "$Q/public/sites/default/settings.php") == 440 ]] || fail "права"; }
t_b_clone_prestashop() { clone prestashop app/config/parameters.php; grep -q "ps_shop_url SET domain='test.a.ru'" "$F/sql" || fail "$(cat "$F/sql")"; sok site access test.a.ru; has "/admin123qwe/"; }
t_b_clone_php() { # обычный сайт: доступ к базе находим по паролю
    server; sadd a.ru php --db mariadb; local p; p=$(secret a.ru db_password); mkdir "$F/var/www/a.ru/public/inc"; printf '<?php $c = ["ws_a_ru", "ws_a_ru", "%s", "my_ws_a_ru_x"];' "$p" > "$F/var/www/a.ru/public/inc/db.php"
    sok --yes site clone a.ru b.ru; hasnt "не нашёл"; [[ $(cat "$F/var/www/b.ru/public/inc/db.php") == "<?php \$c = [\"ws_b_ru\", \"ws_b_ru\", \"$(secret b.ru db_password)\", \"my_ws_a_ru_x\"];" ]] || fail "$(cat "$F/var/www/b.ru/public/inc/db.php")"
    rm "$F/var/www/a.ru/public/inc/db.php"; sok --yes site clone a.ru c.ru; has "может работать с базой a.ru"; sno --yes site clone a.ru b.ru; has "уже есть"
}
foreign_wp() { # чужой WordPress со своим конфигом Nginx
    O=$F/var/www/old; mkdir -p "$O/wp-content"; printf "<?php\ndefine('DB_NAME', 'oldwp');\ndefine('DB_USER', 'u');\ndefine(\"DB_PASSWORD\", \"p'\$x\");\ndefine('DB_HOST', '127.0.0.1');\ndefine('WPCACHEHOME', '$O/wp-content/');\n" > "$O/wp-config.php"; echo index > "$O/index.html"
    echo 33 > "$F/db/oldwp"; rowset oldwp чужой; : > "$F/active.mariadb"
    printf 'server { listen 80; server_name a.ru www.a.ru; root /var/www/old; }\n' > "$F/etc/nginx/sites-available/old"; ln -s "$F/etc/nginx/sites-available/old" "$F/etc/nginx/sites-enabled/old"
}
t_b_adopt() {
    server; foreign_wp; local s; s=$(find "$O" -type f -exec sha256sum {} +)
    sok --dry-run site adopt a.ru --profile wordpress --from "$O"; has "отключён прежний конфиг"; [[ ! -e $F/etc/ws ]] || fail "записано"
    IMPORT_FAIL=1 sno --yes site adopt a.ru --profile wordpress --from "$O"; [[ -L $F/etc/nginx/sites-enabled/old ]] || fail "прежний сайт отключён раньше времени"; rm "$F/failed"; sok site list; has "ws deploy"; sok --yes deploy --dry-run
    sno --yes deploy; has "уже описан"; sok --yes site purge a.ru; [[ -L $F/etc/nginx/sites-enabled/old ]] || fail "purge задел чужое"
    sok --yes site adopt a.ru --profile wordpress --from "$O"; [[ ! -e $F/etc/nginx/sites-enabled/old && -e $F/etc/nginx/sites-available/old ]] || fail "прежний конфиг"; want 200 a.ru /; row ws_a_ru чужой; row oldwp чужой
    [[ $s == "$(find "$O" -type f -exec sha256sum {} +)" ]] || fail "источник изменён"; local c; c=$(cat "$F/var/www/a.ru/public/wp-config.php")
    [[ $c == *"DB_NAME', 'ws_a_ru'"* && $c == *"\"DB_PASSWORD\", '$(secret a.ru db_password)'"* && $c == *"$F/var/www/a.ru/public/wp-content/"* && $c == *"DB_HOST', 'localhost'"* ]] || fail "$c"
}
t_b_adopt_refuse() {
    server; foreign_wp; sno --yes site adopt a.ru --profile joomla --from "$O"; has "нет настроек Joomla"; sno --yes site adopt a.ru --profile wordpress --from "$F/none"; has "--from"
    echo 'server { server_name b.ru; }' >> "$F/etc/nginx/sites-available/old"; sno --yes site adopt a.ru --profile wordpress --from "$O"; has "другие сайты"
    rm "$F/db/oldwp"; sno --yes site adopt a.ru --profile wordpress --from "$O"; has "не нашёл на сервере базу"; [[ ! -e $F/etc/ws/server.conf ]] || fail "записано"
}
t_b_purge() {
    server; DNS="a.ru www.a.ru" sadd a.ru php --db mariadb --ssl; sadd b.ru static; sno site purge a.ru; has "терминала нет"; sok --yes site purge a.ru; has "удалён. Копия"
    [[ ! -e $F/var/www/a.ru && ! -e $F/db/ws_a_ru && ! -e $F/db/u.ws_a_ru && ! -e $F/users/ws_a_ru && ! -e $F/etc/ws/secrets/a.ru && ! -e $F/etc/letsencrypt/live/ws-a.ru && ! -e $F/etc/ws/sites/a.ru.conf ]] || fail "остатки"
    want 404 a.ru /; want 200 b.ru /; last a.ru -before; sok --yes restore "$LAST"; [[ -d $F/var/www/a.ru/public && -e $F/db/ws_a_ru ]] || fail "не восстановлен"
}
t_b_nightly() {
    server; sadd a.ru static; sadd b.ru php --db mariadb; sno --yes server set --backup 0; sok --yes server set --backup 2; grep -q '^30 3 \* \* \* root /usr/local/sbin/ws --yes backup create all --auto' "$F/etc/cron.d/ws-backup" || fail cron
    sok --yes backup create a.ru; sleep 1; local i; for i in 1 2 3; do sok --yes backup create all --auto; sleep 1; done
    [[ $(ls "$(BKD)"/a.ru-*-auto.tar.gz | wc -l) == 2 && $(ls "$(BKD)"/a.ru-*.tar.gz | wc -l) == 3 && $(ls "$(BKD)"/*.sha256 | wc -l) == 5 ]] || fail "$(ls "$(BKD)")"
    DUMP_CUT=1 sno --yes backup create all --auto; has "копия базы неполная"; has "копии не созданы: b.ru"; no_junk; [[ $(ls "$(BKD)"/b.ru-*-auto.tar.gz | wc -l) == 2 ]] || fail "старые копии удалены"
    sok --yes server set --backup none; [[ ! -e $F/etc/cron.d/ws-backup ]] || fail "cron остался"
}
t_b_hostile() { # копия с подменёнными каталогом и паролем, испорченная копия
    server; sadd a.ru php --db mariadb; sok --yes backup create a.ru; last a.ru; local d=$T/x; mkdir -p "$d" "$T/victim"; chmod 755 "$T/victim"; tar -xzf "$LAST" -C "$d"
    rm -r "$d/public"; ln -s "$T/victim" "$d/public"; tar -czf "$T/l.tar.gz" -C "$d" site.conf info secrets db.sql public private; sno --yes restore "$T/l.tar.gz"; [[ $(stat -c %a "$T/victim") == 755 && -d $F/var/www/a.ru/public && ! -L $F/var/www/a.ru/public ]] || fail "ссылка сработала"; no_junk
    rm "$d/public"; mkdir "$d/public"; echo ok > "$d/public/i"; printf "db_password = x'; DROP\ncms_state = none\nhttp_password = q\n" > "$d/secrets"; tar -czf "$T/s.tar.gz" -C "$d" site.conf info secrets db.sql public private; sok --yes restore "$T/s.tar.gz"; ! grep -q "x';" "$F/sql" "$F/etc/ws/secrets/a.ru" || fail "пароль из копии"
    echo x >> "$LAST"; sno --yes restore "$LAST"; has "контрольная сумма"; sno --yes restore "$T/victim"; has "нет файла"; echo x > "$T/z.tar.gz"; sno --yes restore "$T/z.tar.gz"
}
t_b_postgresql() { # настоящий PostgreSQL: проверка, восстановление, клон
    server; pg_start; sadd a.ru php --db postgresql; as a.ru ws_a_ru ws_a_ru "CREATE TABLE t(x text); INSERT INTO t VALUES ('Ёж')" || fail создание; sok --yes backup create a.ru; last a.ru; sok backup check "$LAST"; has "таблиц: 1"
    [[ $(PGPASSWORD=root /usr/bin/psql -qAt -h "$F/pg" -U postgres -c "SELECT count(*) FROM pg_database WHERE datname LIKE 'ws_check%'") == 0 ]] || fail "временная база"
    as a.ru ws_a_ru ws_a_ru "DROP TABLE t; CREATE TABLE z(x int)"; sok --yes restore "$LAST"; [[ $(as a.ru ws_a_ru ws_a_ru "SELECT x FROM t") == Ёж ]] || fail "не восстановлена"; ! as a.ru ws_a_ru ws_a_ru "SELECT x FROM z" >/dev/null || fail "лишняя таблица"
    sok --yes site clone a.ru b.ru; [[ $(as b.ru ws_b_ru ws_b_ru "INSERT INTO t VALUES ('b'); SELECT count(*) FROM t") == 2 ]] || fail "клон"; ! as b.ru ws_b_ru ws_a_ru "SELECT 1" >/dev/null || fail "клон видит чужую базу"
    sok --yes site purge b.ru; ! as a.ru ws_a_ru ws_b_ru "SELECT 1" >/dev/null || fail "база осталась"
}
t_b_node() { server; app_port; sadd a.ru node --port $AP --start server.js; app_code a.ru; sok app restart a.ru; sok --yes backup create a.ru; last a.ru; echo bad > "$F/var/www/a.ru/public/server.js"; sok --yes restore "$LAST"; sleep 1; want 200 a.ru /; }
t_b_doctor() {
    server; export DNS=a.ru; sadd a.ru php --db mariadb; echo hi > "$F/var/www/a.ru/public/index.html"; sok --yes site open a.ru; sok --yes backup create a.ru; : > "$F/active.cron"
    sv doctor; has "Nginx работает"; has "a.ru: отвечает, код 200"; has "ночные копии сайтов выключены"; hasnt "нет ни одной копии"; hasnt непредвиденный; [[ $RC == 0 || $OUT == *PHP2Shell* ]] || fail "$OUT"
    rm "$F/active.php8.4-fpm"; echo '#' >> "$F/etc/nginx/conf.d/ws-site-a.ru.conf"; touch "$F/var/www/a.ru/public/w"; chmod 666 "$F/var/www/a.ru/public/w"; mkdir -p "$F/var/www/a.ru/public/files/php"; chmod 777 "$F/var/www/a.ru/public/files/php"; sno doctor; hasnt "files/php"; has "PHP 8.4 не работает"; has "изменены вручную"; has "доступны на запись всем"; has "исправить: ws site fix a.ru"
}
t_b_menu() { server; sadd a.ru static; OUT=$(printf '%s\n' 6 2 да 6 1 7 8 15 | WS_INTERACTIVE=1 bash "$WS" 2>&1); has "a.ru: готово"; has "Подходящих сайтов нет"; has "==> Сайты"; hasnt непредвиденный; last a.ru; }
