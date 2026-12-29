# shellcheck shell=bash
# Nginx.

nginx_version() { # -> NGINX_VER
    NGINX_VER=""
    if command -v nginx >/dev/null; then NGINX_VER=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9]*\.[0-9]*\.[0-9]*\).*|\1|p'); fi
    NGINX_VER=${NGINX_VER:-1.28.0}
}

nginx_listen() { # nginx_listen 80|443 [default_server] -> строки listen
    local tail="${2:+ $2}" h2="" v
    if [[ $1 == 443 ]]; then
        tail=" ssl$tail"
        v=${NGINX_VER%.*}
        # Отдельная директива http2 появилась в 1.25.1
        if ver_ge "$v" 1.26 || [[ $v == 1.25 && $NGINX_VER != 1.25.0 ]]; then h2="    http2 on;"; else tail+=" http2"; fi
    fi
    printf '    listen %s%s;\n' "$1" "$tail"
    if [[ -e $SYSROOT/proc/net/if_inet6 ]]; then printf '    listen [::]:%s%s;\n' "$1" "$tail"; fi
    [[ -z $h2 ]] || printf '%s\n' "$h2"
}

nginx_foreign_default() { # есть ли чужой default_server на порту $1
    local f
    for f in "$PREFIX"/etc/nginx/conf.d/*.conf "$PREFIX"/etc/nginx/sites-enabled/*; do
        [[ -f $f && ${f##*/} != ws-* ]] || continue
        if grep -Eqs "^[^#]*listen[^#;]*\\b$1\\b[^#;]*default_server" "$f"; then return 0; fi
    done
    return 1
}

nginx_common() {
    local d long=no
    put <<'CONF'
# Создано ws.
map $sent_http_content_type $ws_expires {
    default                    off;
    text/css                   30d;
    ~*^(text|application)/javascript 30d;
    ~*^(image|font)/           30d;
}
CONF
    if any_site profile node; then printf 'map $http_upgrade $ws_connection {\n    default upgrade;\n    ""      close;\n}\n'; fi
    for d in "${SITE_LIST[@]}"; do (( ${#d} <= 40 )) || long=yes; done
    if [[ $long == yes ]] && ! grep -Eqs '^[^#]*server_names_hash_bucket_size' "$PREFIX/etc/nginx/nginx.conf"; then
        echo 'server_names_hash_bucket_size 256;'
    fi
}

nginx_default() { # запрос к незнакомому домену не должен попадать на чей-то сайт
    printf '# Создано ws.\n'
    if ! nginx_foreign_default 80; then
        printf 'server {\n%s\n    server_name _;\n    server_tokens off;\n' "$(nginx_listen 80 default_server)"
        nginx_acme
        printf '    location / { return 404; }\n}\n'
    fi
    if any_site ssl yes && ! nginx_foreign_default 443; then
        printf 'server {\n%s\n    server_name _;\n    ssl_reject_handshake on;\n}\n' "$(nginx_listen 443 default_server)"
    fi
}

nginx_acme() {
    put <<CONF
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_ROOT;
        disable_symlinks off;
        auth_basic off;
        default_type text/plain;
        try_files \$uri =404;
    }
CONF
}

nginx_body() { # общая часть сайта
    local d=$1 p=${SITE[$1/profile]} v=${SITE[$1/php]}
    put <<CONF
    root /var/www/$d/public;
    index index.php index.html;
    # Ссылка на файл другого владельца не открывается: иначе сайт прочитал бы соседний
    disable_symlinks if_not_owner from=/var/www/$d/public;
    client_max_body_size 64m;
    server_tokens off;
    access_log /var/log/nginx/$d.access.log;
    error_log /var/log/nginx/$d.error.log;
    add_header X-Content-Type-Options nosniff always;
    expires \$ws_expires;
CONF
    if [[ ${SITE[$d/locked]} == yes ]]; then
        printf '    auth_basic "Site is being prepared";\n    auth_basic_user_file /etc/nginx/ws/%s.htpasswd;\n' "$d"
    fi
    printf '\n'
    nginx_acme
    put <<'CONF'
    location ~ /\.(?!well-known/) { deny all; }
    location ~* \.(sql|sql\.gz|sql\.zip|bak|old|orig|save|swp|log)$ { deny all; }

CONF
    "nginx_rules_${PROFILE[$p/rules]:-}"
    if [[ $v != none ]]; then
        put <<CONF

    location ~ \\.php\$ {
        expires off;
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:/run/php/${SITE[$d/user]}-$v.sock;
        fastcgi_read_timeout 120s;
    }
CONF
    fi
    printf '\n    include /etc/ws/custom/%s.nginx*.conf;\n' "$d"
}

nginx_site() {
    local d=$1 names=$1 n tls
    [[ ${SITE[$d/www]} == no ]] || names+=" www.$d"
    printf '# Создано ws. Свои дополнения: /etc/ws/custom/%s.nginx.conf\n' "$d"
    ssl_select "$d"
    tls="    ssl_certificate $CERT_CRT;
    ssl_certificate_key $CERT_KEY;
    ssl_protocols TLSv1.2 TLSv1.3;"
    case $CERT_KIND in
        none) printf 'server {\n%s\n    server_name %s;\n' "$(nginx_listen 80)" "$names"; nginx_body "$d" ;;
        self)
            # Настоящего сертификата ещё нет: сайт открывается и по HTTP, без перенаправления
            printf 'server {\n%s\n%s\n    server_name %s;\n%s\n' "$(nginx_listen 80)" "$(nginx_listen 443)" "$names" "$tls"
            nginx_body "$d" ;;
        le)
            printf 'server {\n%s\n    server_name %s;\n    server_tokens off;\n' "$(nginx_listen 80)" "$names"
            nginx_acme
            le_host "$d" '$host'; n=$REPLY
            printf '    location / { return 301 https://%s$request_uri; }\n}\n' "$n"
            printf 'server {\n%s\n    server_name %s;\n%s\n    ssl_session_cache shared:ws_ssl:10m;\n    ssl_session_timeout 1d;\n' \
                "$(nginx_listen 443)" "$names" "$tls"
            nginx_body "$d" ;;
    esac
    printf '}\n'
}

nginx_write() {
    local d text   # сначала присвоить: сбой внутри $(...) в аргументе остался бы незамеченным
    nginx_version
    web_drop_stock nginx-common /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
    text=$(nginx_common); gen_file /etc/nginx/conf.d/ws-00-common.conf 644 "$text"
    text=$(nginx_default); gen_file /etc/nginx/conf.d/ws-01-default.conf 644 "$text"
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        if [[ ${SITE[$d/locked]} == yes ]]; then
            [[ $DRY_RUN == yes ]] || web_htpasswd "$d"
            secret_load "$d"
            # nginx-common создаёт группу www-data; рабочий процесс читает файл через неё
            gen_file "/etc/nginx/ws/$d.htpasswd" 640 "ws:${SECRET[http_hash]:-}"
        fi
        text=$(nginx_site "$d"); gen_file "/etc/nginx/conf.d/ws-site-$d.conf" 644 "$text"
    done
}

nginx_prepare() {
    local out d
    web_auth_perms /etc/nginx/ws www-data
    out=$(nginx -t 2>&1) || { printf '%s\n' "$out" >&2; die "Nginx не принял настройки"; }
    for d in "${SITE_LIST[@]}"; do
        if grep -Fq "conflicting server name \"$d\"" <<<"$out"; then
            die "$d уже описан в другом конфиге Nginx (не через ws). Уберите его: grep -rn '$d' /etc/nginx"
        fi
    done
}
