# shellcheck shell=bash
# Сертификаты. Certbot только получает их, конфиги веб-сервера пишет ws.

SSL_CHANGED=no
SKIP_DNS=no

cert_valid() { openssl x509 -in "$1" -noout -checkend 0 >/dev/null 2>&1; }
cert_names() { openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | grep -o 'DNS:[^, ]*' | sed 's/^DNS://' | paste -sd' '; }

ssl_select() { # -> CERT_KIND=none|self|le, CERT_CRT, CERT_KEY, CERT_NAMES
    local d=$1 live=/etc/letsencrypt/live/ws-$1
    CERT_KIND=none CERT_CRT="" CERT_KEY="" CERT_NAMES=""
    [[ ${SITE[$d/ssl]} == yes ]] || return 0
    if [[ -f $PREFIX$live/fullchain.pem && -f $PREFIX$live/privkey.pem ]] && cert_valid "$PREFIX$live/fullchain.pem"; then
        CERT_KIND=le CERT_CRT=$live/fullchain.pem CERT_KEY=$live/privkey.pem
        CERT_NAMES=$(cert_names "$PREFIX$live/fullchain.pem") || CERT_NAMES=""
    else
        CERT_KIND=self CERT_CRT=/etc/ws/ssl/$d.crt CERT_KEY=/etc/ws/ssl/$d.key
    fi
}

ssl_self_signed() { # временный сертификат, пока нет настоящего
    local d=$1 dir=$ETC_DIR/ssl
    if [[ -f $dir/$d.crt && -f $dir/$d.key ]] && cert_valid "$dir/$d.crt"; then return 0; fi
    mkdir -p "$dir"; chmod 700 "$dir"
    run_cmd "временный сертификат $d" openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -days 3650 -subj "/CN=ws temporary" -addext "subjectAltName=DNS:$d,DNS:www.$d" -keyout "$dir/$d.key" -out "$dir/$d.crt"
    chmod 600 "$dir/$d.key"
}

dns_ips() { # dns_ips ИМЯ -> адреса A и AAAA, по одному в строке
    { dig +short +time=3 +tries=2 "$1" A | grep -E '^[0-9.]+$'
      dig +short +time=3 +tries=2 "$1" AAAA | grep -E '^[0-9a-fA-F:.]*:[0-9a-fA-F:.]*$'; } 2>/dev/null || true
}

ssl_name_ready() { # ведёт ли имя на этот сервер; иначе причина в REASON
    local n=$1 ip ips own file token got host rc=0
    REASON=""
    ips=$(dns_ips "$n")
    [[ -n $ips ]] || { REASON="нет записи A или AAAA (новая запись становится видна не сразу, иногда через несколько часов)"; return 1; }
    own=$(ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4}') || own=""
    file=$LIB_DIR/acme/.well-known/acme-challenge/ws-$(rand_hex 8) token=$(rand_hex 16)
    printf '%s\n' "$token" > "$file"; chmod 644 "$file"
    while read -r ip; do
        if grep -Fxq -- "$ip" <<<"$own"; then continue; fi
        # Адрес не свой: возможно, NAT или Cloudflare. Проверяем, дойдёт ли запрос до нас
        host=$ip; [[ $ip != *:* ]] || host="[$ip]"
        got=$(curl -s --noproxy '*' -m 8 --resolve "$n:80:$host" "http://$n/.well-known/acme-challenge/${file##*/}") || got=""
        if [[ $got != "$token" ]]; then REASON+="${REASON:+, }$ip ведёт не на этот сервер"; rc=1; fi
    done <<<"$ips"
    rm -f -- "$file"
    return "$rc"
}

ssl_issue() { # получить сертификат сайта, если нужен
    local d=$1 n log missing=no
    local -a want=("$d") args
    ssl_select "$d"
    [[ ${SITE[$d/www]} == no ]] || want+=("www.$d")
    for n in "${want[@]}"; do [[ $CERT_KIND == le && " $CERT_NAMES " == *" $n "* ]] || missing=yes; done
    [[ $missing == yes ]] || return 0

    head_ "SSL: $d"
    args=(certonly --webroot -w "$ACME_ROOT" --cert-name "ws-$d" --non-interactive --agree-tos
        --keep-until-expiring --renew-with-new-domains)
    if [[ ${SRV[email]} == none ]]; then args+=(--register-unsafely-without-email); else args+=(-m "${SRV[email]}" --no-eff-email); fi
    for n in "${want[@]}"; do
        if [[ $SKIP_DNS == no ]] && ! ssl_name_ready "$n"; then
            warn "$n: $REASON"
            if [[ $n == "$d" ]]; then
                warn "$d: сертификат не запрошен. Когда DNS будет готов: ws ssl issue $d"
                return 0
            fi
            continue
        fi
        args+=(-d "$n")
    done
    # Имя www без DNS не повод перевыпускать уже подходящий сертификат
    if [[ $CERT_KIND == le && " $CERT_NAMES " == *" $d "* && " ${args[*]} " != *" www.$d "* ]]; then return 0; fi

    log=$(mktemp)
    # Сначала пробный выпуск: ошибки не расходуют лимиты Let's Encrypt
    if ! ( umask 022; certbot "${args[@]}" --dry-run ) >"$log" 2>&1 </dev/null; then
        cat "$log" >> "$LOG_DIR/deploy.log"; tail -n 12 "$log" >&2; rm -f "$log"
        warn "$d: пробный выпуск не прошёл, сайт работает с временным сертификатом. Повторить: ws ssl issue $d"
        return 0
    fi
    if ( umask 022; certbot "${args[@]}" ) >"$log" 2>&1 </dev/null; then
        SSL_CHANGED=yes; say "Сертификат получен."
    else
        tail -n 12 "$log" >&2
        warn "$d: сертификат не получен. Повторить: ws ssl issue $d"
    fi
    cat "$log" >> "$LOG_DIR/deploy.log"; rm -f "$log"
}

ssl_deploy() {
    local d
    SSL_CHANGED=no
    any_site ssl yes || return 0
    svc_active certbot.timer || run_cmd "автопродление сертификатов" systemctl enable --now certbot.timer
    for d in "${SITE_LIST[@]}"; do
        if [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/ssl]} == yes ]]; then ssl_issue "$d"; fi
    done
}

ssl_status() {
    local d kind until served
    for d in "${SITE_LIST[@]}"; do
        ssl_select "$d"
        case $CERT_KIND in
            none) say "  $d: SSL выключен"; continue ;;
            self) kind="временный самоподписанный" ;;
            le) kind="Let's Encrypt ($CERT_NAMES)" ;;
        esac
        until=$(openssl x509 -in "$PREFIX$CERT_CRT" -noout -enddate 2>/dev/null | cut -d= -f2) || until="нет файла"
        say "  $d: $kind, до $until"
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        # Что сервер отдаёт на самом деле: после продления он мог не перечитать файл
        served=$(openssl s_client -connect 127.0.0.1:443 -servername "$d" </dev/null 2>/dev/null \
            | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2) || served=""
        [[ -n $served && $served == "$until" ]] || warn "$d: ${LABEL[${SRV[web]}]} отдаёт другой сертификат (${served:-не отвечает})"
    done
}
