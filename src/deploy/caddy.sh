# shellcheck shell=bash
# Caddy. Сертификаты получает Certbot, как и для других серверов: при смене сервера они остаются.
# Caddy работает от пользователя caddy, поэтому ключи для него копируются в /etc/caddy/ws-certs.

caddy_main() {
    # Управление по умолчанию открыто на localhost:2019 любому процессу, в том числе взломанному сайту
    put <<CONF
# Создано ws.
{
    auto_https off
    admin unix//var/lib/caddy/ws-admin.sock
    servers {
        protocols h1 h2
    }
}

http:// {
    handle /.well-known/acme-challenge/* {
        root * $ACME_ROOT
        file_server
    }
    handle {
        respond 404
    }
}

import ws/*.caddy
CONF
}

caddy_php() { # правила запуска PHP; порядок строк важен, поэтому они внутри route
    local d=$1 r=${PROFILE[${SITE[$1/profile]}/rules]} x n=0
    [[ ${SITE[$d/php]} != none ]] || return 0
    put <<'CONF'
            redir @ws_dir {path}/ 308
            rewrite @ws_index {path}index.php
CONF
    if declare -F "caddy_rules_$r" >/dev/null; then "caddy_rules_$r" route; fi
    for x in ${RULE[$r/front]:-}; do
        n=$((n + 1)); x=${x##*|}
        if [[ $x == *= ]]; then x+="{re.ws_front$n.1}&{query}"; else x="${x//\$1/"{re.ws_front$n.1}"}?{query}"; fi
        printf '            rewrite @ws_front%s %s\n' "$n" "$x"
    done
    put <<CONF
            reverse_proxy @ws_php unix//run/php/${SITE[$d/user]}-${SITE[$d/php]}.sock {
                transport fastcgi {
                    split .php
                    read_timeout 120s
                }
            }
CONF
}

caddy_matchers() {
    local d=$1 r=${PROFILE[${SITE[$1/profile]}/rules]} x n=0
    [[ ${SITE[$d/port]} != none ]] || put <<'CONF'
    @ws_static path *.css *.js *.mjs *.png *.jpg *.jpeg *.gif *.webp *.avif *.svg *.ico *.woff *.woff2 *.ttf *.otf
CONF
    put <<'CONF'
    @ws_dot {
        path_regexp `/\.`
        not path /.well-known/*
    }
CONF
    for x in $COMMON_DENY ${RULE[$r/deny]:-}; do
        n=$((n + 1))
        printf '    @ws_deny%s {\n        path_regexp `(?i)%s`\n' "$n" "$x"
        [[ -z ${RULE[$r/allow]:-} ]] || printf '        not path %s\n' "${RULE[$r/allow]//\\/}"
        printf '    }\n'
    done
    [[ ${SITE[$d/php]} != none ]] || return 0
    put <<'CONF'
    @ws_dir {
        file {path}/index.php
        not path */
    }
    @ws_index {
        path */
        file {path}index.php
    }
    @ws_php {
        path *.php
        file {path}
    }
CONF
    if declare -F "caddy_rules_$r" >/dev/null; then "caddy_rules_$r" match; fi
    n=0
    for x in ${RULE[$r/front]:-}; do
        n=$((n + 1))
        printf '    @ws_front%s {\n        path_regexp ws_front%s `^%s(.*)$`\n        not file {path} {path}/\n    }\n' "$n" "$n" "${x%|*}"
    done
}

caddy_site() {
    local d=$1 r=${PROFILE[${SITE[$1/profile]}/rules]} custom=$ETC_DIR/custom/$1.caddy.conf x n=0 http="http://$1" https="https://$1"
    if [[ ${SITE[$d/www]} == yes ]]; then http+=", http://www.$d"; https+=", https://www.$d"; fi
    ssl_select "$d"
    printf '# Создано ws. Свои дополнения: /etc/ws/custom/%s.caddy.conf (после правки: ws deploy)\n(ws-%s) {\n' "$d" "$d"
    put <<CONF
    root * /var/www/$d/public
    encode zstd gzip
    header {
        X-Content-Type-Options nosniff
        -Server
    }
CONF
    [[ ${SITE[$d/port]} != none ]] || printf '    header @ws_static ?Cache-Control max-age=2592000\n'
    put <<CONF
    request_body {
        max_size 64MB
    }
    log {
        output file /var/log/caddy/$d.access.log
    }
CONF
    caddy_matchers "$d"
    # Caddy не может прочитать /etc/ws, поэтому дополнения вставляются сюда
    [[ ! -f $custom ]] || cat -- "$custom"
    put <<CONF
    handle /.well-known/acme-challenge/* {
        root * $ACME_ROOT
        file_server
    }
    handle {
        route {
CONF
    [[ ${SITE[$d/locked]} == no ]] || printf '            import /etc/caddy/ws/%s.auth\n' "$d"
    printf '            respond @ws_dot 403\n'
    for x in $COMMON_DENY ${RULE[$r/deny]:-}; do n=$((n + 1)); printf '            respond @ws_deny%s 403\n' "$n"; done
    caddy_php "$d"
    if [[ ${SITE[$d/port]} == none ]]; then printf '            file_server\n'
    elif [[ ${SITE[$d/locked]} == no ]]; then printf '            reverse_proxy 127.0.0.1:%s\n' "${SITE[$d/port]}"
    else printf '            reverse_proxy 127.0.0.1:%s {\n                header_up -Authorization\n            }\n' "${SITE[$d/port]}"; fi
    printf '        }\n    }\n}\n\n%s {\n' "$http"
    if [[ $CERT_KIND == le ]]; then
        le_host "$d" '{host}'
        put <<CONF
    handle /.well-known/acme-challenge/* {
        root * $ACME_ROOT
        file_server
    }
    handle {
        redir https://$REPLY{uri} 301
    }
}
CONF
    else printf '    import ws-%s\n}\n' "$d"; fi
    [[ $CERT_KIND == none ]] || printf '\n%s {\n    tls /etc/caddy/ws-certs/%s.crt /etc/caddy/ws-certs/%s.key\n    import ws-%s\n}\n' "$https" "$d" "$d" "$d"
}

caddy_write() {
    local d text
    text=$(caddy_main)
    # Штатный Caddyfile из пакета заменяется без вопросов, чужой отклонил web_check
    if [[ -z ${GEN_OLD[/etc/caddy/Caddyfile]:-} ]] && stock_file caddy /etc/caddy/Caddyfile; then
        sum_of < "$PREFIX/etc/caddy/Caddyfile"; GEN_OLD[/etc/caddy/Caddyfile]=$REPLY
    fi
    gen_file /etc/caddy/Caddyfile 644 "$text"
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        if [[ ${SITE[$d/locked]} == yes ]]; then
            [[ $DRY_RUN == yes ]] || web_htpasswd "$d"
            secret_load "$d"
            gen_file "/etc/caddy/ws/$d.auth" 640 "basic_auth {"$'\n'"    ws ${SECRET[http_bcrypt]:-}"$'\n'"}"
        fi
        text=$(caddy_site "$d"); gen_file "/etc/caddy/ws/$d.caddy" 644 "$text"
    done
}

caddy_certs() { # копии сертификатов, доступные пользователю caddy
    local d f dir=$PREFIX/etc/caddy/ws-certs
    run_cmd "каталог сертификатов Caddy" install -d -m 750 -o root -g caddy "$dir"
    for f in "$dir"/*; do
        d=${f##*/}; d=${d%.*}
        [[ ! -f $f || ${SITE[$d/ssl]:-no} == yes ]] || rm -f -- "$f"
    done
    for d in "${SITE_LIST[@]}"; do
        ssl_select "$d"
        [[ $CERT_KIND != none && ${SITE[$d/enabled]} == yes ]] || continue
        cmp -s "$PREFIX$CERT_CRT" "$dir/$d.crt" && cmp -s "$PREFIX$CERT_KEY" "$dir/$d.key" && continue
        run_cmd "сертификат $d для Caddy" install -m 640 -o root -g caddy "$PREFIX$CERT_CRT" "$dir/$d.crt"
        run_cmd "ключ $d для Caddy" install -m 640 -o root -g caddy "$PREFIX$CERT_KEY" "$dir/$d.key"
    done
}

caddy_prepare() {
    local out
    caddy_certs
    web_auth_perms /etc/caddy/ws caddy
    # От имени caddy: проверка открывает журналы, созданные от root он потом не смог бы писать
    out=$(cd / && runuser -u caddy -- caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile 2>&1) \
        || { tail -n 15 <<<"$out" >&2; die "Caddy не принял настройки"; }
}
