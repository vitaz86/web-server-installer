# shellcheck shell=bash
profile opencart label="OpenCart 4" runtime=php php_min=8.1 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=opencart config=config.php installer=install admin=admin
profile opencart3 label="OpenCart 3" runtime=php php_min=7.4 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=opencart setup=opencart3 \
    config=config.php installer=install admin=admin note="на PHP 8.x старые модули и темы могут не работать"
profile ocstore label="ocStore 3" runtime=php php_min=7.4 php=8.3 db=mariadb,mysql cli=yes rules=opencart setup=ocstore \
    config=config.php installer=install admin=admin note="совместимость ocStore 3 с PHP 8.x не проверена"

web_rules opencart front='/|/index.php?_route_=' deny='^/system(/|$) ^/image/.*\.(php|phtml|phar)(/|$) \.(tpl|twig|ini|txt)$' allow='/robots\.txt'
nginx_rules_opencart() {
    put <<'CONF'
    location ^~ /system/ { deny all; }
    location ~* ^/image/.*\.(php|phtml|phar)$ { deny all; }
    location = /robots.txt { }
    location ~* \.(tpl|twig|ini|txt)$ { deny all; }
    location / { try_files $uri $uri/ @opencart; }
    location @opencart { rewrite ^/(.*)$ /index.php?_route_=$1 last; }
CONF
}

cms_files_opencart() {
    github_release opencart/opencart '4\.\d+\.\d+\.\d+' 'opencart-[\d.]+\.zip'
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" install/cli_install.php
    run_cmd "файлы настроек OpenCart" as_site mv "$PUB/config-dist.php" "$PUB/config.php"
    run_cmd "файлы настроек OpenCart" as_site mv "$PUB/admin/config-dist.php" "$PUB/admin/config.php"
    say "OpenCart $REL_VER"
}
cms_files_opencart3() {
    github_release opencart/opencart '3\.\d+\.\d+\.\d+' 'opencart-[\d.]+\.zip'
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" install/cli_install.php
    say "OpenCart $REL_VER"
}
cms_files_ocstore() {
    local ver
    run_cmd "список версий ocStore" curl -fsSL --retry 3 --proto '=https' -m 60 -o "$CMS_TMP/tags.json" "https://api.github.com/repos/ocStore/ocStore/tags?per_page=50"
    ver=$(grep -oE '"v3\.[0-9]+\.[0-9]+\.[0-9]+"' "$CMS_TMP/tags.json" | tr -d '"v' | sort -V | tail -1) || ver=""
    [[ -n $ver ]] || die "не нашёл версию ocStore 3"
    # Готовых архивов и контрольных сумм ocStore не публикует: берём исходники выпуска с GitHub
    fetch "https://github.com/ocStore/ocStore/archive/refs/tags/v$ver.zip" "$CMS_TMP/cms.zip"
    unpack "$CMS_TMP/cms.zip" install/cli_install.php
    say "ocStore $ver"
}
cms_setup_opencart3() {
    local f=$PUB/install/cli_install.php
    # Обработчик ошибок установщика написан для PHP 7: в PHP 8 он сам падает от любого предупреждения.
    # Каталог install после установки удаляется, правка в магазин не попадает.
    run_cmd "установщик для PHP 8" as_site sed -i -e 's/array \$errcontext)/array $errcontext = array())/' \
        -e 's/^error_reporting(E_ALL);/error_reporting(E_ALL \& ~E_DEPRECATED);/' "$f"
    : | as_site tee "$PUB/config.php" "$PUB/admin/config.php" >/dev/null
    cms_setup_opencart
}
cms_setup_ocstore() {
    cms_setup_opencart3
    # Курсы загружаются при каждом входе в админку с сайта Нацбанка Украины. Если он отвечает не курсами, админка падает
    sql <<<"UPDATE \`${SITE[$D/db_name]}\`.oc_setting SET value='0' WHERE \`key\`='config_currency_auto';"
    note "$D: автообновление курсов валют выключено, включается в настройках магазина"
}
cms_setup_opencart() {
    local n db=${SITE[$D/db_name]}
    local -a lang=(--language en-gb)
    [[ $P == opencart ]] || lang=()
    run_cmd "установка OpenCart" site_php_args "$PUB/install/cli_install.php" install --username @C_USER --email @C_EMAIL \
        --password @C_PASS --http_server "$SCHEME://$D/" "${lang[@]}" --db_driver mysqli --db_hostname localhost \
        --db_username "$U" --db_password @C_DBPASS --db_database "$db" --db_port 3306 --db_prefix oc_
    # Установщик OpenCart и при ошибке завершается без кода сбоя
    n=$(sql <<<"SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db' AND table_name='oc_user';")
    [[ $n == 1 ]] && grep -q "'HTTP_SERVER'" "$PUB/admin/config.php" || die "$D: OpenCart не установился, подробности: $LOG_DIR/deploy.log"
    xml_text "$C_TITLE"; sql_quote "$REPLY"   # OpenCart хранит тексты с экранированным HTML
    sql <<<"UPDATE \`$db\`.oc_setting SET value='1' WHERE \`key\`='config_seo_url'; UPDATE \`$db\`.oc_setting SET value=$REPLY WHERE \`key\`='config_name';"
    # Служебные файлы (журналы, сессии, загрузки) - за пределы сайта
    run_cmd "хранилище OpenCart" as_site mv "$PUB/system/storage" "$ROOT/private/storage"
    run_cmd "хранилище OpenCart" as_site sed -i "s|^define('DIR_STORAGE',.*|define('DIR_STORAGE', '$ROOT/private/storage/');|" "$PUB/config.php" "$PUB/admin/config.php"
    [[ $(grep -c "private/storage/" "$PUB/config.php") == 1 && $(grep -c "private/storage/" "$PUB/admin/config.php") == 1 ]] || die "$D: не удалось перенести хранилище OpenCart"
}
cms_https_opencart() { run_cmd "https в OpenCart" as_site sed -i "/'HTTPS\\{0,1\\}_/s|http://$D/|https://$D/|" "$PUB/config.php" "$PUB/admin/config.php"; }
cms_moved_opencart() {
    local x f st
    if [[ $1 != "$2" ]]; then
        for x in "//www.$1/" "//$1/"; do replace_text "$x" "//$2/" "$PUB/config.php" "$PUB/admin/config.php"; done
        note "$2: если в магазине несколько витрин, проверьте их адреса в настройках"
    fi
    # Хранилище могло лежать вне перенесённого каталога
    st=$(sed -n "s/^define('DIR_STORAGE', *'\([^']*\)').*/\1/p" "$PUB/config.php" | tail -1)
    [[ $FILL == dir && $st == /* && $st != "$ROOT"/* ]] || return 0
    [[ $st =~ ^(/[A-Za-z0-9._-]+){2,}/?$ && $st != *..* && -d $st ]] || { warn "$2: не нашёл хранилище OpenCart $st"; return 0; }
    run_cmd "хранилище OpenCart" as_site mkdir -p "$ROOT/private/storage"
    run_cmd "хранилище OpenCart" fill_copy "$st" "$ROOT/private/storage"
    replace_text "'$st'" "'$ROOT/private/storage/'" "$PUB/config.php" "$PUB/admin/config.php"
}
