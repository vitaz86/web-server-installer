# shellcheck shell=bash
profile prestashop label="PrestaShop 9" runtime=php php_min=8.1 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=prestashop memory=512 \
    config=app/config/parameters.php installer=install admin=admin

# Панель управления после установки лежит в admin123случайныебуквы
web_rules prestashop front='/api/|/webservice/dispatcher.php?url= /(admin\d\d\d\w*|admin-api)/|/$1/index.php /|/index.php' \
    deny='^/(app|bin|cache|classes|config|controllers|docs|localization|mails|override|pdf|src|tests|tools|translations|var|vendor)/ ^/(upload|download|img)/.*\.(php|phtml|phar)(/|$) ^/modules/.*/vendor/.*\.php(/|$) \.(tpl|twig|yml|yaml|neon)$ /(composer\.(json|lock)|package(-lock)?\.json)$'
nginx_rules_prestashop() {
    local i j from path
    put <<'CONF'
    location ~* ^/(app|bin|cache|classes|config|controllers|docs|localization|mails|override|pdf|src|tests|tools|translations|var|vendor)/ { deny all; }
    location ~* ^/(upload|download|img)/.*\.(php|phtml|phar)(/|$) { deny all; }
    location ~* ^/modules/.*/vendor/.*\.php(/|$) { deny all; }
    location ~* \.(tpl|twig|yml|yaml|neon)$ { deny all; }
    location ~* /(composer\.(json|lock)|package(-lock)?\.json)$ { deny all; }

    # Адреса картинок и API, как в штатном .htaccess
    rewrite ^/api(?:/(.*))?$ /webservice/dispatcher.php?url=$1 last;
    rewrite ^/c/([\d]+)(|_thumb)(-[.*\w-]*)/.+(\.(?:jpe?g|webp|png|avif))$ /img/c/$1$2$3$4 last;
    rewrite ^/c/([a-zA-Z_-]+)(|_thumb)(-[\d]+)?/.+(\.(?:jpe?g|webp|png|avif))$ /img/c/$1$2$3$4 last;
CONF
    for (( i = 1; i <= 7; i++ )); do
        from="" path=""
        for (( j = 1; j <= i; j++ )); do from+='(\d)' path+="\$$j/"; done
        printf '    rewrite ^/%s(-[\\w-]*)?/.+(\\.(?:jpe?g|webp|png|avif))$ /img/p/%s%s$%s$%s last;\n' "$from" "$path" "${path//\//}" $((i + 1)) $((i + 2))
    done
    put <<'CONF'

    location ~ ^/(admin\d\d\d\w*|admin-api)/(?!.*\.php$) { try_files $uri /$1/index.php?$args; }
    location / { try_files $uri $uri/ /index.php?$args; }
CONF
}
caddy_rules_prestashop() { # caddy_rules_prestashop match|route
    local i j from path n=0
    local -a rules=('^/c/(\d+)(|_thumb)(-[.*\w-]*)/.+(\.(?:jpe?g|webp|png|avif))$|/img/c/1234' '^/c/([a-zA-Z_-]+)(|_thumb)(-\d+)?/.+(\.(?:jpe?g|webp|png|avif))$|/img/c/1234')
    for (( i = 1; i <= 7; i++ )); do
        from="" path=""
        for (( j = 1; j <= i; j++ )); do from+='(\d)' path+="$j/"; done
        rules+=("^/$from(-[\\w-]*)?/.+(\\.(?:jpe?g|webp|png|avif))\$|/img/p/$path${path//\//}$((i + 1))$((i + 2))")
    done
    for from in "${rules[@]}"; do
        n=$((n + 1)) path=${from##*|} from=${from%|*}
        if [[ $1 == match ]]; then printf '    @ws_img%s path_regexp ws_img%s `%s`\n' "$n" "$n" "$from"
        else
            # Цифры в пути - номера частей адреса
            for (( j = 9; j >= 1; j-- )); do path=${path//$j/<$j>}; done
            path=${path//</"{re.ws_img$n."}
            printf '            rewrite @ws_img%s %s\n' "$n" "${path//>/\}}"
        fi
    done
}

cms_files_prestashop() {
    local json
    run_cmd "список версий PrestaShop" curl -fsSL --retry 3 --proto '=https' -m 60 -o "$CMS_TMP/release.json" https://api.prestashop-project.org/prestashop/stable
    # shellcheck disable=SC2016
    json=$("php$V" -r '$r = json_decode(file_get_contents($argv[1]), true); echo ($r["version"] ?? ""), " ", ($r["zip_download_url"] ?? ""), " ", ($r["zip_md5"] ?? ""), " ", ($r["php_max_version"] ?? ""), "\n";' \
        -- "$CMS_TMP/release.json") || json=""
    local max
    read -r REL_VER REL_URL REL_SHA max <<<"$json"
    [[ ${REL_SHA:-} =~ ^[0-9a-f]{32}$ && $REL_VER == 9.* && $REL_URL == https://api.prestashop-project.org/* ]] || die "не нашёл выпуск PrestaShop 9"
    [[ -z $max ]] || ver_ge "$max" "$V" || die "PrestaShop $REL_VER работает с PHP до $max, у сайта $V"
    fetch "$REL_URL" "$CMS_TMP/outer.zip" "$REL_SHA"
    # Внутри архива лежит ещё один, с файлами магазина
    run_cmd "распаковка" as_site unzip -q "$CMS_TMP/outer.zip" -d "$ROOT/tmp/ws-outer"
    [[ -f $ROOT/tmp/ws-outer/prestashop.zip ]] || die "в архиве PrestaShop нет prestashop.zip: формат изменился"
    unpack "$ROOT/tmp/ws-outer/prestashop.zip" install/index_cli.php
    rm -rf -- "${ROOT:?}/tmp/ws-outer"
    say "PrestaShop $REL_VER"
}
cms_setup_prestashop() {
    local lang=${SITE[$D/cms_lang]} country=us ssl=0 tz x
    [[ $lang != ru ]] || country=ru
    [[ $SCHEME != https ]] || ssl=1
    tz=$(cat /etc/timezone 2>/dev/null) || tz=""
    [[ $tz =~ ^[A-Za-z_]+(/[A-Za-z_+-]+)*$ ]] || tz=UTC
    # Эти знаки PrestaShop в названии не принимает
    C_TITLE=${C_TITLE//[<>=\{\}|\`]/}
    run_cmd "установка PrestaShop (несколько минут)" site_php_args "$PUB/install/index_cli.php" "--domain=$D" --db_server=localhost \
        "--db_user=$U" --db_password=@C_DBPASS "--db_name=${SITE[$D/db_name]}" --db_create=0 --prefix=ps_ --name=@C_TITLE \
        --firstname=Shop --lastname=Admin --email=@C_EMAIL --password=@C_PASS "--language=$lang" "--country=$country" \
        "--timezone=$tz" "--ssl=$ssl" --rewrite=1 --fixtures=0
    x=""
    for x in "$PUB"/admin[0-9][0-9][0-9]*; do break; done
    [[ -d $x ]] || die "$D: PrestaShop не создал каталог панели управления"
    # Входят в PrestaShop по адресу почты
    secret_set "$D" cms_admin "${x##*/}" cms_user "$C_EMAIL"
    [[ $ssl == 0 ]] || cms_https_prestashop
}
ps_sql() { sql <<<"UPDATE \`${SITE[$D/db_name]}\`.ps_configuration SET value='$2' WHERE name='$1';"; }
ps_cache() { [[ ! -d $PUB/var/cache ]] || run_cmd "кеш PrestaShop" as_site find "$PUB/var/cache" -mindepth 1 -delete; }
cms_https_prestashop() { ps_sql PS_SSL_ENABLED 1; ps_sql PS_SSL_ENABLED_EVERYWHERE 1; ps_cache; }
cms_moved_prestashop() {
    local db=${SITE[$D/db_name]} p=${CONF_PREFIX:-ps_}
    if [[ $1 != "$2" && $p =~ ^[A-Za-z0-9_]+$ ]]; then
        sql <<<"UPDATE \`$db\`.${p}shop_url SET domain='$2', domain_ssl='$2' WHERE domain IN ('$1','www.$1') OR domain_ssl IN ('$1','www.$1');
UPDATE \`$db\`.${p}configuration SET value='$2' WHERE name IN ('PS_SHOP_DOMAIN','PS_SHOP_DOMAIN_SSL') AND value IN ('$1','www.$1');" || die "$2: не удалось сменить адрес магазина"
        [[ ! -f $PUB/.htaccess ]] || replace_text "$1" "$2" "$PUB/.htaccess"
    fi
    ps_cache
}
