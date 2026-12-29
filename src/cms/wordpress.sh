# shellcheck shell=bash
profile wordpress label=WordPress runtime=php php_min=7.4 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=wordpress config=wp-config.php admin=wp-admin

web_rules wordpress front='/|/index.php' deny='^/wp-content/(uploads|upgrade)/.*\.(php|phtml|phar)(/|$)'
nginx_rules_wordpress() {
    put <<'CONF'
    location ~* ^/wp-content/(uploads|upgrade)/.*\.(php|phtml|phar)$ { deny all; }
    location / { try_files $uri $uri/ /index.php?$args; }
CONF
}

wp_cli() { # настройки с паролями читаются из файла, а не из параметров
    WP_CLI_CONFIG_PATH=$CMS_TMP/wp.yml WP_CLI_CACHE_DIR=$ROOT/tmp/wp-cli site_php "$LIB_DIR/wp-cli.phar" --path="$PUB" "$@"
}
wp_cli_get() {
    github_release wp-cli/wp-cli '\d+\.\d+\.\d+' 'wp-cli-[\d.]+\.phar'
    fetch "$REL_URL" "$CMS_TMP/wp-cli.phar" "$REL_SHA"
    install -m 644 "$CMS_TMP/wp-cli.phar" "$LIB_DIR/wp-cli.phar"
}
cms_files_wordpress() {
    local lang=en_US
    [[ ${SITE[$D/cms_lang]} != ru ]] || lang=ru_RU
    wp_cli_get
    : > "$CMS_TMP/wp.yml"; chmod 644 "$CMS_TMP/wp.yml"
    # WP-CLI сам сверяет контрольную сумму WordPress
    run_cmd "загрузка WordPress" wp_cli core download --locale="$lang"
}
cms_setup_wordpress() {
    chmod 600 "$CMS_TMP/wp.yml"; run_cmd "доступ к настройкам WP-CLI" chown "$U" "$CMS_TMP/wp.yml"
    # Пароли состоят только из шестнадцатеричных цифр, кавычки в YAML безопасны
    printf 'config create:\n  dbpass: "%s"\ncore install:\n  admin_password: "%s"\n' "$C_DBPASS" "$C_PASS" > "$CMS_TMP/wp.yml"
    run_cmd "настройки WordPress" wp_cli config create --dbname="${SITE[$D/db_name]}" --dbuser="$U" --dbhost=localhost \
        --dbcharset=utf8mb4 --skip-check
    run_cmd "установка WordPress" wp_cli core install --url="$SCHEME://$D" --title="$C_TITLE" \
        --admin_user="$C_USER" --admin_email="$C_EMAIL" --skip-email
    run_cmd "проверка WordPress" wp_cli core is-installed
    run_cmd "адреса страниц WordPress" wp_cli rewrite structure '/%postname%/'
    run_cmd "планировщик WordPress" wp_cli config set DISABLE_WP_CRON true --raw
}
wp_cli_begin() {
    CMS_TMP=$(mktemp -d); chmod 755 "$CMS_TMP"; : > "$CMS_TMP/wp.yml"; chmod 644 "$CMS_TMP/wp.yml"
    [[ -f $LIB_DIR/wp-cli.phar ]] || wp_cli_get
}
cms_moved_wordpress() { # cms_moved_wordpress СТАРЫЙ НОВЫЙ: адрес хранится и внутри сериализованных данных
    local x
    [[ $1 != "$2" || $FILL_OLD_ROOT != "$FILL_NEW_ROOT" ]] || return 0
    wp_cli_begin
    if [[ $FILL_OLD_ROOT != "$FILL_NEW_ROOT" ]]; then
        run_cmd "новые пути в WordPress" wp_cli search-replace "$FILL_OLD_ROOT/" "$FILL_NEW_ROOT/" --all-tables-with-prefix --skip-columns=guid --skip-plugins --skip-themes
    fi
    [[ $1 != "$2" ]] || { wp_cli_end; return 0; }
    for x in "//www.$1" "//$1"; do ! as_site grep -qF -- "$x" "$PUB/wp-config.php" || replace_text "$x" "//$2" "$PUB/wp-config.php"; done
    for x in '//' '\/\/'; do
        run_cmd "новый адрес в WordPress" wp_cli search-replace "${x}www.$1" "$x$2" --all-tables-with-prefix --skip-columns=guid --skip-plugins --skip-themes
        run_cmd "новый адрес в WordPress" wp_cli search-replace "$x$1" "$x$2" --all-tables-with-prefix --skip-columns=guid --skip-plugins --skip-themes
    done
    wp_cli_end
}
wp_cli_end() { rm -rf -- "${CMS_TMP:?}"; CMS_TMP=""; }
cms_https_wordpress() {
    wp_cli_begin
    run_cmd "https в WordPress" wp_cli search-replace "http://$D" "https://$D" --skip-columns=guid
    wp_cli_end
}
cms_cron_wordpress() { printf 'cd %s && %s wp-cron.php' "$2" "$1"; }
