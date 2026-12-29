# shellcheck shell=bash
# Node.js: официальные сборки в /opt/node, каждое приложение - отдельная служба systemd.
#
# /opt/node/v24.24.0 - версия, /opt/node/24 - ссылка на текущую версию ветки.
# Приложение лежит в public, работает от пользователя сайта и слушает 127.0.0.1:$PORT.

NODE_DIR=/opt/node
UNIT_DIR=/etc/systemd/system
NODE_RESTORE=""     # службы, которые надо вернуть при откате
NODE_STARTED=""     # новые службы, запущенные в этой транзакции

node_arch() {
    case ${WS_ARCH:-$(uname -m)} in
        x86_64) REPLY=x64 ;;
        aarch64) REPLY=arm64 ;;
        *) return 1 ;;
    esac
}

node_missing() { # какие ветки ещё не установлены -> REPLY="24 26"
    local v out=""
    for v in ${SRV[node]//,/ }; do
        [[ $v == none || -x $PREFIX$NODE_DIR/$v/bin/node ]] || out+="${out:+ }$v"
    done
    REPLY=$out
}

node_current() { # node_current ВЕТКА -> REPLY=v24.24.0
    REPLY=$(readlink "$PREFIX$NODE_DIR/$1" 2>/dev/null) || REPLY=""
}

node_latest() { # node_latest ВЕТКА -> NODE_VER NODE_SHA NODE_FILE
    local sums re
    node_arch || die "Node.js: нет официальной сборки для процессора $(uname -m)"
    sums=$(curl -fsSL --retry 3 --proto '=https' -m 60 "https://nodejs.org/dist/latest-v$1.x/SHASUMS256.txt") \
        || die "Node.js $1: не удалось получить список версий с nodejs.org"
    re="([0-9a-f]{64})  (node-(v$1\\.[0-9]+\\.[0-9]+)-linux-$REPLY\\.tar\\.gz)"
    [[ $sums =~ $re ]] || die "Node.js $1: в списке версий нет сборки для этого процессора"
    NODE_SHA=${BASH_REMATCH[1]} NODE_FILE=${BASH_REMATCH[2]} NODE_VER=${BASH_REMATCH[3]}
}

node_install() { # node_install ВЕТКА: поставить последнюю версию и переключить ссылку
    local v=$1 dir=$PREFIX$NODE_DIR tmp
    node_latest "$v"
    if [[ ! -x $dir/$NODE_VER/bin/node ]]; then
        run_cmd "каталог $NODE_DIR" install -d -m 755 "$dir"
        # Собирается рядом, чтобы прерванный запуск не оставил половину версии
        rm -rf -- "${dir:?}"/.new.*
        tmp=$(mktemp -d "$dir/.new.XXXXXX")
        fetch "https://nodejs.org/dist/$NODE_VER/$NODE_FILE" "$tmp/node.tar.gz" "$NODE_SHA"
        mkdir "$tmp/x"
        run_cmd "распаковка Node.js $NODE_VER" tar -xzf "$tmp/node.tar.gz" -C "$tmp/x" --strip-components=1 --no-same-owner
        run_cmd "проверка Node.js $NODE_VER" "$tmp/x/bin/node" --version
        : > "$tmp/x/.ws"; chmod 755 "$tmp/x"
        rm -rf -- "${dir:?}/${NODE_VER:?}"
        mv -T -- "$tmp/x" "$dir/$NODE_VER"
        rm -rf -- "${tmp:?}"
    fi
    ln -sfn "$NODE_VER" "$dir/$v.new"
    mv -fT -- "$dir/$v.new" "$dir/$v"
    say "Node.js $NODE_VER установлен."
}

node_deploy() {
    local v
    node_missing
    for v in $REPLY; do node_install "$v"; done
}

node_update() { # свежие выпуски установленных веток, перезапуск приложений
    local v old d x changed=no
    [[ ${SRV[node]} != none ]] || die "Node.js не выбран. Добавить: ws server set --node $NODE_DEFAULT"
    for v in ${SRV[node]//,/ }; do
        node_current "$v"; old=$REPLY
        node_latest "$v"
        if [[ $old == "$NODE_VER" ]]; then say "Node.js $v: $old, свежая"; continue; fi
        node_install "$v"; changed=yes
        for d in "${SITE_LIST[@]}"; do
            [[ ${SITE[$d/node]} == "$v" && ${SITE[$d/enabled]} == yes ]] || continue
            if app_ready "$d"; then app_restart "$d"; fi
        done
        # Прежняя версия остаётся на случай возврата, более старые не нужны
        for x in "$PREFIX$NODE_DIR"/v"$v".*; do
            [[ -f $x/.ws && ${x##*/} != "$NODE_VER" && ${x##*/} != "$old" ]] || continue
            rm -rf -- "${x:?}"
        done
        [[ -z $old ]] || note "Вернуть прежнюю: ln -sfn $old $NODE_DIR/$v, затем перезапустить приложения"
    done
    [[ $changed == no ]] || log_event "обновлён Node.js"
}

# --- приложения ---

app_unit() { REPLY=ws-app-${SITE[$1/user]#ws_}.service; }

app_entry() { # какой файл нужен для запуска -> REPLY
    REPLY=${SITE[$1/start]}
    [[ $REPLY != npm && $REPLY != npm:* ]] || REPLY=package.json
}
app_ready() { app_entry "$1"; [[ -f $PREFIX/var/www/$1/public/$REPLY ]]; }

app_unit_text() {
    local d=$1 u=${SITE[$1/user]} v=${SITE[$1/node]} s=${SITE[$1/start]} cmd entry
    app_entry "$d"; entry=$REPLY
    case $s in
        npm) cmd="$NODE_DIR/$v/bin/npm start --silent" ;;
        npm:*) cmd="$NODE_DIR/$v/bin/npm run ${s#npm:} --silent" ;;
        *) cmd="$NODE_DIR/$v/bin/node $s" ;;
    esac
    put <<CONF
# Создано ws. Свои переменные: /etc/ws/custom/$d.env, затем ws app restart $d
[Unit]
Description=ws: $d
After=network-online.target mariadb.service mysql.service postgresql.service
Wants=network-online.target
# Пока файлы не загружены, служба не считается сломанной
ConditionPathExists=/var/www/$d/public/$entry
StartLimitIntervalSec=60
StartLimitBurst=10

[Service]
User=$u
Group=$u
WorkingDirectory=/var/www/$d/public
Environment=NODE_ENV=production HOST=127.0.0.1 PORT=${SITE[$d/port]}
Environment=PATH=$NODE_DIR/$v/bin:/usr/bin:/bin HOME=/var/www/$d/private
EnvironmentFile=-/etc/ws/env/$d
EnvironmentFile=-/etc/ws/custom/$d.env
ExecStart=$cmd
Restart=always
RestartSec=2
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/var/www/$d/public /var/www/$d/private /var/www/$d/tmp /var/www/$d/logs
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target
CONF
}

app_env_write() { # доступ к базе; файл читает systemd, приложению достаются только переменные
    local d=$1 file=${ETC_DIR:?}/env/${1:?} tmp scheme=mysql port=3306
    if [[ ${SITE[$d/db]} == none ]]; then rm -f -- "$file"; return 0; fi
    secret_load "$d"
    if [[ ${SITE[$d/db]} == postgresql ]]; then scheme=postgresql port=5432; fi
    mkdir -p "$ETC_DIR/env"; chmod 700 "$ETC_DIR/env"
    tmp=$(mktemp "$ETC_DIR/env/.ws.XXXXXX")
    printf 'DB_HOST=127.0.0.1\nDB_PORT=%s\nDB_NAME=%s\nDB_USER=%s\nDB_PASSWORD=%s\nDATABASE_URL=%s://%s:%s@127.0.0.1:%s/%s\n' \
        "$port" "${SITE[$d/db_name]}" "${SITE[$d/user]}" "${SECRET[db_password]:-}" \
        "$scheme" "${SITE[$d/user]}" "${SECRET[db_password]:-}" "$port" "${SITE[$d/db_name]}" > "$tmp"
    chmod 600 "$tmp"
    if cmp -s "$tmp" "$file"; then rm -f -- "${tmp:?}"; else mv -f -- "$tmp" "$file"; fi
}

node_write() {
    local d text
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/node]} != none ]] || continue
        [[ $DRY_RUN == yes ]] || app_env_write "$d"
        text=$(app_unit_text "$d")
        app_unit "$d"
        gen_file "$UNIT_DIR/$REPLY" 644 "$text"
    done
}

node_apply() { # после веб-сервера: старое приложение работает до его переключения
    local d p u changed=no
    for p in "${!GEN_OLD[@]}"; do
        [[ $p == "$UNIT_DIR"/ws-app-* && -z ${GEN[$p]:-} && -e $PREFIX$p ]] || continue
        run_cmd "остановка ${p##*/}" systemctl disable --now "${p##*/}"
        NODE_RESTORE+=" ${p##*/}"
    done
    ! gen_changed "$UNIT_DIR/ws-app-" || changed=yes
    gen_cleanup "$UNIT_DIR/ws-app-"
    [[ $changed == no && -z $NODE_RESTORE ]] || run_cmd "настройки systemd" systemctl daemon-reload
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/node]} != none ]] || continue
        app_unit "$d"; u=$REPLY
        if gen_changed "$UNIT_DIR/$u"; then
            if [[ -n ${GEN_OLD[$UNIT_DIR/$u]:-} ]]; then NODE_RESTORE+=" $u"; else NODE_STARTED+=" $u"; fi
            run_cmd "автозапуск $d" systemctl enable "$u"
            app_start "$d" "$u"
        elif app_ready "$d" && ! svc_active "$u"; then
            app_start "$d" "$u"
        fi
    done
}

app_start() { # сломанное приложение - не повод отменять настройки всего сервера
    try_cmd "запуск $1" systemctl restart "$2" || warn "$1: приложение не запустилось. Установить зависимости: ws app install $1, причина: ws app logs $1"
}

node_undo() { # из services_after_undo: файлы служб уже прежние
    local u
    [[ -n $NODE_RESTORE$NODE_STARTED ]] || return 0
    for u in $NODE_STARTED; do
        systemctl stop "$u" >/dev/null 2>&1 || true
        rm -f -- "$PREFIX${UNIT_DIR:?}/multi-user.target.wants/${u:?}"
    done
    systemctl daemon-reload >/dev/null 2>&1 || true
    for u in $NODE_RESTORE; do
        systemctl enable "$u" >/dev/null 2>&1 && systemctl restart "$u" >/dev/null 2>&1 || warn "служба $u не перезапустилась"
    done
    NODE_RESTORE="" NODE_STARTED=""
}

node_check() { # для deploy_check
    local d u p
    [[ ${SRV[node]} == none ]] || node_arch || bad "Node.js: нет официальной сборки для процессора $(uname -m)"
    for d in "${SITE_LIST[@]}"; do
        p=${SITE[$d/port]}
        [[ ${SITE[$d/node]} != none && ${SITE[$d/enabled]} == yes && $p != none ]] || continue
        app_unit "$d"; u=$REPLY
        port_holder "$p"
        [[ -z $REPLY ]] || svc_active "$u" || bad "$d: порт $p занят: $REPLY. Другой порт: ws site set $d --port НОМЕР"
    done
}

app_wait() { # ответило ли приложение; иначе причина в REASON
    local d=$1 i u code
    app_unit "$d"; u=$REPLY REASON=""
    for (( i = 0; i < ${WS_APP_WAIT:-30}; i++ )); do
        code=$(curl -s --noproxy '*' -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${SITE[$d/port]}/") || code=000
        [[ $code == 000 ]] || return 0
        sleep 0.5
    done
    if svc_active "$u"; then REASON="приложение запущено, но не отвечает на 127.0.0.1:${SITE[$d/port]}. Оно должно слушать порт из переменной PORT"
    else REASON="приложение не запустилось"; fi
    return 1
}

app_restart() {
    local d=$1 u
    app_ready "$d" || die "$d: в public нет файла $REPLY. Загрузите приложение или укажите, что запускать: ws site set $d --start server.js"
    app_unit "$d"; u=$REPLY
    [[ ${SITE[$d/enabled]} == yes ]] || die "$d: сайт отключён"
    app_env_write "$d"
    # Счётчик неудачных запусков: после исправления ошибки начинаем заново
    systemctl reset-failed "$u" >/dev/null 2>&1 || true
    run_cmd "запуск $d" systemctl restart "$u"
    if app_wait "$d"; then say "$d: приложение работает."; else warn "$d: $REASON. Журнал: ws app logs $d"; fi
    app_local "$d" || warn "$d: приложение слушает не только 127.0.0.1, порт ${SITE[$d/port]} может быть виден снаружи. Привяжите его к адресу из переменной HOST"
}

app_local() { # код 1, если порт приложения открыт на внешних адресах
    local out line
    command -v ss >/dev/null || return 0
    out=$(ss -H -ltn "sport = :${SITE[$1/port]}" 2>/dev/null | awk '{print $4}') || return 0
    while read -r line; do
        case $line in ""|127.*|"[::1]"*|"[::ffff:127."*) ;; *) return 1 ;; esac
    done <<<"$out"
}

app_npm() { # зависимости и сборка от имени пользователя сайта
    local d=$1 v=${SITE[$1/node]} cmd=install
    local -a run
    cms_vars "$d"
    [[ -f $PUB/package.json ]] || die "$d: в public нет package.json"
    [[ ! -f $PUB/package-lock.json && ! -f $PUB/npm-shrinkwrap.json ]] || cmd=ci
    run=(env "PATH=$PREFIX$NODE_DIR/$v/bin:/usr/bin:/bin" "$PREFIX$NODE_DIR/$v/bin/npm")
    head_ "Зависимости $d (npm $cmd)"
    # Инструменты сборки часто лежат в devDependencies
    run_cmd "npm $cmd для $d" as_site "${run[@]}" "$cmd" --include=dev --no-audit --no-fund
    run_cmd "сборка $d" as_site "${run[@]}" run build --if-present
    say "Готово."
}

cmd_app() {
    local sub=${1:-} u
    state_load
    if [[ $sub == update ]]; then
        (( $# == 1 )) || die "лишний параметр: $2"
        on_server; sorted_sites; take_lock; node_update; return 0
    fi
    [[ -n $sub && " install start restart stop status logs " == *" $sub "* ]] \
        || die "использование: ws app install|start|stop|restart|status|logs ДОМЕН или ws app update"
    need_site "${2:-}"
    (( $# == 2 )) || die "лишний параметр: $3"
    [[ ${SITE[$DOMAIN/node]} != none ]] || die "$DOMAIN: это не приложение Node.js"
    on_server
    app_unit "$DOMAIN"; u=$REPLY
    case $sub in
        install) take_lock; app_npm "$DOMAIN"; app_restart "$DOMAIN" ;;
        start|restart) take_lock; app_restart "$DOMAIN" ;;
        stop) run_cmd "остановка $DOMAIN" systemctl stop "$u"; say "$DOMAIN: приложение остановлено до ws app start, ws deploy или перезагрузки сервера." ;;
        status) systemctl status --no-pager --lines=5 "$u" || true ;;
        logs) journalctl --no-pager -n 100 -u "$u" ;;
    esac
}
