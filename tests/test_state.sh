# shellcheck shell=bash
t_example_two_sites() { # пример из задания: Joomla и MODX без установки CMS
    add site1.ru joomla --db mariadb --ssl
    add site2.ru modx --db mariadb --ssl
    ok site list; has "site1.ru"; has "MODX"
    ok site show site1.ru; has "install_cms = no"; has "db_name = ws_site1_ru"; has "php = 8.4"
    ok server show; has "db = mariadb"; has "php = 8.4"
}
t_apply_idempotent() {
    printf '\xEF\xBB\xBF[server]\r\nweb = caddy\r\nphp = 8.4\r\n\r\n[site a.ru]\r\nprofile = drupal\r\ndb = postgresql\r\n' > "$T/c"
    ok --yes apply "$T/c"; ok server show; has "web = caddy"; has "php = 8.4,8.5"
    local s; s=$(snap)
    ok --yes apply "$T/c"; has "Изменений нет"
    [[ $s == "$(snap)" ]] || fail "повторный запуск что-то изменил"
}
t_export_roundtrip() {
    add a.ru joomla --db mariadb; add b.ru node --db postgresql; add c.ru static
    ws export; printf '%s\n' "$OUT" > "$T/e"
    ok --yes apply "$T/e"; has "Изменений нет"
    ok --root "$T/other" --yes apply "$T/e"
    [[ $(bash "$WS" --root "$T/other" export) == "$(cat "$T/e")" ]] || fail "перенос изменил настройки"
}
t_dry_run_writes_nothing() {
    ok --dry-run site add a.ru --profile joomla; has "ничего не записано"
    [[ -z $(find "$T/root" -type f) ]] || fail "созданы файлы"
}
t_needs_yes() { no site add a.ru --profile joomla; has "--yes"; [[ ! -e $T/root/etc ]] || fail "записано без согласия"; }
t_incompatible() {
    no --yes site add a.ru --profile wordpress --db postgresql; has "не работает с PostgreSQL"
    no --yes site add a.ru --profile drupal --php 8.4; has "требует PHP от 8.5"
    no --yes site add a.ru --profile static --php 8.4; has "не использует php"
    no --yes site add a.ru --profile joomla --install-cms; has "нужна база"
    no --yes site add a.ru --profile php --install-cms --db mysql; has "не поддерживается"
    no --yes site add a.ru --profile bitrix; has "неизвестный тип"
    no --yes server set --db mariadb,mysql; has "нельзя поставить вместе"
    [[ ! -e $T/root/etc ]] || fail "отказ оставил файлы"
}
t_engine_in_use() {
    add a.ru modx --db mariadb
    no --yes site add b.ru --profile modx --db mysql; has "нельзя поставить вместе"
    no --yes server set --db mysql; has "a.ru: сайт использует MariaDB"
    no --yes server set --php 8.5; has "сайт использует php 8.4"
    add c.ru joomla --db postgresql; ok server show; has "db = mariadb,postgresql"
}
t_eol_php() {
    no --yes site add a.ru --profile php --php 8.1; has "--allow-eol"
    ok --yes --allow-eol site add a.ru --profile php --php 8.1
    add b.ru joomla
    # Версия, устаревшая уже после выбора, не мешает другим изменениям
    add c.ru php --php 8.2
    WS_TODAY=2027-01-01 ok --yes site set b.ru --ssl; has "PHP 8.2 больше не получает"
    WS_TODAY=2027-01-01 no --yes --root "$T/new" site add z.ru --profile php --php 8.2
}
t_profile_change() {
    add a.ru joomla --db mariadb
    ok --yes site set a.ru --profile drupal; ok site show a.ru; has "php = 8.5"
    ok --yes site set a.ru --profile node; ok site show a.ru; has "php = none"; has "node = 24"
    no --yes site set a.ru --profile static; has "не работает с MariaDB"
    ok --yes site set a.ru --profile static --db none; ok site show a.ru; has "node = none"; has "db_name = none"
    ok --yes site set a.ru --profile modx; ok site show a.ru; has "php = 8.4"
}
t_names_unique() {
    add a-b.ru php --db mariadb; add a.b.ru php --db mariadb
    ok export
    [[ $(grep -c '^user = ' <<<"$OUT") == 2 && $(grep '^user = ' <<<"$OUT" | sort -u | wc -l) == 2 ]] || fail "$OUT"
    no --yes site set a.b.ru --db-name ws_a_b_ru; has "одна и та же база"
}
t_long_name() {
    add "$(printf 'x%.0s' {1..60}).example.com" php --db mysql
    ok export; local u; u=$(sed -n 's/^user = //p' <<<"$OUT"); (( ${#u} == 32 )) || fail "длина ${#u}: $u"
}
t_domains() {
    ok --yes site add https://Shop.Site1.ru/ --profile static; ok site show shop.site1.ru; has "www = no"
    ok --yes site add пример.рф --profile static; ok site list; has "xn--e1afmkfd.xn--p1ai"
    ok site show ПРИМЕР.рф
    local d pids=()
    for d in localhost a_b.ru -a.ru a..ru 1.2.3.4 www.a.ru 'a b.ru' '../x.ru' 'a.ru;id' 'при вет.рф' '$(id).ru' 'a[1].ru'; do
        ( no --yes site add "$d" --profile static ) & pids+=($!)
    done
    join "${pids[@]}"
}
t_config_errors() {
    local c m n=0 pids=()
    while IFS='|' read -r c m; do
        n=$((n + 1)); printf "$c" > "$T/c$n"
        ( no --yes apply "$T/c$n"; has "$m" ) & pids+=($!)
    done <<'X'
web = nginx|вне раздела
[server]\nfoo = 1|неизвестный параметр
[server]\nweb = nginx\nweb = caddy|повторяется
[site a.ru]\nprofile = php\n[site a.ru]\nphp = 8.4|раздел повторяется
[site a.ru]\nprofile =|пустое значение
[site a.ru]\nphp = 8.4|не указан тип
[server]\nweb = iis|неизвестный веб-сервер
[site a.ru]\nprofile = php\nssl = maybe|только yes или no
[site a.ru]\nprofile = php\nuser = root|недопустимое имя пользователя
[site a.ru]\nprofile = php\ndb = mariadb\ndb_name = a`id`|имя базы
[server]\nphp = 8.4;id|неизвестная версия PHP
[other]|неизвестный раздел
X
    join "${pids[@]}"
    [[ ! -e $T/root/etc ]] || fail "отказ оставил файлы"
}
t_state_not_executed() {
    add a.ru php
    printf 'email = $(touch %s/pwned)\n' "$T" >> "$T/root/etc/ws/server.conf"
    ws site list; [[ ! -e $T/pwned ]] || fail "содержимое выполнено"
}
t_remove_and_toggle() {
    add a.ru php --db mariadb; add b.ru static
    ok --yes site disable a.ru; ok site list; has "отключён"
    ok --yes site remove a.ru; ok site list; hasnt a.ru; has b.ru
    no site show a.ru
}
t_cli_errors() {
    no foo; no site foo; no site add; no site set x.ru --ssl; no --yes site add a.ru --profile; no --yes site add a.ru --bad
    no apply /nonexistent; no history extra; ws; (( RC == 1 )) || fail "без терминала нужна справка"; has "ws site add"
    ok --help; ok --version; ok profiles; has "Drupal 12: PHP от 8.5"
}
