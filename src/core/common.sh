# shellcheck shell=bash
# Общие настройки, вывод, обработка ошибок.
set -Eeuo pipefail
umask 027
export LC_ALL=C.UTF-8
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin   # после su в Debian их может не быть

WS_VERSION="0.9.1"
PREFIX=${WS_FSROOT:-}   # корень файловой системы: --root DIR (песочница) или WS_FSROOT (тесты)
SANDBOX=no           # --root: только хранить настройки, сервер не трогать
DRY_RUN=no
ASSUME_YES=no
ALLOW_EOL=no
SYSROOT=${WS_SYSROOT:-}   # откуда читать сведения о системе (для тестов)

set_paths() {
    ETC_DIR="$PREFIX/etc/ws"
    SITES_DIR="$ETC_DIR/sites"
    LOG_DIR="$PREFIX/var/log/ws"
    LIB_DIR="$PREFIX/var/lib/ws"
    HISTORY_DIR="$PREFIX/var/backups/ws/config"
    TXN_DIR="$HISTORY_DIR/.active"
    LOCK_FILE="$PREFIX/run/ws.lock"
}
set_paths

if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_RED=$'\033[1;31m' C_GRN=$'\033[1;32m' C_YEL=$'\033[1;33m' C_DIM=$'\033[2m' C_OFF=$'\033[0m'
else
    C_RED="" C_GRN="" C_YEL="" C_DIM="" C_OFF=""
fi

say()  { printf '%s\n' "$*"; }
head_() { printf '\n%s==> %s%s\n' "$C_GRN" "$*" "$C_OFF"; }
note() { printf '%s    %s%s\n' "$C_DIM" "$*" "$C_OFF"; }
warn() { printf '%s[!] %s%s\n' "$C_YEL" "$*" "$C_OFF" >&2; }
err()  { printf '%s[ошибка] %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; }
die()  { err "$*"; exit 1; }

on_err() {
    local rc=$1 line=$2 cmd=$3
    err "непредвиденный сбой (код $rc) в ${FUNCNAME[1]:-main}, строка $line: $cmd"
    exit "$rc"
}
on_exit() {
    local rc=$?
    trap - EXIT ERR
    if declare -F cms_abort >/dev/null; then cms_abort || err "очистка после установки CMS не завершена: ws site reset"; fi
    if declare -F mail_abort >/dev/null; then mail_abort || err "очистка почтового сервера не завершена: ws doctor"; fi
    if declare -F backup_cleanup >/dev/null; then backup_cleanup || err "очистка после прерванной команды не завершена"; fi
    [[ -z ${RUN_TMP:-} ]] || rm -f -- "$RUN_TMP"
    # Незавершённое изменение отменяется при любом выходе: ошибка, Ctrl+C, die
    if [[ ${TXN_ACTIVE:-no} == yes ]]; then
        txn_rollback || err "откат не завершён, данные для него в $TXN_DIR"
    fi
    exit "$rc"
}
set_traps() {
    trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

# Выполнить действие отдельно: ошибка в нём не закрывает меню.
# Вызывать обычной командой, не в if/&&/||: иначе bash отключит set -e внутри.
LAST_RC=0
run_isolated() {
    trap - ERR
    set +e
    ( set -e; set_traps; "$@" )
    LAST_RC=$?
    set -e
    trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
}

log_event() {
    [[ $DRY_RUN == no ]] || return 0
    { mkdir -p "$LOG_DIR" && printf '%s %s %s\n' "$(printf '%(%F %T)T')" "${SUDO_USER:-${USER:-root}}" "$*" \
        >> "$LOG_DIR/ws.log"; } 2>/dev/null || warn "не удалось записать журнал $LOG_DIR/ws.log"
}

# Без лишних процессов: текст из <<CONF и файл целиком
put() { local t; IFS= read -r -d '' t || true; printf '%s' "$t"; }
read_file() { REPLY=""; IFS= read -r -d '' REPLY < "$1" || true; }

trim() { # результат в REPLY
    REPLY=$1
    REPLY=${REPLY#"${REPLY%%[![:space:]]*}"}
    REPLY=${REPLY%"${REPLY##*[![:space:]]}"}
}

has_item() { [[ ",$1," == *",$2,"* ]]; } # has_item "a,b" a

ver_ge() { # ver_ge 8.10 8.4
    local a1=${1%%.*} a2=${1#*.} b1=${2%%.*} b2=${2#*.}
    (( a1 > b1 || (a1 == b1 && a2 >= b2) ))
}
