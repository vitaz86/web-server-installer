# shellcheck shell=bash
# Архив с drupal.org уже содержит библиотеки, Composer для установки не нужен.
profile drupal label="Drupal 12" runtime=php php_min=8.5 php_tested=8.5 php=8.5 db=mariadb,mysql,postgresql cli=yes rules=drupal \
    config=sites/default/settings.php admin=user/login pg_min=18
profile drupal11 label="Drupal 11" runtime=php php_min=8.3 php_tested=8.5 php=8.4 db=mariadb,mysql,postgresql cli=yes rules=drupal \
    config=sites/default/settings.php admin=user/login pg_min=16

# PHP вне корня разрешён только в core/*.php, как в штатном .htaccess
web_rules drupal front='/update\.php/|/update.php /|/index.php' \
    deny='^/(core/[^/]+|modules|themes|profiles|recipes|sites|libraries)/.*\.php(/|$) ^/vendor(/|$) ^/autoload\.php \.(engine|inc|install|make|module|profile|po|sh|theme|twig|xtmpl|yml|yaml)$ /(composer\.(json|lock)|web\.config|package(-lock)?\.json|yarn\.lock)$'
nginx_rules_drupal() {
    put <<'CONF'
    location ^~ /vendor/ { deny all; }
    location ~* ^/(core/[^/]+|modules|themes|profiles|recipes|sites|libraries)/.*\.(php|phtml|phar)(/|$) { deny all; }
    location ~* \.(engine|inc|install|make|module|profile|po|sh|theme|twig|xtmpl|yml|yaml)$ { deny all; }
    location ~* /(composer\.(json|lock)|web\.config|package(-lock)?\.json|yarn\.lock)$ { deny all; }
    location = /autoload.php { deny all; }
    location ~ ^/update\.php/ { rewrite ^ /update.php last; }
    location / { try_files $uri /index.php?$args; }
CONF
}

cms_files_drupal() {
    local major=12 best
    [[ $P != drupal11 ]] || major=11
    run_cmd "список версий Drupal" curl -fsSL --retry 3 --proto '=https' -m 60 -o "$CMS_TMP/releases.xml" https://updates.drupal.org/release-history/drupal/current
    # shellcheck disable=SC2016
    best=$("php$V" -r '
        $best = null;
        preg_match_all("~<release>.*?</release>~s", file_get_contents($argv[1]), $all);
        foreach ($all[0] as $r) {
            if (!preg_match("~<version>($argv[2]\.\d+\.\d+)</version>~", $r, $v) || !strpos($r, "<status>published</status>")) continue;
            preg_match_all("~<file>.*?</file>~s", $r, $files);
            foreach ($files[0] as $f) {
                if (preg_match("~<url>([^<]+\.zip)</url>.*<md5>([0-9a-f]{32})</md5>~s", $f, $m) && (!$best || version_compare($v[1], $best[0], ">"))) $best = [$v[1], $m[1], $m[2]];
            }
        }
        echo implode(" ", $best ?? []), "\n";
    ' -- "$CMS_TMP/releases.xml" "$major") || best=""
    read -r REL_VER REL_URL REL_SHA <<<"$best"
    [[ ${REL_SHA:-} =~ ^[0-9a-f]{32}$ && $REL_URL == https://ftp.drupal.org/files/projects/* ]] || die "не нашёл выпуск Drupal $major"
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" core/includes/install.core.inc "$ROOT/private/drupal/app"
    if [[ -d $ROOT/private/drupal/app/vendor ]]; then
        # С версии 12 библиотеки лежат рядом с корнем сайта, а не в нём, и ищут его в соседнем каталоге web
        run_cmd "корень Drupal" as_site ln -sfn ../../../public "$ROOT/private/drupal/app/web"
        run_cmd "библиотеки Drupal" as_site sed -i "s|__DIR__ *\\. *'/\\.\\./vendor/|dirname(__DIR__) . '/private/drupal/app/vendor/|" "$PUB/autoload.php" "$PUB/autoload_runtime.php"
        grep -q "/private/drupal/app/vendor/" "$PUB/autoload.php" || die "$D: формат архива Drupal изменился, установка невозможна"
    fi
    say "Drupal $REL_VER"
}

cms_setup_drupal() {
    local dir=$PUB/sites/default host=${D//./\\.} drv=mysql port=3306
    if [[ ${SITE[$D/db]} == postgresql ]]; then drv=pgsql port=5432; fi
    # Настройки и закрытые файлы - за пределами сайта
    run_cmd "каталоги Drupal" as_site mkdir -p "$ROOT/private/drupal/config" "$ROOT/private/drupal/files" "$dir/files"
    run_cmd "файл настроек Drupal" as_site cp "$dir/default.settings.php" "$dir/settings.php"
    printf "\n// Добавлено ws\n\$settings['config_sync_directory'] = '%s';\n\$settings['file_private_path'] = '%s';\n\$settings['trusted_host_patterns'] = ['^(www\\\\.)?%s\$'];\n" \
        "$ROOT/private/drupal/config" "$ROOT/private/drupal/files" "$host" | as_site tee -a "$dir/settings.php" >/dev/null
    export C_LANG=${SITE[$D/cms_lang]} C_DRV=$drv C_PORT=$port C_DBNAME=${SITE[$D/db_name]} C_DBUSER=$U
    # Те же вызовы делает штатный core/scripts/drupal, но он умеет только SQLite
    # shellcheck disable=SC2016
    run_cmd "установка Drupal" site_php -r '
        $loader = require "autoload.php";
        require_once "core/includes/install.core.inc";
        $e = fn($n) => (string) getenv($n);
        $driver = "Drupal\\" . $e("C_DRV") . "\\Driver\\Database\\" . $e("C_DRV");
        install_drupal($loader, [
            "interactive" => false,
            "site_path" => "sites/default",
            "parameters" => ["profile" => "standard", "langcode" => $e("C_LANG")],
            "forms" => [
                "install_settings_form" => ["driver" => $driver, $driver => [
                    "database" => $e("C_DBNAME"), "username" => $e("C_DBUSER"), "password" => $e("C_DBPASS"),
                    "host" => "localhost", "port" => $e("C_PORT"), "prefix" => "",
                ]],
                "install_configure_form" => [
                    "site_name" => $e("C_TITLE"), "site_mail" => $e("C_EMAIL"),
                    "account" => ["name" => $e("C_USER"), "mail" => $e("C_EMAIL"), "pass" => ["pass1" => $e("C_PASS"), "pass2" => $e("C_PASS")]],
                    "enable_update_status_module" => true, "enable_update_status_emails" => null,
                ],
            ],
        ]);
        echo "installed\n";
    '
    unset C_LANG C_DRV C_PORT C_DBNAME C_DBUSER
}
cms_https_drupal() { :; }   # адреса Drupal берёт из запроса
cms_moved_drupal() { # разрешённые имена записаны как регулярное выражение
    [[ $1 != "$2" ]] || return 0
    replace_text "${1//./\\.}" "${2//./\\.}" "$PUB/sites/default/settings.php"
}
cms_modes_drupal() { # настройки защищены от записи: иначе Drupal предупреждает на странице состояния
    as_site chmod 440 "$PUB/sites/default/settings.php" && as_site chmod 550 "$PUB/sites/default"
}
