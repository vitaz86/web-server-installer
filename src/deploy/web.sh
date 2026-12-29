# shellcheck shell=bash
# Общее для веб-серверов: выбор, смена одного на другой, проверка ответа.
#
# Каждый сервер описан функциями <имя>_write (создать конфиги) и <имя>_prepare
# (права, модули, проверка конфигов). Порты 80 и 443 одновременно занимает только один.

ACME_ROOT=/var/lib/ws/acme
WEB_FORCE=no      # перечитать настройки, даже если файлы не менялись
WEB_OLD=""        # сервер, который ws настраивал до этого
WEB_SWITCHED=""   # прежний сервер остановлен в этой транзакции: при откате запустить его снова
declare -A WEB_SVC=([nginx]=nginx [apache]=apache2 [caddy]=caddy)
declare -A WEB_DIR=([nginx]=/etc/nginx/ [apache]=/etc/apache2/ [caddy]=/etc/caddy/)
declare -A WEB_LOGS=([nginx]=/var/log/nginx [apache]=/var/log/apache2 [caddy]=/var/log/caddy)

web_user() { REPLY=www-data; [[ ${SRV[web]} != caddy ]] || REPLY=caddy; }

web_managed() { # какой сервер ws настраивал в прошлый раз -> REPLY
    local w
    REPLY=""
    [[ -f $LIB_DIR/manifest ]] || return 0
    for w in nginx apache caddy; do
        if grep -q " ${WEB_DIR[$w]}" "$LIB_DIR/manifest"; then REPLY=$w; return 0; fi
    done
}

stock_file() { # stock_file ПАКЕТ ПУТЬ: файл пакета, который никто не менял
    local md5 list
    [[ -f $PREFIX$2 ]] || return 1
    md5=$(md5sum < "$PREFIX$2"); md5=${md5%% *}
    # Не через конвейер: grep -q закрыл бы его раньше времени, и pipefail счёл бы это ошибкой
    list=$(dpkg-query -W -f '${Conffiles}\n' "$1" 2>/dev/null) || true
    [[ $list == *" $2 $md5"* ]]
}

web_drop_stock() { # web_drop_stock ПАКЕТ ФАЙЛ ССЫЛКА: штатная страница, если её не меняли
    [[ -L $PREFIX$3 ]] && stock_file "$1" "$2" || return 0
    GEN_CHANGED+=("$3")
    if [[ $DRY_RUN == yes ]]; then say "  - $3"; else txn_remove_link "$PREFIX$3"; fi
}

web_foreign() { # включённые сайты сервера $1, созданные не ws -> REPLY
    local f found=""
    case $1 in
        nginx) set -- "$PREFIX"/etc/nginx/conf.d/*.conf "$PREFIX"/etc/nginx/sites-enabled/* ;;
        apache) set -- "$PREFIX"/etc/apache2/sites-enabled/*.conf ;;
        caddy) set -- ;;   # Caddyfile целиком ведёт ws, чужой отклоняет web_check
    esac
    for f in "$@"; do
        [[ -f $f ]] || continue
        case ${f##*/} in ws-*|000-ws-*) continue ;; esac
        if [[ -L $f ]]; then
            if [[ ${f##*/} == default ]] && stock_file nginx-common /etc/nginx/sites-available/default; then continue; fi
            if [[ ${f##*/} == 000-default.conf ]] && stock_file apache2 /etc/apache2/sites-available/000-default.conf; then continue; fi
        fi
        found+="${found:+, }${f#"$PREFIX"}"
    done
    REPLY=$found
}

web_check() { # для deploy_check
    local new=${SRV[web]} old port x ours=" "
    web_managed; old=$REPLY
    web_interrupted
    for x in $new $old $REPLY; do [[ $x == none ]] || ours+="${WEB_SVC[$x]:-} "; done
    if [[ -n $old && $old != "$new" ]]; then
        web_foreign "$old"
        [[ -z $REPLY ]] || bad "${LABEL[$old]} обслуживает и сайты не из ws: $REPLY. Они остановились бы, поэтому менять веб-сервер не буду"
    fi
    [[ $new != none ]] || return 0
    for port in 80 443; do
        port_holder "$port"
        [[ -n $REPLY && $ours != *" $REPLY "* ]] || continue
        bad "порт $port занят: $REPLY. Остановите его или выберите другой сервер"
    done
    if [[ $new == apache ]] && compgen -G "$PREFIX/etc/apache2/mods-enabled/php*.load" >/dev/null; then
        bad "в Apache включён mod_php, он несовместим с PHP-FPM. Отключите: a2dismod php8.x mpm_prefork && a2enmod mpm_event"
    fi
    if [[ $new == caddy && $old != caddy && -f $PREFIX/etc/caddy/Caddyfile ]] && ! stock_file caddy /etc/caddy/Caddyfile; then
        bad "/etc/caddy/Caddyfile уже настроен не через ws, перезаписывать не буду"
    fi
}

web_notes() { # чего ждать от выбранного сервера
    local d n=0
    for d in "${SITE_LIST[@]}"; do [[ ${SITE[$d/php]} == none || ${SITE[$d/enabled]} == no ]] || n=$((n + 1)); done
    (( n > 1 )) || return 0
    case ${SRV[web]} in
        apache) note "Apache: взломанный сайт может через .htaccess добраться до соседних. Если сайты чужие друг другу, надёжнее Nginx" ;;
        caddy) note "Caddy: взломанный сайт может символьной ссылкой прочитать файлы соседних. Если сайты чужие друг другу, надёжнее Nginx" ;;
    esac
}

web_htpasswd() { # пароль входа на закрытый сайт; Caddy понимает только bcrypt
    local d=$1 pass hash
    secret_load "$d"
    if [[ -z ${SECRET[http_password]:-} || -z ${SECRET[http_hash]:-} ]]; then
        pass=$(rand_hex 8)
        hash=$(openssl passwd -apr1 -stdin <<<"$pass")
        secret_set "$d" http_password "$pass" http_hash "$hash" http_bcrypt ""
    fi
    if [[ ${SRV[web]} == caddy && -z ${SECRET[http_bcrypt]:-} ]]; then
        hash=$(caddy hash-password <<<"${SECRET[http_password]}") || die "$d: Caddy не создал пароль входа"
        [[ $hash == '$2'* ]] || die "$d: Caddy вернул непонятный пароль входа"
        secret_set "$d" http_bcrypt "$hash"
    fi
}

web_write() {
    local w
    [[ ${SRV[web]} == none ]] || "${SRV[web]}_write"
    # Файлы прежнего сервера убираются здесь же: он читал их при запуске и пока работает
    for w in nginx apache caddy; do gen_cleanup "${WEB_DIR[$w]}"; done
}

web_hook() { # после продления сертификата сервер должен его перечитать
    local w=${SRV[web]} text
    case $w in
        nginx) text='nginx -t && systemctl reload nginx' ;;
        apache) text='apache2ctl configtest && systemctl reload apache2' ;;
        caddy) text='# Caddy работает не от root и читает копию
n=${RENEWED_LINEAGE##*/}; d=${n#ws-}; dir=/etc/caddy/ws-certs
[ "$n" != "$d" ] && [ -f "$dir/$d.crt" ] || exit 0
install -m 640 -o root -g caddy "$RENEWED_LINEAGE/fullchain.pem" "$dir/$d.crt" &&
install -m 640 -o root -g caddy "$RENEWED_LINEAGE/privkey.pem" "$dir/$d.key" &&
systemctl reload caddy' ;;
        *) return 0 ;;
    esac
    gen_file "/etc/letsencrypt/renewal-hooks/deploy/ws-$w" 755 $'#!/bin/sh\n# Создано ws: веб-сервер перечитывает продлённые сертификаты.\n'"$text"
}

web_auth_perms() { # web_auth_perms КАТАЛОГ ГРУППА: пароли входа читает только веб-сервер
    local f
    [[ -d $PREFIX$1 ]] || return 0
    chmod 755 "$PREFIX$1"
    for f in "$PREFIX$1"/*; do [[ ! -f $f ]] || run_cmd "права на файл паролей" chgrp "$2" "$f"; done
}

web_interrupted() { # серверы, между которыми оборвалась смена -> REPLY="a b"
    REPLY=""
    if [[ -f $LIB_DIR/web-switch ]]; then read -r REPLY < "$LIB_DIR/web-switch" || true; fi
}

web_finish_switch() { # остановить того из них, кто больше не нужен
    local x
    web_interrupted
    for x in $REPLY; do
        [[ $x != "${SRV[web]}" && $x != "$WEB_OLD" && -n ${WEB_SVC[$x]:-} ]] || continue
        run_cmd "остановка ${LABEL[$x]}" systemctl disable --now "${WEB_SVC[$x]}"
    done
}

web_apply() {
    local w=${SRV[web]} svc
    web_finish_switch
    if [[ $w == none ]]; then
        [[ -z $WEB_OLD ]] || web_stop_old
        return 0
    fi
    svc=${WEB_SVC[$w]}
    if [[ $WEB_FORCE == no && ( -z $WEB_OLD || $WEB_OLD == "$w" ) ]] && ! gen_changed "${WEB_DIR[$w]}" && svc_active "$svc"; then return 0; fi
    install -d -m 755 "$LIB_DIR" "$LIB_DIR/acme" "$LIB_DIR/acme/.well-known" "$LIB_DIR/acme/.well-known/acme-challenge"
    "${w}_prepare"   # новые настройки проверены раньше, чем остановится прежний сервер
    if [[ -n $WEB_OLD && $WEB_OLD != "$w" ]]; then web_stop_old; fi
    TXN_SERVICES+=" $svc"
    if [[ $(readlink "$PREFIX/etc/systemd/system/$svc.service") == /dev/null ]]; then run_cmd "разрешение запуска $svc" systemctl unmask "$svc"; fi
    # Caddy видит новые группы и новый адрес управления только после перезапуска
    if [[ $w == caddy && ( $WEB_FORCE == yes || $WEB_OLD != caddy ) ]] && svc_active caddy; then run_cmd "перезапуск caddy" systemctl restart caddy
    else svc_reload "$svc"; fi
    web_probe
    WEB_FORCE=no
}

web_stop_old() {
    WEB_SWITCHED=$WEB_OLD
    # Если запуск оборвётся здесь, следующий узнает, что работать может любой из двух
    printf '%s %s\n' "$WEB_OLD" "${SRV[web]}" > "$LIB_DIR/web-switch"
    run_cmd "остановка ${LABEL[$WEB_OLD]}" systemctl disable --now "${WEB_SVC[$WEB_OLD]}"
    say "${LABEL[$WEB_OLD]} остановлен, пакет остаётся установленным."
}

web_undo() { # из services_after_undo: файлы уже прежние
    local new=${SRV[web]}
    [[ -n $WEB_SWITCHED ]] || return 0
    if [[ $new != none ]]; then
        systemctl disable --now "${WEB_SVC[$new]}" >/dev/null 2>&1 || true
        TXN_SERVICES=${TXN_SERVICES// ${WEB_SVC[$new]}/}
    fi
    rm -f -- "$LIB_DIR/web-switch"
    if systemctl enable --now "${WEB_SVC[$WEB_SWITCHED]}" >/dev/null 2>&1; then warn "${LABEL[$WEB_SWITCHED]} снова запущен"
    else warn "${LABEL[$WEB_SWITCHED]} не запустился: systemctl status ${WEB_SVC[$WEB_SWITCHED]}"; fi
    WEB_SWITCHED=""
}

web_probe() { # отвечает ли по каждому домену именно наш сервер
    local d i token got name
    name=ws-$(rand_hex 8) token=$(rand_hex 16)
    printf '%s\n' "$token" > "$LIB_DIR/acme/.well-known/acme-challenge/$name"
    chmod 644 "$LIB_DIR/acme/.well-known/acme-challenge/$name"
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        got=""
        for (( i = 0; i < 20; i++ )); do   # reload срабатывает не мгновенно
            got=$(curl -s --noproxy '*' -m 5 --resolve "$d:80:127.0.0.1" "http://$d/.well-known/acme-challenge/$name") || got=""
            [[ $got != "$token" ]] || break
            sleep 0.2
        done
        if [[ $got != "$token" ]]; then rm -f -- "$LIB_DIR/acme/.well-known/acme-challenge/$name"; die "$d: ${LABEL[${SRV[web]}]} не отвечает"; fi
    done
    rm -f -- "$LIB_DIR/acme/.well-known/acme-challenge/$name"
}

le_host() { # куда перенаправлять на https: www без сертификата ведёт на основной домен -> REPLY
    REPLY=$2
    if [[ ${SITE[$1/www]} == yes && " $CERT_NAMES " != *" www.$1 "* ]]; then REPLY=$1; fi
}
