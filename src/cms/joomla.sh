# shellcheck shell=bash
profile joomla label="Joomla 6" runtime=php php_min=8.3 php_tested=8.5 php=8.4 db=mariadb,mysql,postgresql cli=yes rules=joomla config=configuration.php installer=installation admin=administrator
profile joomla5 label="Joomla 5" runtime=php php_min=8.1 php_tested=8.4 php=8.3 db=mariadb,mysql,postgresql cli=yes rules=joomla config=configuration.php installer=installation admin=administrator

web_rules joomla front='/api/|/api/index.php /|/index.php' \
    deny='^/(images|media|files|cache|tmp|logs|administrator/(cache|logs))/.*\.(php|phtml|phar)(/|$) ^/(configuration\.php-dist|htaccess\.txt|web\.config\.txt)$'
nginx_rules_joomla() {
    put <<'CONF'
    location ~* ^/(images|media|files|cache|tmp|logs|administrator/(cache|logs))/.*\.(php|phtml|phar)$ { deny all; }
    location ~* ^/(configuration\.php-dist|htaccess\.txt|web\.config\.txt)$ { deny all; }
    location / { try_files $uri $uri/ /index.php?$args; }
    location /api/ { try_files $uri $uri/ /api/index.php?$args; }
CONF
}

cms_files_joomla() {
    local major=6
    [[ $P != joomla5 ]] || major=5
    github_release joomla/joomla-cms "$major\\.\\d+\\.\\d+" 'Joomla_[\d.]+-Stable-Full_Package\.zip'
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" installation/joomla.php
    say "Joomla $REL_VER"
}
cms_setup_joomla() {
    local db_type=mysqli
    [[ ${SITE[$D/db]} != postgresql ]] || db_type=pgsql
    run_cmd "установка Joomla" site_php_args "$PUB/installation/joomla.php" install --no-interaction \
        --site-name=@C_TITLE --admin-user=@C_USER --admin-username=@C_USER --admin-email=@C_EMAIL --admin-password=@C_PASS \
        "--db-type=$db_type" --db-host=localhost "--db-user=$U" --db-pass=@C_DBPASS "--db-name=${SITE[$D/db_name]}"
    run_cmd "адреса страниц Joomla" site_php "$PUB/cli/joomla.php" config:set sef=true sef_rewrite=true
    [[ $SCHEME != https ]] || cms_https_joomla
}
cms_moved_joomla() {
    [[ $1 != "$2" ]] || return 0
    replace_text "//$1" "//$2" "$PUB/configuration.php"
    replace_text "//www.$1" "//$2" "$PUB/configuration.php"
}
cms_https_joomla() { run_cmd "https в Joomla" site_php "$PUB/cli/joomla.php" config:set force_ssl=2; }
cms_cron_joomla() { printf '%s %s/cli/joomla.php scheduler:run --all' "$1" "$2"; }
