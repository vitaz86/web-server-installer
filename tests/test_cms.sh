# shellcheck shell=bash
# Установка CMS на поддельном сервере из test_deploy.sh. Архивы - из make_fixtures.py.
cms() { server; sok --yes site add a.ru --profile "$1" --db mariadb --install-cms --cms-title "Кафе \"У О'Нила\" & <Ко>" --cms-user boss --cms-email b@a.ru "${@:2}"; P=$F/var/www/a.ru/public; has "установлен. Вход"; hasnt "ничего не"; }
log() { grep -Fq -- "$1" "$F/cms.log" || fail "нет «$1» в:"$'\n'"$(cat "$F/cms.log")"; }
no_leaks() { local p k; for k in cms_password db_password; do p=$(secret a.ru $k); [[ -n $p ]] || fail "нет $k"; ! grep -rqs -- "$p" "$CALLS" "$F/var/log/ws" || fail "$k виден в аргументах или журнале"; done; ! compgen -G "$F/../tmp*/wp.yml" >/dev/null; }
clean() { [[ $(ls -A "$F/var/www/a.ru/public") == index.html && ! -s $F/db/ws_a_ru && $(secret a.ru cms_state) == none ]] || fail "не очищено: $(ls -A "$F/var/www/a.ru/public") / $(cat "$F/db/ws_a_ru")"; }
t_c_joomla() {
    cms joomla; no_leaks; has "Joomla 6.10.0"
    log '--site-name=Кафе \"У О'"'"'Нила\" & <Ко>'; log '--admin-username=boss'; log 'config config:set sef=true sef_rewrite=true'
    [[ $(stat -c %a "$P") == 750 && $(stat -c %a "$P/configuration.php") == 640 && ! -e $P/installation ]] || fail "права"
    grep -qx '\*/5 \* \* \* \* ws_a_ru /usr/bin/php8.4 /var/www/a.ru/public/cli/joomla.php scheduler:run --all >/dev/null 2>&1' "$F/etc/cron.d/ws" || fail cron
    sok site access a.ru; has "/administrator/"; has "boss / $(secret a.ru cms_password)"; ok_open=$(code a.ru /administrator/); [[ $ok_open != 401 ]] || fail "закрыт паролем"
    : > "$F/cms.log"; sok --yes deploy; [[ ! -s $F/cms.log ]] || fail "установлен повторно"
    sno --yes site set a.ru --profile modx; has "другая CMS"
}
t_c_joomla5_https() {
    DNS="a.ru www.a.ru" cms joomla5 --ssl; has "Joomla 5.4.12"; has "https://a.ru/administrator/"; log 'config config:set force_ssl=2'
}
t_c_wordpress() {
    cms wordpress; no_leaks; log '"core","download","--locale=ru_RU"'; log '"--url=http://a.ru"'; log '"rewrite","structure","/%postname%/"'
    grep -q 'cd /var/www/a.ru/public && /usr/bin/php8.4 wp-cron.php' "$F/etc/cron.d/ws" || fail cron
    DNS="a.ru www.a.ru" sok --yes site set a.ru --ssl; has "переведён на https"; log '"search-replace","http://a.ru","https://a.ru"'
    : > "$F/cms.log"; sok --yes deploy; [[ ! -s $F/cms.log ]] || fail "повтор"
}
t_c_modx() {
    cms modx --cms-lang en; no_leaks; has "MODX 3.2.5-pl"; python3 -c 'import sys,xml.dom.minidom as x; x.parse(sys.argv[1])' "$F/modx.xml" || fail xml; grep -q '<language>en</language>' "$F/modx.xml" || fail lang
    grep -Fq "value='Кафе \"У О''Нила\" & <Ко>' WHERE \`key\`='site_name'" "$F/sql" || fail "название: $(grep site_name "$F/sql")"
    grep -q "value='1' WHERE \`key\`='friendly_urls'" "$F/sql" || fail url; [[ ! -e $P/setup && ! -e $P/core/cache/old && -d $P/core/cache ]] || fail файлы
    want 403 a.ru /core/config/config.inc.php; [[ ! -e $F/etc/cron.d/ws ]] || fail cron
}
t_c_opencart() {
    cms opencart; no_leaks; has "OpenCart 4.1.0.4"; [[ -d $F/var/www/a.ru/private/storage/logs && ! -e $P/system/storage && ! -e $P/install ]] || fail файлы
    grep -Fq "value='Кафе &quot;У О''Нила&quot; &amp; &lt;Ко&gt;' WHERE \`key\`='config_name'" "$F/sql" || fail "название: $(grep config_name "$F/sql")"
    grep -q "config_seo_url" "$F/sql" || fail seo
    DNS="a.ru www.a.ru" sok --yes site set a.ru --ssl
    [[ $(grep -ho "https://a.ru/[a-z/]*" "$P/config.php" "$P/admin/config.php" | paste -sd' ') == "https://a.ru/ https://a.ru/admin/ https://a.ru/" ]] || fail "$(cat "$P/admin/config.php")"
}
t_c_silent_failure() { # установщик упал, но вернул 0: очистить, затем повтор проходит
    server; local p
    for p in opencart modx; do
        FIX_FAIL=1 sno --yes site add a.ru --profile $p --db mariadb --install-cms; has "не установился"; has "возвращаю пустой каталог"; clean
        sok --yes deploy; has "установлен. Вход"; sok --yes site reset a.ru; clean; sok --yes site set a.ru --no-install-cms
        sok --yes site remove a.ru
    done
}
t_c_bad_checksum() { server; BADSHA=1 sno --yes site add a.ru --profile joomla --db mariadb --install-cms; has "контрольная сумма"; clean; [[ ! -e $F/cms.log ]] || fail "запущен"; }
t_c_not_empty() {
    server; sadd a.ru joomla --db mariadb; echo my > "$F/var/www/a.ru/public/my.php"
    sno --yes site set a.ru --install-cms; has "уже есть файлы"; [[ $(cat "$F/var/www/a.ru/public/my.php") == my ]] || fail "файл тронут"
    rm "$F/var/www/a.ru/public/my.php"; echo 5 > "$F/db/ws_a_ru"; sno --yes site set a.ru --install-cms; has "уже есть таблицы"
    [[ -s $F/db/ws_a_ru ]] || fail "чужие таблицы удалены"; sno --yes site reset a.ru; has "ставил не ws"
}
t_c_killed() { # kill -9 посреди установки: остаётся закрытым, reset возвращает к началу
    server; HANG=1 setsid bash "$WS" --yes site add a.ru --profile opencart --db mariadb --install-cms >/dev/null 2>&1 & local pid=$!
    local i; for i in {1..300}; do [[ ! -e $F/hang ]] || break; sleep 0.1; done; [[ -e $F/hang ]] || fail "не дошло до установки"
    kill -9 -- -$pid 2>/dev/null || pkill -9 -g $pid; sleep 0.3
    [[ $(stat -c %a "$F/var/www/a.ru/public") == 700 ]] || fail "установщик открыт"
    sno --yes deploy; has "ws site reset a.ru"; sok --yes site reset a.ru; clean; compgen -G "$F/var/backups/ws/sites/a.ru-*-before.tar.gz" >/dev/null || fail "нет копии"
    sok --yes deploy; has "установлен. Вход"
}
t_c_validation() {
    no --yes site add a.ru --profile joomla --db mariadb --install-cms --cms-user 'a b'; has "логин администратора"
    no --yes site add a.ru --profile joomla --db mariadb --install-cms --cms-email bad; has "e-mail"
    no --yes site add a.ru --profile joomla --db mariadb --install-cms --cms-lang de; has "ru или en"
    ok --yes site add a.ru --profile joomla --db mariadb --install-cms; ok site show a.ru; has "cms_user = siteadmin"; has "cms_email = admin@a.ru"; has "locked = no"
    menu 2 b.ru 1 "" да "Моё кафе" "" мусор me@b.ru "" "" нет "" 15; ok site show b.ru; has "cms_title = Моё кафе"; has "cms_email = me@b.ru"; has "install_cms = yes"
}
t_c_drupal() {
    cms drupal; [[ -s $F/var/www/a.ru/private/drupal/app/vendor/autoload.php && ! -e $P/vendor && ! -e $P/web ]] || fail "раскладка"; no_leaks; has "Drupal 12.0.1"; has "a.ru/user/login"; hasnt "user/login/"; log '"site_name":"Кафе \"У О'"'"'Нила\" & <Ко>"'; log '"langcode":"ru"'; log 'Drupal\\mysql\\Driver\\Database\\mysql'
    local s=$P/sites/default/settings.php; grep -Fq "['^(www\\.)?a\\.ru\$']" "$s" || fail "$(cat "$s")"; [[ $(stat -c %a "$s") == 440 && $(stat -c %a "$P/sites/default") == 550 && -d $F/var/www/a.ru/private/drupal/config ]] || fail "права"
    sok --yes site fix a.ru; [[ $(stat -c %a "$s") == 440 ]] || fail "права после fix"; chmod -R u+w "$P"; sok --yes site reset a.ru; clean; [[ ! -e $F/var/www/a.ru/private/drupal ]] || fail "остатки"
}
t_c_drupal11() { cms drupal11 --cms-lang en; has "Drupal 11.5.1"; log '"langcode":"en"'; }
t_c_prestashop() {
    cms prestashop; no_leaks; has "PrestaShop 9.2.2"; has "a.ru/admin123qwe/"; log '"--name=Кафе \"У О'"'"'Нила\" & Ко"'; log '"--country=ru"'; log '"--ssl=0"'; sok site access a.ru; has "b@a.ru / "; has "/admin123qwe/"
    [[ ! -e $F/var/www/a.ru/tmp/ws-outer && ! -e $P/install ]] || fail "остатки"; DNS="a.ru www.a.ru" sok --yes site set a.ru --ssl; has "переведён на https"; grep -q "SET value='1' WHERE name='PS_SSL_ENABLED'" "$F/sql" && [[ -z $(ls "$P/var/cache") ]] || fail "https"
}
t_c_opencart3() {
    local p; cms opencart3; no_leaks; has "OpenCart 3.0.5.1"; log "opencart3 "; DNS="a.ru www.a.ru" sok --yes site set a.ru --ssl
    [[ $(grep -c "'https://a.ru/" "$P/config.php") == 2 && $(grep -c "'https://a.ru/" "$P/admin/config.php") == 3 && -d $F/var/www/a.ru/private/storage/logs && ! -e $P/install ]] || fail "$(cat "$P/admin/config.php")"
}
t_c_one_fails() { # сбой одной CMS не мешает другой
    server; FIX_FAIL=1 sno --yes site add a.ru --profile joomla --db mariadb --install-cms; has "CMS не установлена: a.ru"; clean
    sadd b.ru static; [[ $(secret a.ru cms_state) == "done" ]] || fail "повтор"
}
t_c_ocstore() { cms ocstore; grep -q "SET value='0' WHERE \`key\`='config_currency_auto'" "$F/sql" || fail "курсы"; has "ocStore 3.0.4.1"; no_leaks; want 403 a.ru /system/x; }
