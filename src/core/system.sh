# shellcheck shell=bash
# Запуск системных команд, созданные файлы, пароли.
# Пути внутри конфигов настоящие; $PREFIX добавляется только при обращении к файлам.

RUN_TMP=""   # общий файл вывода, удаляется при выходе
run_cmd() { # run_cmd "что делаем" команда...; вывод - в журнал, при ошибке показать конец
    local what=$1 rc=0 tmp; shift
    if [[ -z $RUN_TMP ]]; then RUN_TMP=$(mktemp); mkdir -p "$LOG_DIR"; fi
    tmp=$RUN_TMP
    # Пакетам и службам нужна обычная маска прав
    ( umask 022; "$@" ) >"$tmp" 2>&1 </dev/null || rc=$?
    read_file "$tmp"
    printf '%(%F %T)T == %s (код %s)\n%s' -1 "$what" "$rc" "$REPLY" >> "$LOG_DIR/deploy.log"
    if (( rc )); then
        err "$what: не получилось (код $rc)"
        tail -n 20 "$tmp" >&2
        die "подробности: $LOG_DIR/deploy.log"
    fi
}

try_cmd() { # как run_cmd, но сбой не останавливает работу: решает тот, кто вызвал
    local what=$1 rc=0; shift
    mkdir -p "$LOG_DIR"
    printf '%(%F %T)T == %s\n' -1 "$what" >> "$LOG_DIR/deploy.log"
    ( umask 022; "$@" ) >>"$LOG_DIR/deploy.log" 2>&1 </dev/null || rc=$?
    return "$rc"
}

svc_active() { systemctl is-active --quiet "$1"; }
svc_reload() { # перечитать настройки или запустить
    if svc_active "$1"; then run_cmd "перезагрузка настроек $1" systemctl reload "$1"
    else run_cmd "запуск $1" systemctl enable --now "$1"; fi
}

rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# --- пароли: /etc/ws/secrets/<домен>, только для root ---

declare -A SECRET=()
secret_load() {
    local line file=$ETC_DIR/secrets/$1
    SECRET=()
    [[ -f $file ]] || return 0
    while IFS= read -r line; do
        if [[ $line =~ ^([a-z_]+)\ =\ (.*)$ ]]; then SECRET[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; fi
    done < "$file"
}
secret_set() { # secret_set ДОМЕН ключ значение [ключ значение...]
    local d=$1 k tmp; shift
    secret_load "$d"
    while (( $# )); do SECRET[$1]=$2; shift 2; done
    mkdir -p "$ETC_DIR/secrets"; chmod 700 "$ETC_DIR/secrets"
    tmp=$(mktemp "$ETC_DIR/secrets/.ws.XXXXXX")
    for k in "${!SECRET[@]}"; do printf '%s = %s\n' "$k" "${SECRET[$k]}"; done | sort > "$tmp"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$ETC_DIR/secrets/$d"
}

# --- созданные конфиги ---
# Каждый проход описывает полный набор файлов. Лишние из прошлого набора удаляются,
# изменённые вручную не затираются молча.

declare -A GEN=() GEN_OLD=()
GEN_CHANGED=()
gen_begin() {
    local sum path
    GEN=() GEN_OLD=() GEN_CHANGED=()
    [[ -f $LIB_DIR/manifest ]] || return 0
    while read -r sum path; do [[ -z $path ]] || GEN_OLD[$path]=$sum; done < "$LIB_DIR/manifest"
}
sum_of() { local s; s=$(sha256sum); REPLY=${s%% *}; }

gen_file() { # gen_file ПУТЬ РЕЖИМ СОДЕРЖИМОЕ
    local path=$1 full=$PREFIX$1 new cur="" ok
    sum_of <<<"$3"; new=$REPLY
    GEN[$path]=$new
    if [[ -f $full ]]; then
        read_file "$full"
        if [[ $REPLY == "$3"$'\n' ]]; then cur=$new; else sum_of < "$full"; cur=$REPLY; fi
    fi
    [[ $cur != "$new" ]] || { [[ $DRY_RUN == yes ]] || txn_write "$full" "$2" "$3"; return 0; }
    GEN_CHANGED+=("$path")
    if [[ $DRY_RUN == yes ]]; then
        if [[ -n $cur ]]; then say "  ~ $path"; else say "  + $path"; fi
        return 0
    fi
    if [[ -n $cur && ${GEN_OLD[$path]:-} != "$cur" ]]; then
        warn "$path изменён вручную. Свои дополнения лучше держать в /etc/ws/custom"
        diff -u --label "сейчас" --label "будет" "$full" - <<<"$3" >&2 || true
        mkdir -p "$PREFIX/var/backups/ws/manual"
        ok="$PREFIX/var/backups/ws/manual/$(date +%Y%m%d-%H%M%S)${path//\//_}"
        cp -p -- "$full" "$ok"
        note "Копия: $ok"
        if [[ $ASSUME_YES == no ]] && interactive; then
            ask_yesno ok "Заменить файл?" no
            [[ $ok == yes ]] || die "файл оставлен, применение остановлено"
        fi
    fi
    txn_write "$full" "$2" "$3"
}
gen_changed() { # изменилось ли что-то с таким началом пути
    local p
    for p in "${GEN_CHANGED[@]}"; do [[ $p != "$1"* ]] || return 0; done
    return 1
}
gen_cleanup() { # убрать прежние файлы с таким началом пути, которых нет в новом наборе
    local p
    for p in "${!GEN_OLD[@]}"; do
        [[ $p == "$1"* && -z ${GEN[$p]:-} && -e $PREFIX$p ]] || continue
        GEN_CHANGED+=("$p")
        if [[ $DRY_RUN == yes ]]; then say "  - $p"; else txn_remove "$PREFIX$p"; fi
    done
}
gen_end() {
    local p out=""
    for p in "${!GEN[@]}"; do out+="${GEN[$p]} $p"$'\n'; done
    txn_write "$LIB_DIR/manifest" 640 "$(sort -k2 <<<"${out%$'\n'}")"
}
