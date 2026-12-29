# shellcheck shell=bash
# Почтовый сервер Stalwart: SMTP, IMAP, подписи DKIM и фильтр спама в одной программе.
#
# /opt/stalwart/1.4.0 - программа, current - ссылка на рабочую версию; /var/lib/stalwart - вся почта.
# Домены, ящики и псевдонимы хранит сам Stalwart, ws управляет ими через его программу stalwart-cli.
# Управление слушает только 127.0.0.1. Имя сервера - обычный сайт ws: от него сертификат и веб-почта.

MAIL_DIR=/opt/stalwart MAIL_DATA=/var/lib/stalwart MAIL_ETC=/etc/stalwart
MAIL_HTTP=127.0.0.1:8480
MAIL_UNIT=ws-mail.service
MAIL_PORTS="25 465 587 993"
# Формат настроек меняется между ветками, поэтому обновления берутся только из проверенной
MAIL_BRANCH=1.4 MAIL_VER=1.4.0 MAIL_CLI_VER=2.0.2
declare -A MAIL_SHA=(
    [server/x86_64]=e58c4731a9825bb2e0d0a63108c055cc809d8130558592602ff8068750027f52
    [server/aarch64]=d8d558b280e809d80ceffa411dd0fa5317c6b26da389fdd42c9f82202b1b7ceb
    [cli/x86_64]=ec7ccb20e18d3ab734bcb385b5bb42e844da86910e2ed89b1f95ca7c08181f6f
    [cli/aarch64]=006d996a79e9a6f2c464a17e90cd71e4d8c2bffb1c7badcfd51c7d550692e8ce
)
MAIL_RESTART=no
MAIL_USER="" MAIL_PASS=""   # вход ws в управление
MAIL_TMP="" MAIL_RECOVERY=no MAIL_BK_ON=no MAIL_SWAPPED=no

mail_arch() { REPLY=${WS_ARCH:-$(uname -m)}; [[ -n ${MAIL_SHA[server/$REPLY]:-} ]]; }
mail_current() { REPLY=$(readlink "$PREFIX$MAIL_DIR/current" 2>/dev/null) || REPLY=""; }

# --- проверки и план ---

mail_check() { # для deploy_check
    local p d
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/mail]} != none ]] || continue
        secret_load "$d"
        [[ -n ${SECRET[mail_host]:-} ]] || bad "$d: не заданы параметры отправки писем: ws mail relay $d --host ..."
    done
    [[ ${SRV[mail]} != none ]] || return 0
    mail_arch || bad "почта: у Stalwart нет сборки для процессора $REPLY"
    if [[ -e $PREFIX$MAIL_ETC/config.json ]] && ! grep -qs " $MAIL_ETC/config.json\$" "$LIB_DIR/manifest"; then
        bad "Stalwart уже настроен не через ws ($MAIL_ETC/config.json), изменять его не буду"
    fi
    for p in $MAIL_PORTS; do
        port_holder "$p"
        [[ -z $REPLY || $REPLY == stalwart ]] || bad "порт $p занят: $REPLY. Два почтовых сервера вместе не работают, прежний нужно остановить"
    done
}

mail_plan() { # для deploy_plan
    local mem
    if [[ ${SRV[mail]} == none ]]; then
        [[ ${ORIG_SRV[mail]:-none} == none ]] || warn "почтовый сервер остановится и перестанет принимать письма. Ящики останутся в $MAIL_DATA"
        return 0
    fi
    [[ ! -x $PREFIX$MAIL_DIR/current/stalwart ]] || return 0
    head_ "Почтовый сервер"
    say "  Stalwart $MAIL_VER будет загружен с github.com в $MAIL_DIR"
    say "  имя сервера: ${SRV[mail]}, порты: ${MAIL_PORTS// /, }"
    if [[ -r $SYSROOT/proc/meminfo ]]; then
        mem=$(awk '$1=="MemTotal:"{print int($2/1024)}' "$SYSROOT/proc/meminfo")
        (( mem >= 1400 )) || warn "памяти $mem МБ: для почты вместе с сайтами лучше от 2 ГБ"
    fi
    note "Получится ли отправлять письма с этого сервера: ws mail check ${SRV[mail]}"
}

# --- файлы ---

mail_unit_text() {
    put <<CONF
# Создано ws.
[Unit]
Description=ws: почтовый сервер Stalwart
After=network-online.target
Wants=network-online.target

[Service]
User=stalwart
Group=stalwart
UMask=0077
# Только на время первой настройки, потом файла нет
EnvironmentFile=-/run/ws-mail.env
ExecStart=$MAIL_DIR/current/stalwart --config=$MAIL_ETC/config.json
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
TimeoutStopSec=60
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=$MAIL_DATA
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target
CONF
}

mail_write() { # из configs_write
    local text
    [[ ${SRV[mail]} != none ]] || return 0
    text=$(mail_unit_text)
    gen_file "$UNIT_DIR/$MAIL_UNIT" 644 "$text"
    gen_file "$MAIL_ETC/config.json" 644 "{\"@type\":\"RocksDb\",\"path\":\"$MAIL_DATA/\"}"
    text=$(put <<CONF
#!/bin/sh
# Создано ws: почтовый сервер работает не от root и читает копию сертификата.
[ "\${RENEWED_LINEAGE##*/}" = "ws-${SRV[mail]}" ] || exit 0
install -m 640 -o root -g stalwart "\$RENEWED_LINEAGE/fullchain.pem" $MAIL_ETC/tls/mail.crt &&
install -m 640 -o root -g stalwart "\$RENEWED_LINEAGE/privkey.pem" $MAIL_ETC/tls/mail.key &&
systemctl reload ws-mail
CONF
)
    gen_file /etc/letsencrypt/renewal-hooks/deploy/ws-mail 755 "$text"
}

mail_apply() { # в общей транзакции, до удаления лишних файлов
    if [[ ${SRV[mail]} == none && -n ${GEN_OLD[$UNIT_DIR/$MAIL_UNIT]:-} && -e $PREFIX$UNIT_DIR/$MAIL_UNIT ]]; then
        run_cmd "остановка почтового сервера" systemctl disable --now "$MAIL_UNIT"
        NODE_RESTORE+=" $MAIL_UNIT"
    fi
    if gen_changed "$UNIT_DIR/$MAIL_UNIT" || gen_changed "$MAIL_ETC/"; then
        MAIL_RESTART=yes
        run_cmd "настройки systemd" systemctl daemon-reload
    fi
    gen_cleanup "$UNIT_DIR/$MAIL_UNIT"
    gen_cleanup "$MAIL_ETC/"
}

# --- установка ---

mail_release() { # mail_release server|cli ВЕРСИЯ -> MAIL_URL MAIL_SUM
    local arch file
    mail_arch || die "почта: нет сборки для процессора $REPLY"
    arch=$REPLY
    if [[ $1 == server ]]; then file=stalwart/releases/download/v$2/stalwart-$arch-unknown-linux-gnu.tar.gz
    else file=cli/releases/download/v$2/stalwart-cli-$arch-unknown-linux-gnu.tar.xz; fi
    MAIL_URL=https://github.com/stalwartlabs/$file MAIL_SUM=""
    if [[ $2 == "$MAIL_VER" || $1 == cli ]]; then MAIL_SUM=${MAIL_SHA[$1/$arch]}
    else
        MAIL_SUM=$(curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' -m 60 "$MAIL_URL.sha256") || MAIL_SUM=""
        MAIL_SUM=${MAIL_SUM%% *}
    fi
    [[ $MAIL_SUM =~ ^[0-9a-f]{64}$ ]] || die "Stalwart $2: не удалось получить контрольную сумму"
}

mail_install() { # mail_install ВЕРСИЯ: положить рядом, ссылку current не трогать
    local v=$1 dir=$PREFIX$MAIL_DIR tmp
    [[ ! -x $dir/$v/stalwart ]] || return 0
    run_cmd "каталог $MAIL_DIR" install -d -m 755 "$dir"
    rm -rf -- "${dir:?}"/.new.*
    tmp=$(mktemp -d "$dir/.new.XXXXXX")
    mkdir "$tmp/x" "$tmp/c"
    mail_release server "$v"; fetch "$MAIL_URL" "$tmp/server.tar.gz" "$MAIL_SUM"
    mail_release cli "$MAIL_CLI_VER"; fetch "$MAIL_URL" "$tmp/cli.tar.xz" "$MAIL_SUM"
    run_cmd "распаковка Stalwart $v" tar -xzf "$tmp/server.tar.gz" -C "$tmp/x" --no-same-owner stalwart
    run_cmd "распаковка stalwart-cli" tar -xJf "$tmp/cli.tar.xz" -C "$tmp/c" --no-same-owner --strip-components=1
    mv -- "$tmp/c/stalwart-cli" "$tmp/x/stalwart-cli"
    chmod 755 "$tmp/x" "$tmp/x/stalwart" "$tmp/x/stalwart-cli"
    run_cmd "проверка stalwart-cli" "$tmp/x/stalwart-cli" --version
    rm -rf -- "${dir:?}/${v:?}"
    mv -T -- "$tmp/x" "$dir/$v"
    rm -rf -- "${tmp:?}"
    say "Stalwart $v загружен."
}
mail_use() { # переключить ссылку на версию
    ln -sfn "$1" "$PREFIX$MAIL_DIR/current.new"
    mv -fT -- "$PREFIX$MAIL_DIR/current.new" "$PREFIX$MAIL_DIR/current"
}

mail_cert() { # копия сертификата сайта; код 1, если ничего не изменилось
    local dir=$PREFIX$MAIL_ETC/tls
    ssl_select "${SRV[mail]}"
    [[ $CERT_KIND != none ]] || die "${SRV[mail]}: для почты нужен SSL"
    if cmp -s "$PREFIX$CERT_CRT" "$dir/mail.crt" && cmp -s "$PREFIX$CERT_KEY" "$dir/mail.key"; then return 1; fi
    run_cmd "сертификат почты" install -m 640 -o root -g stalwart "$PREFIX$CERT_CRT" "$dir/mail.crt"
    run_cmd "ключ почты" install -m 640 -o root -g stalwart "$PREFIX$CERT_KEY" "$dir/mail.key"
}

# --- управление ---

mail_auth() { # -> MAIL_USER MAIL_PASS
    read -r MAIL_USER MAIL_PASS < <(secret_load mail; printf '%s %s\n' "${SECRET[admin]:-}" "${SECRET[admin_password]:-}") || true
}
mail_cli() { # пароль - через окружение: в списке процессов его не видно
    mkdir -p "$LIB_DIR/mail"
    HOME=$LIB_DIR/mail STALWART_URL=http://$MAIL_HTTP STALWART_USER=$MAIL_USER STALWART_PASSWORD=$MAIL_PASS \
        "$PREFIX$MAIL_DIR/current/stalwart-cli" "$@" </dev/null
}
mail_login() { mail_auth; [[ -n $MAIL_USER ]] && mail_cli query Domain --json --fields name >/dev/null 2>&1; }

mail_do() { # mail_do "что" СТРОКИ_ПЛАНА: внутри могут быть пароли, поэтому файл только для root
    MAIL_TMP=$(mktemp)
    printf '%s\n' "$2" > "$MAIL_TMP"
    run_cmd "$1" mail_cli apply --file "$MAIL_TMP"
    rm -f -- "$MAIL_TMP"; MAIL_TMP=""
}

mail_rows() { # mail_rows ОБЪЕКТ поле...: по строке на запись, поля через табуляцию, пустое поле - «-»
    local obj=$1 x list="" out; shift
    for x in "$@"; do list+="${list:+,}${x%%.*}"; done
    out=$(mail_cli query "$obj" --json --fields "$list" 2>/dev/null) || return 1
    [[ -n $out ]] || return 0
    python3 -c '
import json, sys
def text(v):
    if isinstance(v, dict):
        v = ",".join("%s@%s" % (i["name"], i["domainId"]) if isinstance(i, dict) and "domainId" in i else str(k) for k, i in v.items())
    return "-" if v is None or v == "" else " ".join(str(v).split())
for line in sys.stdin:
    if not line.strip(): continue
    row, out = json.loads(line), []
    for f in sys.argv[1:]:
        v = row
        for k in f.split("."): v = v.get(k) if isinstance(v, dict) else None
        out.append(text(v))
    print("\t".join(out))
' "$@" <<<"$out"
}

json_str() { # -> REPLY в кавычках; управляющие символы отклоняются раньше
    local t=${1//\\/\\\\}
    REPLY="\"${t//\"/\\\"}\""
}

mail_wait() { # пока не ответит управление
    local i
    for (( i = 0; i < ${WS_MAIL_WAIT:-120}; i++ )); do
        ! curl -s --noproxy '*' -o /dev/null -m 2 "http://$MAIL_HTTP/" || return 0
        sleep 0.5
    done
    return 1
}
mail_restart() {
    run_cmd "запуск почтового сервера" systemctl restart "$MAIL_UNIT"
    mail_wait || die "почтовый сервер не запустился. Причина: journalctl -u ws-mail -n 50"
    MAIL_RESTART=no
}

mail_config() { # все настройки сервера; повторное применение ничего не портит
    local h=${SRV[mail]} pass a x out="'mx'" list="" n=0 name proto addr tls
    json_str "$h"; h=$REPLY
    secret_load mail
    json_str "${SECRET[admin_password]}"; pass=$REPLY
    a="[::]"; [[ -e $SYSROOT/proc/net/if_inet6 ]] || a=0.0.0.0
    for x in "smtp smtp $a:25" "submissions smtp $a:465 tls" "submission smtp $a:587" "imaps imap $a:993 tls" \
        "sieve manageSieve 127.0.0.1:4190" "ws-control http $MAIL_HTTP plain"; do
        read -r name proto addr tls <<<"$x"
        n=$((n + 1))
        list+="${list:+,}\"l$n\":{\"name\":\"$name\",\"protocol\":\"$proto\",\"bind\":{\"$addr\":true}"
        case $tls in tls) list+=',"implicitTls":true' ;; plain) list+=',"useTls":false' ;; esac
        list+="}"
    done
    # Ключи DKIM владелец вписывает в DNS руками: сами собой они меняться не должны
    put <<CONF
{"@type":"upsert","object":"Domain","matchOn":["name"],"value":{"host":{"name":$h,"certificateManagement":{"@type":"Manual"},"dkimManagement":{"@type":"Automatic","rotateAfter":315360000000},"dnsManagement":{"@type":"Manual"}}}}
{"@type":"upsert","object":"Certificate","matchOn":["certificate"],"value":{"crt":{"certificate":{"@type":"File","filePath":"$MAIL_ETC/tls/mail.crt"},"privateKey":{"@type":"File","filePath":"$MAIL_ETC/tls/mail.key"}}}}
{"@type":"update","object":"SystemSettings","value":{"defaultHostname":$h,"defaultDomainId":"#host","defaultCertificateId":"#crt"}}
{"@type":"reconcile","object":"NetworkListener","matchOn":["name"],"value":{$list}}
{"@type":"upsert","object":"Account","matchOn":["name","domainId"],"value":{"adm":{"@type":"User","name":"ws-admin","domainId":"#host","roles":{"@type":"Admin"},"credentials":{"0":{"@type":"Password","secret":$pass}}}}}
{"@type":"upsert","object":"AllowedIp","matchOn":["address"],"value":{"lo":{"address":"127.0.0.1"}}}
{"@type":"reconcile","object":"Tracer","matchOn":["@type"],"value":{"log":{"@type":"Stdout","enable":true,"level":"info","ansi":false}}}
{"@type":"update","object":"DataRetention","value":{"backupTarget":{"@type":"Disabled"}}}
{"@type":"update","object":"SpamSettings","value":{"enable":$([[ ${SRV[mail_spam]} == no ]] && echo false || echo true)}}
{"@type":"upsert","object":"MtaInboundThrottle","matchOn":["description"],"value":{"ip":{"description":"Sender IP throttle","enable":true,"key":{"remoteIp":true},"match":{"match":{"0":{"if":"remote_ip == '127.0.0.1' || remote_ip == '::1'","then":"false"}},"else":"true"},"rate":{"count":5,"period":1000}},"rcpt":{"description":"Sender address to recipient throttle","enable":true,"key":{"senderDomain":true,"rcpt":true},"match":{"match":{"0":{"if":"!is_empty(authenticated_as)","then":"false"}},"else":"true"},"rate":{"count":25,"period":3600000}},"box":{"description":"ws: letters per mailbox","enable":true,"key":{"authenticatedAs":true},"match":{"match":{"0":{"if":"!is_empty(authenticated_as)","then":"true"}},"else":"false"},"rate":{"count":300,"period":3600000}}}}
CONF
    if [[ -n ${SECRET[out_host]:-} ]]; then
        out="'ws-relay'"
        json_str "${SECRET[out_user]}"; x=$REPLY
        json_str "${SECRET[out_password]}"
        printf '{"@type":"upsert","object":"MtaRoute","matchOn":["name"],"value":{"r":{"@type":"Relay","name":"ws-relay","host":"%s","port":%s,"implicitTls":%s,"auth":{"@type":"Basic","username":%s,"secret":{"@type":"Value","secret":%s}}}}}\n' \
            "${SECRET[out_host]}" "${SECRET[out_port]}" "$([[ ${SECRET[out_port]} == 465 ]] && echo true || echo false)" "$x" "$REPLY"
    fi
    printf '{"@type":"update","object":"MtaOutboundStrategy","value":{"route":{"match":{"0":{"if":"is_local_domain(rcpt_domain)","then":"%s"}},"else":"%s"}}}\n' "'local'" "$out"
}

mail_recover() { # первая настройка или утерянный пароль: запуск в особом режиме, где вход задаёт ws
    local pass env=$PREFIX/run/ws-mail.env
    pass=$(rand_hex 16)
    MAIL_RECOVERY=yes
    ( umask 077; printf 'STALWART_RECOVERY_MODE=1\nSTALWART_RECOVERY_ADMIN=admin:%s\nSTALWART_RECOVERY_MODE_BIND=%s\nSTALWART_RECOVERY_MODE_PORT=%s\n' \
        "$pass" "${MAIL_HTTP%:*}" "${MAIL_HTTP#*:}" > "$env" )
    mail_restart
    MAIL_USER=admin MAIL_PASS=$pass
}

mail_deploy() {
    local h=${SRV[mail]} text sum
    [[ $h != none ]] || return 0
    head_ "Почтовый сервер"
    if [[ -z $(user_home stalwart) ]]; then
        run_cmd "пользователь stalwart" useradd --system --user-group --no-create-home --home-dir "$MAIL_DATA" --shell /usr/sbin/nologin stalwart
    fi
    run_cmd "каталог настроек почты" install -d -m 750 -o root -g stalwart "$PREFIX$MAIL_ETC" "$PREFIX$MAIL_ETC/tls"
    run_cmd "каталог почты" install -d -m 700 -o stalwart -g stalwart "$PREFIX$MAIL_DATA"
    mail_current
    if [[ -z $REPLY || ! -x $PREFIX$MAIL_DIR/$REPLY/stalwart ]]; then mail_install "$MAIL_VER"; mail_use "$MAIL_VER"; MAIL_RESTART=yes; fi
    if [[ -e $PREFIX/run/ws-mail.env ]]; then rm -f -- "$PREFIX/run/ws-mail.env"; MAIL_RESTART=yes; fi
    if mail_cert && [[ $MAIL_RESTART == no ]] && svc_active "$MAIL_UNIT"; then run_cmd "новый сертификат почты" systemctl reload "$MAIL_UNIT"; fi
    run_cmd "автозапуск почты" systemctl enable "$MAIL_UNIT"
    secret_load mail
    [[ -n ${SECRET[admin_password]:-} ]] || secret_set mail admin_password "$(rand_hex 20)"
    text=$(mail_config)
    sum_of <<<"$text"; sum=$REPLY
    secret_load mail
    if [[ ${SECRET[plan]:-} == "$sum" ]]; then
        if [[ $MAIL_RESTART == yes ]] || ! svc_active "$MAIL_UNIT"; then mail_restart; fi
        if mail_login; then mail_ports; return 0; fi
    fi
    # Без настроек сервер открыл бы все порты по умолчанию, поэтому сначала особый режим
    if [[ -z ${SECRET[admin]:-} ]]; then mail_recover
    else
        if [[ $MAIL_RESTART == yes ]] || ! svc_active "$MAIL_UNIT"; then mail_restart; fi
        mail_login || mail_recover
    fi
    mail_do "настройка почтового сервера" "$text"
    rm -f -- "$PREFIX/run/ws-mail.env"
    mail_restart; MAIL_RECOVERY=no
    secret_set mail admin "ws-admin@$h" plan "$sum"
    mail_login || die "почтовый сервер настроен, но не принимает вход ws. Повторите: ws deploy"
    mail_ports
}

mail_ports() { # слушает ли сервер то, что должен
    local p i bad=""
    if command -v ss >/dev/null; then
        for (( i = 0; i < 5; i++ )); do
            bad=""
            for p in $MAIL_PORTS; do port_holder "$p"; [[ $REPLY == stalwart ]] || bad+=" $p"; done
            [[ -n $bad ]] || break
            sleep 1
        done
    fi
    if [[ -z $bad ]]; then say "Почтовый сервер работает."
    else warn "почтовый сервер запущен, но не открыл порты:$bad. Причина: journalctl -u ws-mail -n 50"; fi
}

mail_abort() { # из on_exit
    local rc=0
    [[ -z $MAIL_TMP ]] || rm -f -- "$MAIL_TMP"
    if [[ $MAIL_BK_ON == yes ]]; then mail_bk_target off || rc=1; rm -rf -- "${PREFIX:-}${MAIL_DATA:?}/ws-backup"; fi
    [[ $MAIL_RECOVERY == no ]] || rm -f -- "$PREFIX/run/ws-mail.env"
    if [[ $MAIL_SWAPPED == yes ]]; then mail_data_undo || rc=1
    elif [[ $MAIL_RECOVERY == yes ]]; then
        # Ненастроенный сервер работать не должен
        systemctl stop "$MAIL_UNIT" >/dev/null 2>&1 || rc=1
        warn "настройка почтового сервера не закончена, он остановлен. Повторить: ws deploy"
    fi
    return "$rc"
}

# --- копии ---

mail_backup_dir() { REPLY=$PREFIX/var/backups/ws/mail; }

mail_bk_target() { # Stalwart пишет копии, только пока включено место для них
    local t='{"@type":"Disabled"}'
    [[ $1 == off ]] || t="{\"@type\":\"FileSystem\",\"path\":\"$MAIL_DATA/ws-backup\"}"
    MAIL_TMP=$(mktemp)
    printf '{"@type":"update","object":"DataRetention","value":{"backupTarget":%s}}\n' "$t" > "$MAIL_TMP"
    try_cmd "место для копии почты" mail_cli apply --file "$MAIL_TMP" || return 1
    rm -f -- "$MAIL_TMP"; MAIL_TMP=""
    MAIL_BK_ON=no; [[ $1 == off ]] || MAIL_BK_ON=yes
}

mail_backup() { # mail_backup "" | -auto | -before -> REPLY=файл
    local dir work=$PREFIX$MAIL_DATA/ws-backup stamp file i out src="" id was=" "
    mail_backup_dir; dir=$REPLY
    mkdir -p "$dir"; chmod 700 "$dir"
    mail_login || die "почтовый сервер не отвечает, копия почты не сделана. Проверить: ws doctor"
    rm -rf -- "${work:?}"
    backup_space "$dir" 0 "$PREFIX$MAIL_DATA" "$PREFIX$MAIL_DATA"
    run_cmd "место для копии почты" install -d -m 700 -o stalwart -g stalwart "$work"
    mail_bk_target on || die "копия почты не удалась, подробности: $LOG_DIR/deploy.log"
    # Прошлый сбой Stalwart помнит: его запись не должна сойти за новую
    out=$(mail_rows Task id @type) || die "почтовый сервер не отдал список заданий, копия не сделана"
    while read -r id i; do
        [[ $i == StoreMaintenance ]] || continue
        try_cmd "запись о прошлом сбое копии" mail_cli delete Task --ids "$id" || true
        was+="$id "
    done <<<"$out"
    run_cmd "копия почты" mail_cli create Task/StoreMaintenance --json '{"maintenanceType":"backup"}'
    for (( i = 0; i < ${WS_MAIL_BACKUP_WAIT:-7200}; i++ )); do
        sleep 0.5
        out=$(mail_cli query Task --json 2>/dev/null) || continue
        for id in $was; do out=$(grep -vF "\"id\":\"$id\"" <<<"$out") || out=""; done
        out=$(grep '"StoreMaintenance"' <<<"$out") || { src=$(compgen -G "$work/backup-*/manifest.json" | tail -1) || src=""; break; }
        [[ $out != *'"Failed"'* ]] || die "копия почты не удалась: $(grep -o '"failureReason":"[^"]*"' <<<"$out" | head -1)"
    done
    [[ -n $src ]] || die "копия почты не удалась: Stalwart её не создал"
    mail_bk_target off || warn "не удалось выключить место для копий в Stalwart"
    printf -v stamp '%(%Y%m%d-%H%M%S)T'
    file=$dir/mail-$stamp${1:-}.tar
    BK_STAGE=$(mktemp -d "$dir/.new.XXXXXX")
    mail_current
    printf 'version = %s\nhost = %s\nstalwart = %s\n' "$WS_VERSION" "${SRV[mail]}" "$REPLY" > "$BK_STAGE/info"
    cat "$ETC_DIR/secrets/mail" > "$BK_STAGE/secrets"
    mv -T -- "${src%/*}" "$BK_STAGE/data"
    BK_PART=$file.part
    ( umask 077; : > "$BK_PART" )
    # Внутри уже сжатые файлы
    run_cmd "архив почты" tar -cf "$file.part" --numeric-owner -C "$BK_STAGE" info secrets data
    rm -rf -- "${BK_STAGE:?}" "${work:?}"; BK_STAGE=""
    sha256sum < "$file.part" | cut -d' ' -f1 > "$file.sha256"
    mv -f -- "$file.part" "$file"; BK_PART=""
    log_event "копия $file"
    REPLY=$file
}

mail_backup_rotate() { # сколько автоматических копий оставить
    local f
    local -a all=()
    mail_backup_dir
    for f in "$REPLY"/mail-*-auto.tar; do [[ ! -f $f ]] || all+=("$f"); done
    while (( ${#all[@]} > $1 )); do
        rm -f -- "${all[0]:?}" "${all[0]:?}.sha256"
        all=("${all[@]:1}")
    done
}

mail_data_old() { REPLY=$PREFIX$MAIL_DATA.ws-old; }
mail_data_undo() { # вернуть почту, какой она была до обновления или восстановления
    local old
    mail_data_old; old=$REPLY
    MAIL_SWAPPED=no
    rm -rf -- "$PREFIX${MAIL_DATA:?}.ws-new"
    [[ -d $old ]] || return 0
    warn "возвращаю прежнюю почту"
    systemctl stop "$MAIL_UNIT" >/dev/null 2>&1 || true
    rm -rf -- "${PREFIX}${MAIL_DATA:?}"
    mv -T -- "$old" "$PREFIX$MAIL_DATA" || return 1
    systemctl start "$MAIL_UNIT" >/dev/null 2>&1 || return 1
}

mail_restore() {
    local file=$1 old got line work=$PREFIX$MAIL_DATA.ws-new
    local -a kv=()
    [[ ${SRV[mail]} != none ]] || die "сначала установите почтовый сервер: ws mail setup ИМЯ"
    [[ -f $file ]] || die "нет файла $file"
    if [[ -f $file.sha256 ]]; then
        got=$(sha256sum < "$file")
        [[ ${got%% *} == "$(cat -- "$file.sha256")" ]] || die "копия повреждена: контрольная сумма не совпала"
    fi
    got=$(tar -tf "$file" 2>/dev/null) || die "это не копия почты ws"
    [[ $got == *data/manifest.json* && $got == *info* ]] || die "это не копия почты ws"
    warn "Все ящики, домены и письма будут заменены содержимым копии. Нынешние сначала сохраню"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите имя почтового сервера (${SRV[mail]}): "
        [[ $REPLY == "${SRV[mail]}" ]] || { say "Отменено, ничего не изменено."; return 0; }
    fi
    take_lock
    mail_backup -before; say "Нынешняя почта сохранена: ${REPLY#"$PREFIX"}"
    backup_space "$PREFIX/var/lib" "$(( $(du -m -- "$file" | cut -f1) * 3 ))"
    mail_data_old; old=$REPLY
    rm -rf -- "${old:?}" "${work:?}"
    run_cmd "остановка почтового сервера" systemctl stop "$MAIL_UNIT"
    MAIL_SWAPPED=yes
    mv -T -- "$PREFIX$MAIL_DATA" "$old"
    run_cmd "каталог почты" install -d -m 700 -o stalwart -g stalwart "$PREFIX$MAIL_DATA" "$work"
    # Распаковка рядом, а не внутри: Stalwart загружает копию только в пустой каталог.
    # Копия могла прийти с другого сервера: распаковка не от root
    run_cmd "распаковка копии" mail_untar "$file" "$work"
    [[ -d $work/data && ! -L $work/data ]] || die "это не копия почты ws"
    run_cmd "загрузка почты из копии" runuser -u stalwart -- "$PREFIX$MAIL_DIR/current/stalwart" "--config=$MAIL_ETC/config.json" --restore-backup "$MAIL_DATA.ws-new/data"
    rm -rf -- "${work:?}"
    # Внешний SMTP для исходящих писем тоже из копии, если здесь он не задан
    secret_load mail
    if [[ -z ${SECRET[out_host]:-} ]]; then
        while IFS= read -r line; do
            if [[ $line =~ ^(out_host|out_port|out_user|out_password)\ =\ ([[:print:]]+)$ ]]; then kv+=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"); fi
        done < <(tar -xOf "$file" secrets)
        (( ${#kv[@]} != 8 )) || secret_set mail "${kv[@]}"
    fi
    # Вход и имя сервера в копии могут быть другими: настроить заново
    secret_set mail plan ""
    MAIL_RESTART=yes
    mail_deploy
    MAIL_SWAPPED=no
    rm -rf -- "${old:?}"
    log_event "почта восстановлена из ${file##*/}"
    say "Почта восстановлена."
}
mail_untar() { ( cd / && runuser -u stalwart -- tar -xf - -C "$2" --no-same-owner info data < "$1" ); }

# --- обновление ---

mail_latest() { # последний выпуск проверенной ветки -> REPLY
    local json
    json=$(curl -fsSL --retry 3 --proto '=https' -m 60 "https://api.github.com/repos/stalwartlabs/stalwart/releases?per_page=30") || return 1
    REPLY=$(grep -oE "\"tag_name\": *\"v${MAIL_BRANCH//./\\.}\\.[0-9]+\"" <<<"$json" | grep -oE "${MAIL_BRANCH//./\\.}\\.[0-9]+" | sort -V | tail -1) || return 1
    [[ -n $REPLY ]]
}

mail_update() {
    local cur new old x
    mail_current; cur=$REPLY
    mail_latest || die "не удалось узнать последнюю версию Stalwart"
    new=$REPLY
    if [[ $cur == "$new" || $(printf '%s\n%s\n' "$cur" "$new" | sort -V | tail -1) == "$cur" ]]; then say "Stalwart $cur, свежая"; return 0; fi
    mail_install "$new"
    mail_backup -before; say "Копия почты: ${REPLY#"$PREFIX"}"
    mail_data_old; old=$REPLY
    rm -rf -- "${old:?}"
    backup_space "$PREFIX/var/lib" 0 "$PREFIX$MAIL_DATA"
    run_cmd "остановка почтового сервера" systemctl stop "$MAIL_UNIT"
    # Новая версия может изменить формат данных: возвращаться нужно вместе с ними
    if ! try_cmd "копия данных почты" cp -a "$PREFIX$MAIL_DATA" "$old"; then
        rm -rf -- "${old:?}"; systemctl start "$MAIL_UNIT" >/dev/null 2>&1 || true
        die "не удалось скопировать данные почты, версия осталась прежней"
    fi
    mail_use "$new"
    if try_cmd "запуск Stalwart $new" systemctl start "$MAIL_UNIT" && mail_wait && mail_login; then
        rm -rf -- "${old:?}"
        for x in "$PREFIX$MAIL_DIR"/[0-9]*; do
            [[ ! -d $x || ${x##*/} == "$new" || ${x##*/} == "$cur" ]] || rm -rf -- "${x:?}"
        done
        log_event "Stalwart обновлён: $cur -> $new"
        say "Stalwart обновлён: $cur -> $new"
        return 0
    fi
    mail_use "$cur"
    mail_data_undo || die "прежняя версия почтового сервера не запустилась: journalctl -u ws-mail -n 50"
    die "Stalwart $new не заработал, возвращена версия $cur"
}
