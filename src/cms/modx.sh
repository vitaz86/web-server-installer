# shellcheck shell=bash
profile modx label="MODX Revolution 3" runtime=php php_min=8.1 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=modx config=core/config/config.inc.php installer=setup admin=manager

web_rules modx front='/|/index.php?q=' deny='^/core(/|$) ^/assets/(images|uploads|files)/.*\.(php|phtml|phar)(/|$)'
nginx_rules_modx() {
    put <<'CONF'
    location ^~ /core/ { deny all; }
    location ~* ^/assets/(images|uploads|files)/.*\.(php|phtml|phar)$ { deny all; }
    location / { try_files $uri $uri/ @modx; }
    location @modx { rewrite ^/(.*)$ /index.php?q=$1 last; }
CONF
}

cms_files_modx() {
    local ver
    run_cmd "список версий MODX" curl -fsSL --retry 3 -m 60 -o "$CMS_TMP/tags.json" "https://api.github.com/repos/modxcms/revolution/tags?per_page=50"
    ver=$(grep -oE '"v3\.[0-9]+\.[0-9]+-pl"' "$CMS_TMP/tags.json" | tr -d '"v' | sort -V | tail -1) || ver=""
    [[ -n $ver ]] || die "не нашёл версию MODX 3"
    # MODX не публикует контрольные суммы: полагаемся на https и целостность архива
    fetch "https://modx.com/download/direct/modx-$ver.zip" "$CMS_TMP/cms.zip"
    unpack "$CMS_TMP/cms.zip" setup/index.php
    run_cmd "каталог кеша MODX" as_site mkdir -p "$PUB/core/cache"
    say "MODX $ver"
}
cms_setup_modx() {
    local xml=$CMS_TMP/config.xml k v
    : > "$xml"; chmod 600 "$xml"; run_cmd "доступ к настройкам MODX" chown "$U" "$xml"
    {
        printf '<modx>\n'
        while IFS='=' read -r k v; do xml_text "$v"; printf '<%s>%s</%s>\n' "$k" "$REPLY" "$k"; done <<CONF
database_type=mysql
database_server=localhost
database=${SITE[$D/db_name]}
database_user=$U
database_password=$C_DBPASS
database_connection_charset=utf8mb4
database_charset=utf8mb4
database_collation=utf8mb4_unicode_ci
table_prefix=modx_
https_port=443
http_host=$D
inplace=1
unpacked=0
language=${SITE[$D/cms_lang]}
cmsadmin=$C_USER
cmspassword=$C_PASS
cmsadminemail=$C_EMAIL
core_path=$PUB/core/
context_mgr_path=$PUB/manager/
context_mgr_url=/manager/
context_connectors_path=$PUB/connectors/
context_connectors_url=/connectors/
context_web_path=$PUB/
context_web_url=/
remove_setup_directory=1
CONF
        printf '</modx>\n'
    } > "$xml"
    # Лимит задан явно: при -1 (так в Debian для консоли) установщик MODX сам ставит себе 24 МБ
    run_cmd "установка MODX" site_php -d memory_limit=512M "$PUB/setup/index.php" --installmode=new --config="$xml"
    # Установщик MODX и при ошибке завершается без кода сбоя
    [[ $(sql <<<"SELECT COUNT(*) FROM \`${SITE[$D/db_name]}\`.modx_users;") == 1 ]] || die "$D: MODX не установился, подробности: $LOG_DIR/deploy.log"
    modx_setting friendly_urls 1
    modx_setting use_alias_path 1
    modx_setting site_name "$C_TITLE"
    [[ $SCHEME != https ]] || modx_setting server_protocol https
    modx_cache
}
# От имени сайта: подменённая ссылка не даст удалить чужое
modx_cache() { run_cmd "кеш MODX" as_site rm -rf "$PUB/core/cache"; run_cmd "кеш MODX" as_site mkdir "$PUB/core/cache"; }
cms_moved_modx() {
    if [[ $1 != "$2" ]]; then
        replace_text "'$1'" "'$2'" "$PUB/core/config/config.inc.php"
        replace_text "'www.$1'" "'$2'" "$PUB/core/config/config.inc.php"
        note "$2: проверьте в MODX настройки контекста (site_url, http_host), если они были заданы"
    fi
    modx_cache
}
modx_setting() {
    local v
    sql_quote "$2"; v=$REPLY
    sql <<<"UPDATE \`${SITE[$D/db_name]}\`.modx_system_settings SET value=$v WHERE \`key\`='$1';"
}
cms_https_modx() {
    modx_setting server_protocol https
    modx_cache
}
