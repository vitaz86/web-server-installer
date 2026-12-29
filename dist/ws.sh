#!/usr/bin/env bash
# Собрано build.sh из src/. Менять нужно исходники.

# ===== src/core/common.sh =====
# Общие настройки, вывод, обработка ошибок.
set -Eeuo pipefail
umask 027
export LC_ALL=C.UTF-8
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin   # после su в Debian их может не быть

WS_VERSION="0.8.0"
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

# ===== src/core/ask.sh =====
# Вопросы пользователю.

interactive() { [[ -n ${WS_INTERACTIVE:-} || -t 0 ]]; }

read_line() { # read_line "приглашение" -> REPLY
    interactive || die "нужен ответ, но терминала нет. Задайте параметры в команде и добавьте --yes"
    printf '%s' "$1" >&2
    IFS= read -r REPLY || { printf '\n' >&2; die "ввод прерван, ничего не изменено"; }
    trim "$REPLY"
}

ask_text() { # ask_text ПЕРЕМЕННАЯ "вопрос" "по умолчанию" [функция проверки]
    local var=$1 text=$2 def=$3 check=${4:-}
    while :; do
        read_line "$text${def:+ [$def]}: "
        REPLY=${REPLY:-$def}
        # Функция проверки приводит REPLY к нужному виду или сообщает об ошибке
        if [[ -z $check ]] || "$check" "$REPLY"; then break; fi
    done
    printf -v "$var" '%s' "$REPLY"
}

norm_yesno() { # -> REPLY=yes|no
    case ${1,,} in
        y|yes|д|да) REPLY=yes ;;
        n|no|н|нет) REPLY=no ;;
        *) return 1 ;;
    esac
}

ask_yesno() { # ask_yesno ПЕРЕМЕННАЯ "вопрос" yes|no
    local var=$1 text=$2 def=$3 hint="Д/н"
    [[ $def == yes ]] || hint="д/Н"
    while :; do
        read_line "$text [$hint]: "
        if norm_yesno "${REPLY:-$def}"; then break; fi
        warn "ответьте «да» или «нет»"
    done
    printf -v "$var" '%s' "$REPLY"
}

choose() { # choose ПЕРЕМЕННАЯ "заголовок" "значение по умолчанию" "значение|подпись"...
    local var=$1 title=$2 def=$3 i defn=""; shift 3
    local -a items=("$@")
    printf '\n%s\n' "$title" >&2
    for i in "${!items[@]}"; do
        [[ ${items[i]%%|*} == "$def" ]] && defn=$((i + 1))
        printf '  %2d) %s\n' $((i + 1)) "${items[i]#*|}" >&2
    done
    while :; do
        read_line "Номер${defn:+ [$defn]}: "
        REPLY=${REPLY:-$defn}
        if [[ $REPLY =~ ^[0-9]{1,3}$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= ${#items[@]} )); then break; fi
        warn "введите номер от 1 до ${#items[@]}"
    done
    printf -v "$var" '%s' "${items[10#$REPLY - 1]%%|*}"
}

confirm() { # подтверждение изменений
    [[ $ASSUME_YES == no ]] || return 0
    interactive || die "нужно подтверждение: добавьте --yes"
    local ok
    ask_yesno ok "$1" yes
    [[ $ok == yes ]] || { say "Отменено, ничего не изменено."; exit 0; }
}

# ===== src/core/txn.sh =====
# Изменение файлов с откатом.
#
# Перед каждым изменением старый файл копируется в $TXN_DIR и записывается в журнал.
# Фиксация - одно переименование каталога в историю. Если процесс убит посередине,
# каталог .active остаётся, и следующий запуск возвращает файлы.

TXN_ACTIVE=no
TXN_N=0
TXN_SERVICES=""     # службы, уже получившие новые настройки
TXN_UNDO_HOOK=""    # что сделать после возврата файлов
HISTORY_KEEP=50

take_lock() {
    [[ $DRY_RUN == no ]] || return 0
    [[ -z ${LOCK_FD:-} ]] || return 0
    mkdir -p "${LOCK_FILE%/*}"
    exec {LOCK_FD}>"$LOCK_FILE"
    flock -w "${WS_LOCK_WAIT:-10}" "$LOCK_FD" || die "другая копия ws сейчас меняет настройки, повторите позже"
    txn_recover
}

txn_recover() { # вызывать только под блокировкой
    [[ -d $TXN_DIR ]] || return 0
    warn "прошлый запуск был прерван, возвращаю файлы в исходное состояние"
    txn_undo_dir "$TXN_DIR"
    txn_drop
    log_event "восстановление после прерванного изменения"
}

txn_begin() { # txn_begin "описание"
    [[ $TXN_ACTIVE == no ]] || die "внутренняя ошибка: вложенное изменение"
    [[ -n ${LOCK_FD:-} ]] || die "внутренняя ошибка: нет блокировки"
    mkdir -p "$HISTORY_DIR"
    mkdir "$TXN_DIR"
    TXN_ACTIVE=yes TXN_N=0
    printf '%s\n' "$1" > "$TXN_DIR/message"
    : > "$TXN_DIR/journal"
}

txn_save_old() { # копия и запись в журнал до изменения
    local path=$1
    [[ $TXN_ACTIVE == yes ]] || die "внутренняя ошибка: изменение файла вне транзакции"
    [[ ! -L $path ]] || die "$path - символическая ссылка, не изменяю"
    TXN_N=$((TXN_N + 1))
    if [[ -e $path ]]; then
        [[ -f $path ]] || die "$path - не обычный файл, не изменяю"
        cp -p -- "$path" "$TXN_DIR/$TXN_N"
        printf 'old %d %s\n' "$TXN_N" "$path" >> "$TXN_DIR/journal"
    else
        printf 'new %d %s\n' "$TXN_N" "$path" >> "$TXN_DIR/journal"
    fi
}

txn_write() { # txn_write ФАЙЛ РЕЖИМ СОДЕРЖИМОЕ; одинаковые файлы не трогает
    local path=$1 mode=$2 content=$3 tmp
    if [[ -f $path && ! -L $path && $(stat -c %a -- "$path") == "$mode" ]] \
        && read_file "$path" && [[ $REPLY == "$content"$'\n' ]]; then
        return 0
    fi
    txn_save_old "$path"
    mkdir -p "${path%/*}"
    tmp=$(mktemp "${path%/*}/.ws.XXXXXX")
    printf '%s\n' "$content" > "$tmp"
    chmod "$mode" "$tmp"
    mv -f -- "$tmp" "$path"
}

txn_remove() {
    [[ -e $1 ]] || return 0
    txn_save_old "$1"
    rm -f -- "$1"
}

txn_remove_link() { # убрать символическую ссылку
    [[ -L $1 ]] || return 0
    [[ $TXN_ACTIVE == yes ]] || die "внутренняя ошибка: изменение файла вне транзакции"
    TXN_N=$((TXN_N + 1))
    readlink -- "$1" > "$TXN_DIR/$TXN_N"
    printf 'link %d %s\n' "$TXN_N" "$1" >> "$TXN_DIR/journal"
    rm -f -- "$1"
}

txn_drop() { # сначала переименовать: оборванное удаление не должно выглядеть как прерванное изменение
    local trash=$HISTORY_DIR/.trash.$$
    mv -T -- "$TXN_DIR" "$trash"
    rm -rf -- "$trash"
}

txn_discard() { # зафиксировать без записи в историю
    TXN_ACTIVE=no
    txn_drop
}

txn_undo_dir() { # вернуть файлы по журналу, в обратном порядке
    local dir=$1 kind n path i tmp
    local -a lines=()
    [[ -f $dir/journal ]] || return 0
    mapfile -t lines < "$dir/journal"
    for (( i = ${#lines[@]} - 1; i >= 0; i-- )); do
        read -r kind n path <<<"${lines[i]}"
        case $kind in
            old) tmp=$(mktemp "${path%/*}/.ws.XXXXXX") && cp -p -- "$dir/$n" "$tmp" && mv -f -- "$tmp" "$path" || return 1 ;;
            link) ln -sfn -- "$(cat -- "$dir/$n")" "$path" || return 1 ;;
            new) rm -f -- "$path" || return 1 ;;
        esac
    done
}

txn_rollback() {
    TXN_ACTIVE=no
    warn "изменение не завершено, возвращаю прежние файлы"
    txn_undo_dir "$TXN_DIR" || return 1
    txn_drop
    [[ -z $TXN_UNDO_HOOK ]] || "$TXN_UNDO_HOOK"
}

txn_commit() {
    if (( TXN_N == 0 )); then
        txn_discard
        return 0
    fi
    local id base k=0
    printf -v base '%(%Y%m%d-%H%M%S)T'
    id=$base-00
    while [[ -e $HISTORY_DIR/$id ]]; do k=$((k + 1)); printf -v id '%s-%02d' "$base" "$k"; done
    mv -T -- "$TXN_DIR" "$HISTORY_DIR/$id"
    TXN_ACTIVE=no
    log_event "$(head -1 "$HISTORY_DIR/$id/message") [$id]"
    history_ids
    while (( ${#HISTORY[@]} > HISTORY_KEEP )); do
        rm -rf -- "${HISTORY_DIR:?}/${HISTORY[0]}"
        HISTORY=("${HISTORY[@]:1}")
    done
}

history_ids() { # -> HISTORY, от старых к новым
    local d
    HISTORY=()
    for d in "$HISTORY_DIR"/[0-9]*-[0-9]*-[0-9]*; do
        [[ -d $d ]] && HISTORY+=("${d##*/}")
    done
    return 0
}

# ===== src/core/validate.sh =====
# Проверка и приведение значений. Результат в REPLY; при ошибке - сообщение и код 1.

norm_domain() {
    local d=$1 label
    d=${d#http://}; d=${d#https://}; d=${d%%/*}; d=${d%.}
    # Кириллица и другие не-ASCII символы; остальное проверяется ниже по частям
    if [[ $d == *[^[:ascii:]]* ]]; then
        to_punycode "$d" || return 1
        d=$REPLY
    fi
    d=${d,,}
    if (( ${#d} > 253 )) || [[ $d != *.* || $d == .* || $d == *..* ]]; then
        err "недопустимый домен: $1"; return 1
    fi
    local -a labels
    IFS=. read -ra labels <<<"$d"
    for label in "${labels[@]}"; do
        [[ $label =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || { err "недопустимый домен: $1"; return 1; }
    done
    [[ ${labels[-1]} =~ [a-z] ]] || { err "нужен домен, а не IP-адрес: $1"; return 1; }
    [[ $d != www.* ]] || { err "укажите домен без www: ${d#www.} (www включается отдельно)"; return 1; }
    REPLY=$d
}

to_punycode() {
    local out=""
    if command -v idn2 >/dev/null; then
        out=$(idn2 -- "$1" 2>/dev/null) || out=""
    elif command -v python3 >/dev/null; then
        out=$(python3 -c 'import sys; print(sys.argv[1].encode("idna").decode())' "$1" 2>/dev/null) || out=""
    else
        err "для кириллического домена нужен пакет idn2 (apt install idn2) или запись вида xn--..."
        return 1
    fi
    [[ -n $out ]] || { err "недопустимый домен: $1"; return 1; }
    REPLY=$out
}

norm_email() {
    [[ -z $1 || $1 == none ]] && { REPLY=none; return 0; }
    [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || { err "недопустимый e-mail: $1"; return 1; }
    REPLY=$1
}

norm_list() { # "8.5, 8.4,8.5" -> "8.4,8.5"; пустой список -> none
    local -a parts=()
    local p
    local -A seen=()
    IFS=, read -ra parts <<<"$1"
    for p in "${parts[@]}"; do
        trim "$p"
        [[ -z $REPLY || $REPLY == none ]] || seen[$REPLY]=1
    done
    if (( ${#seen[@]} == 0 )); then REPLY=none; return 0; fi
    REPLY=$(printf '%s\n' "${!seen[@]}" | sort -V | paste -sd,)
}

make_user_name() { # make_user_name ДОМЕН [hash] -> имя пользователя Linux и БД, до 32 символов
    local slug=ws_${1//[.-]/_}
    if [[ ${2:-} == hash ]] || (( ${#slug} > 32 )); then
        local h
        h=$(printf '%s' "$1" | sha256sum)
        slug=${slug:0:23}_${h:0:8}
    fi
    REPLY=$slug
}

# ===== src/core/catalog.sh =====
# Справочник: версии, сроки поддержки, профили CMS.

WEB_SERVERS="nginx,apache,caddy"
DB_ENGINES="mariadb,mysql,postgresql"
declare -A LABEL=(
    [nginx]=Nginx [apache]=Apache [caddy]=Caddy
    [mariadb]=MariaDB [mysql]=MySQL [postgresql]=PostgreSQL [none]=нет
)

# Дата окончания исправлений безопасности (проверено 29.12.2026)
declare -A PHP_EOL_DATE=(
    [7.4]=2022-11-28 [8.0]=2023-11-26 [8.1]=2025-12-31 [8.2]=2026-12-31
    [8.3]=2027-12-31 [8.4]=2028-12-31 [8.5]=2029-12-31 [8.6]=2030-12-31
)
PHP_VERSIONS="7.4 8.0 8.1 8.2 8.3 8.4 8.5 8.6"
PHP_DEFAULT=8.4
declare -A NODE_EOL_DATE=([22]=2027-04-30 [24]=2028-04-30 [26]=2029-04-30)
NODE_VERSIONS="22 24 26"
NODE_DEFAULT=24

SUPPORTED_OS="ubuntu:24.04 ubuntu:26.04 debian:13"

is_eol() { [[ ${WS_TODAY:-$(date +%F)} > $1 ]]; } # is_eol ГГГГ-ММ-ДД

declare -a PROFILES=()
declare -A PROFILE=()
# profile ИМЯ ключ=значение...
#   label       название
#   runtime     php | node | static
#   php_min     ниже нельзя
#   php_tested  выше - предупреждение
#   php         рекомендуемая версия
#   db          допустимые СУБД
#   cli         yes, если CMS можно установить из консоли
#   rules       правила веб-сервера: функция nginx_rules_<имя> и web_rules; без них сайт нельзя применить
#   config      файл, который появляется после установки CMS
#   admin       путь к странице входа
#   installer   каталог веб-установщика, его нужно удалить перед открытием сайта
#   setup       имя функций установки, если оно отличается от rules
#   memory      memory_limit в мегабайтах, обычно 256
#   pg_min      минимальная версия PostgreSQL
#   note        предупреждение при выборе
profile() {
    local id=$1 kv; shift
    PROFILES+=("$id")
    for kv in "$@"; do PROFILE[$id/${kv%%=*}]=${kv#*=}; done
}

# Правила Apache и Caddy (у Nginx свои функции nginx_rules_*). web_rules ИМЯ ключ=значение...
#   front   откуда|куда через пробел: адреса без файла; «куда» на «=» получает адрес параметром,
#           $1 в «куда» - часть адреса из скобок
#   deny    запрещённые адреса, регулярные выражения через пробел, без учёта регистра
#   allow   исключение из запретов
declare -A RULE=()
web_rules() { local id=$1 kv; shift; for kv in "$@"; do RULE[$id/${kv%%=*}]=${kv#*=}; done; }
# Исполняемые файлы кроме .php сервер отдал бы текстом
COMMON_DENY='\.(sql|sql\.gz|sql\.zip|bak|old|orig|save|swp|log)$ \.(phtml|phar|pht)(/|$)'

profile_exists() { [[ -n ${PROFILE[$1/label]:-} ]]; }

profile_php_ok() { # profile_php_ok ПРОФИЛЬ ВЕРСИЯ
    local min=${PROFILE[$1/php_min]:-}
    [[ -z $min ]] || ver_ge "$2" "$min"
}

# ===== src/core/system.sh =====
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

# ===== src/core/state.sh =====
# Состояние: что должно быть на сервере.
#
# Все команды работают одинаково: загрузить -> изменить в памяти -> проверить целиком ->
# показать разницу -> сохранить одной транзакцией. Файлы читаются как данные, не через source.

SRV_KEYS="web db php node email backup firewall fail2ban swap"
SITE_KEYS="profile user php node port start db db_name www ssl sftp locked install_cms cms_title cms_user cms_email cms_lang enabled"

declare -A SRV=() SITE=() SITES=()
declare -A ORIG_SRV=() ORIG_SITE=() ORIG_SITES=()
declare -A TOUCHED=()    # сайты, изменённые этой командой
declare -A EXPLICIT=()   # ключи, заданные явно: домен/ключ
STATE_SUM=""

state_exists() { [[ -f $ETC_DIR/server.conf ]]; }

state_sum() {
    { cat "$ETC_DIR/server.conf" "$SITES_DIR"/*.conf 2>/dev/null || true; } | sha256sum
}

state_load() {
    local f
    SRV=() SITE=() SITES=() TOUCHED=() EXPLICIT=()
    if [[ -d $ETC_DIR && ! -r $ETC_DIR ]]; then die "нет доступа к $ETC_DIR, запустите через sudo"; fi
    STATE_SUM=$(state_sum)
    if state_exists; then config_parse "$ETC_DIR/server.conf" server; fi
    for f in "$SITES_DIR"/*.conf; do
        [[ -f $f ]] || continue
        config_parse "$f" site
        f=${f##*/}
        [[ -n ${SITES[${f%.conf}]:-} ]] || die "$SITES_DIR/$f: имя файла не совпадает с доменом внутри"
    done
    for f in "${!SITES[@]}"; do site_new_keys "$f"; done
    TOUCHED=() EXPLICIT=()
    copy_map SRV ORIG_SRV; copy_map SITE ORIG_SITE; copy_map SITES ORIG_SITES
    server_defaults
}

site_new_keys() { # параметры, которых не было в ранних версиях
    local d=$1
    local k
    SITE[$d/sftp]=${SITE[$d/sftp]:-no}
    for k in port start; do SITE[$d/$k]=${SITE[$d/$k]:-none}; done
    if [[ ${PROFILE[${SITE[$d/profile]:-}/runtime]:-} == node ]]; then
        [[ ${SITE[$d/start]} != none ]] || SITE[$d/start]=npm
        if [[ ${SITE[$d/port]} == none ]]; then free_port "$d"; SITE[$d/port]=$REPLY; fi
    fi
    for k in cms_title cms_user cms_email cms_lang; do SITE[$d/$k]=${SITE[$d/$k]:-none}; done
    if [[ -z ${SITE[$d/locked]:-} ]]; then
        # Незаконченный сайт на PHP закрыт: иначе веб-установщик CMS пройдёт посторонний
        SITE[$d/locked]=no
        # Если CMS ставит ws, установщик наружу не попадает
        if [[ ${PROFILE[${SITE[$d/profile]:-}/runtime]:-} == php && ${SITE[$d/install_cms]:-no} != yes ]]; then SITE[$d/locked]=yes; fi
    fi
}

free_port() { # первый порт, не занятый другими приложениями и программами -> REPLY
    local p
    for (( p = 3001; p < 4000; p++ )); do
        if name_taken "$1" port "$p"; then continue; fi
        if [[ $SANDBOX == no ]]; then
            port_holder "$p"
            [[ -z $REPLY ]] || continue
        fi
        REPLY=$p; return 0
    done
    die "нет свободного порта от 3001 до 3999"
}

copy_map() {
    local -n from=$1 to=$2
    local k
    to=()
    for k in "${!from[@]}"; do to[$k]=${from[$k]}; done
}

config_parse() { # config_parse ФАЙЛ server|site|any
    local file=$1 kind=$2 line n=0 section="" domain="" key value
    local -A seen=()
    [[ -f $file && -r $file ]] || die "не могу прочитать файл: $file"
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        (( n > 1 )) || line=${line#$'\xEF\xBB\xBF'}   # BOM из Блокнота Windows
        line=${line%$'\r'}
        trim "$line"; line=$REPLY
        [[ -n $line && $line != "#"* ]] || continue
        [[ $line != *[[:cntrl:]]* ]] || die "$file:$n: управляющие символы в строке"
        if [[ $line == "["* ]]; then
            if [[ $line == "[server]" && $kind != site ]]; then
                section=server
            elif [[ $line =~ ^\[site[[:space:]]+([^]]+)\]$ && $kind != server ]]; then
                section=site
                norm_domain "${BASH_REMATCH[1]}" || die "$file:$n: ошибка в имени сайта"
                domain=$REPLY
                SITES[$domain]=1 TOUCHED[$domain]=1
            else
                die "$file:$n: неизвестный раздел: $line"
            fi
            [[ -z ${seen[$section/$domain]:-} ]] || die "$file:$n: раздел повторяется: $line"
            seen[$section/$domain]=1
            continue
        fi
        [[ -n $section ]] || die "$file:$n: строка вне раздела [server] или [site ...]"
        [[ $line =~ ^([a-z][a-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]] || die "$file:$n: ожидается «ключ = значение»: $line"
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        [[ -n $value ]] || die "$file:$n: пустое значение: $key (для отсутствия укажите none)"
        if [[ $section == server ]]; then
            [[ " $SRV_KEYS " == *" $key "* ]] || die "$file:$n: неизвестный параметр сервера: $key"
            [[ -z ${seen[server//$key]:-} ]] || die "$file:$n: параметр повторяется: $key"
            seen[server//$key]=1
            SRV[$key]=$value
        else
            [[ " $SITE_KEYS " == *" $key "* ]] || die "$file:$n: неизвестный параметр сайта: $key"
            [[ -z ${seen[site/$domain/$key]:-} ]] || die "$file:$n: параметр повторяется: $key"
            seen[site/$domain/$key]=1
            SITE[$domain/$key]=$value EXPLICIT[$domain/$key]=1
        fi
    done < "$file"
}

server_defaults() {
    SRV[web]=${SRV[web]:-nginx}
    local k
    for k in db php node email backup firewall fail2ban swap; do SRV[$k]=${SRV[$k]:-none}; done
}

sorted_sites() { # -> SITE_LIST
    SITE_LIST=()
    if (( ${#SITES[@]} > 0 )); then mapfile -t SITE_LIST < <(printf '%s\n' "${!SITES[@]}" | sort); fi
}

# --- приведение значений ---

server_normalize() {
    local k
    server_defaults
    SRV[web]=${SRV[web],,} SRV[firewall]=${SRV[firewall],,} SRV[fail2ban]=${SRV[fail2ban],,}
    if [[ ${SRV[swap],,} == @(auto|none) ]]; then SRV[swap]=${SRV[swap],,}; else SRV[swap]=${SRV[swap]^^}; fi
    for k in db php node; do norm_list "${SRV[$k],,}"; SRV[$k]=$REPLY; done
    norm_email "${SRV[email]}" || die "исправьте e-mail"
    SRV[email]=$REPLY
}

site_drop_implicit() { # при смене профиля забыть то, что пользователь не задавал сам
    local d=$1 k
    [[ -n ${ORIG_SITE[$d/profile]:-} && ${ORIG_SITE[$d/profile]} != "${SITE[$d/profile]:-}" ]] || return 0
    local p=${SITE[$d/profile]} rt
    rt=${PROFILE[$p/runtime]:-}
    for k in php node; do
        [[ -z ${EXPLICIT[$d/$k]:-} ]] || continue
        if [[ $rt != "$k" ]] || { [[ $k == php && ${SITE[$d/php]} != none ]] && ! profile_php_ok "$p" "${SITE[$d/php]}"; } \
            || [[ ${SITE[$d/$k]} == none ]]; then
            unset "SITE[$d/$k]"
        fi
    done
    if [[ -z ${EXPLICIT[$d/install_cms]:-} && ${PROFILE[$p/cli]:-} != yes ]]; then SITE[$d/install_cms]=no; fi
}

pick_php() { # версия PHP для профиля: из уже выбранных на сервере, иначе рекомендуемая -> REPLY
    local p=$1 rec v tested
    rec=${PROFILE[$p/php]:-}; tested=${PROFILE[$p/php_tested]:-}
    REPLY=${rec:-$PHP_DEFAULT}
    if has_item "${SRV[php]}" "$REPLY"; then return 0; fi
    for v in ${SRV[php]//,/ }; do
        [[ $v != none && -n $tested && -n ${PHP_EOL_DATE[$v]:-} ]] || continue
        if profile_php_ok "$p" "$v" && ver_ge "$tested" "$v" && ! is_eol "${PHP_EOL_DATE[$v]}"; then REPLY=$v; fi
    done
}

site_normalize() {
    local d=$1 k p rt
    p=${SITE[$d/profile]:-}
    [[ -n $p ]] || die "$d: не указан тип сайта (profile). Список: ws profiles"
    profile_exists "$p" || die "$d: неизвестный тип сайта: $p. Список: ws profiles"
    site_drop_implicit "$d"
    rt=${PROFILE[$p/runtime]:-}
    if [[ -z ${SITE[$d/php]:-} ]]; then
        REPLY=none
        if [[ $rt == php ]]; then pick_php "$p"; fi
        SITE[$d/php]=$REPLY
    fi
    if [[ -z ${SITE[$d/node]:-} ]]; then
        REPLY=none
        if [[ $rt == node ]]; then
            REPLY=$NODE_DEFAULT
            if [[ ${SRV[node]} != none ]]; then REPLY=${SRV[node]##*,}; fi
        fi
        SITE[$d/node]=$REPLY
    fi
    if [[ $rt != node ]]; then
        for k in port start; do
            if [[ -n ${EXPLICIT[$d/$k]:-} && ${SITE[$d/$k]} != none ]]; then die "$d: «${PROFILE[$p/label]:-}» не использует $k"; fi
            SITE[$d/$k]=none
        done
    fi
    SITE[$d/db]=${SITE[$d/db]:-none}
    if [[ -z ${SITE[$d/www]:-} ]]; then
        # Для поддоменов www обычно не нужен
        SITE[$d/www]=no
        if [[ $d != *.*.* ]]; then SITE[$d/www]=yes; fi
    fi
    SITE[$d/install_cms]=${SITE[$d/install_cms]:-no}
    norm_yesno "${SITE[$d/install_cms]}" || die "$d: install_cms: только yes или no"
    SITE[$d/install_cms]=$REPLY
    SITE[$d/ssl]=${SITE[$d/ssl]:-no}
    site_new_keys "$d"
    SITE[$d/enabled]=${SITE[$d/enabled]:-yes}
    if [[ ${SITE[$d/install_cms]} == yes ]]; then
        # Значения для установщика CMS
        [[ ${SITE[$d/cms_title]} != none ]] || SITE[$d/cms_title]=$d
        [[ ${SITE[$d/cms_user]} != none ]] || SITE[$d/cms_user]=siteadmin
        if [[ ${SITE[$d/cms_email]} == none ]]; then
            SITE[$d/cms_email]=${SRV[email]}
            [[ ${SRV[email]} != none ]] || SITE[$d/cms_email]=admin@$d
        fi
        [[ ${SITE[$d/cms_lang]} != none ]] || SITE[$d/cms_lang]=ru
    fi
    for k in www ssl sftp locked install_cms enabled; do
        norm_yesno "${SITE[$d/$k]}" || die "$d: $k: только yes или no"
        SITE[$d/$k]=$REPLY
    done
    if [[ -z ${SITE[$d/user]:-} ]]; then
        make_user_name "$d"
        if name_taken "$d" user "$REPLY" || name_taken "$d" db_name "$REPLY"; then make_user_name "$d" hash; fi
        SITE[$d/user]=$REPLY
    fi
    if [[ ${SITE[$d/db]} == none ]]; then
        # Имя базы без базы: заданное явно - ошибка, оставшееся от прежних настроек - убрать
        if [[ -n ${EXPLICIT[$d/db_name]:-} && ${SITE[$d/db_name]} != none ]]; then
            die "$d: указано имя базы, но не выбрана СУБД (db)"
        fi
        SITE[$d/db_name]=none
    elif [[ -z ${SITE[$d/db_name]:-} || ${SITE[$d/db_name]} == none ]]; then
        SITE[$d/db_name]=${SITE[$d/user]}
    fi
}

name_taken() { # name_taken ДОМЕН ключ значение: занято ли другим сайтом
    local s
    for s in "${!SITES[@]}"; do
        if [[ $s != "$1" && ${SITE[$s/$2]:-} == "$3" ]]; then return 0; fi
    done
    return 1
}

server_add_item() { # server_add_item ключ значение
    [[ $2 != none ]] || return 0
    has_item "${SRV[$1]}" "$2" && return 0
    norm_list "${SRV[$1]},$2"
    SRV[$1]=$REPLY
}

# --- проверка всего состояния ---

ERRORS=()
bad() { ERRORS+=("$1"); }

validate_all() {
    local d k v p rt s
    ERRORS=()
    has_item "$WEB_SERVERS,none" "${SRV[web]}" || bad "неизвестный веб-сервер: ${SRV[web]} (есть: $WEB_SERVERS)"
    for v in ${SRV[db]//,/ }; do
        has_item "$DB_ENGINES,none" "$v" || bad "неизвестная СУБД: $v (есть: $DB_ENGINES)"
    done
    if has_item "${SRV[db]}" mariadb && has_item "${SRV[db]}" mysql; then
        bad "MariaDB и MySQL нельзя поставить вместе: у них общие каталоги и порт"
    fi
    [[ ${SRV[firewall]} == none || ${SRV[firewall]} == ufw ]] || bad "файрвол (firewall): ufw или none"
    [[ ${SRV[fail2ban]} == @(none|ssh|all) ]] || bad "защита от подбора паролей (fail2ban): ssh, all или none"
    if [[ ${SRV[swap]} != @(none|auto) ]]; then
        if ! swap_size_mb "${SRV[swap]}" || (( REPLY < 256 || REPLY > 65536 )); then bad "подкачка (swap): auto, none или размер от 256M до 64G, например 2G"; fi
    fi
    [[ ${SRV[backup]} == none || ( ${SRV[backup]} =~ ^[1-9][0-9]{0,2}$ && ${SRV[backup]} -le 365 ) ]] || bad "ночные копии (backup): сколько хранить, от 1 до 365, или none"
    for v in ${SRV[php]//,/ }; do check_version PHP "$v" "${ORIG_SRV[php]:-none}"; done
    for v in ${SRV[node]//,/ }; do check_version Node.js "$v" "${ORIG_SRV[node]:-none}"; done

    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        p=${SITE[$d/profile]:-}
        if ! profile_exists "$p"; then bad "$d: неизвестный тип сайта: ${p:-не указан}"; continue; fi
        for k in $SITE_KEYS; do
            [[ -n ${SITE[$d/$k]:-} ]] || { bad "$d: не задан параметр $k"; continue 2; }
        done
        rt=${PROFILE[$p/runtime]:-}
        for k in php node; do
            v=${SITE[$d/$k]}
            if [[ $rt == "$k" ]]; then
                if [[ $v == none ]]; then bad "$d: для «${PROFILE[$p/label]:-}» нужно указать версию $k"
                elif ! has_item "${SRV[$k]}" "$v"; then bad "$d: сайт использует $k $v, но на сервере выбрано: ${SRV[$k]}"
                fi
            elif [[ $v != none ]]; then bad "$d: «${PROFILE[$p/label]:-}» не использует $k, укажите none"
            fi
        done
        if [[ $rt == php && ${SITE[$d/php]} =~ ^[0-9]+\.[0-9]+$ ]] && ! profile_php_ok "$p" "${SITE[$d/php]}"; then
            bad "$d: ${PROFILE[$p/label]:-} требует PHP от ${PROFILE[$p/php_min]:-}, выбрана ${SITE[$d/php]}"
        fi
        if [[ $rt == node ]]; then
            [[ ${SITE[$d/port]} =~ ^[1-9][0-9]{3,4}$ ]] && (( SITE[$d/port] >= 1024 && SITE[$d/port] <= 32767 )) \
                || bad "$d: порт приложения: от 1024 до 32767"
            v=${SITE[$d/start]}
            [[ $v =~ ^npm(:[A-Za-z0-9_:-]+)?$ || ( $v =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*\.(js|mjs|cjs|ts)$ && $v != *..* ) ]] \
                || bad "$d: запуск (start): npm, npm:команда или файл внутри public, например server.js"
        fi
        v=${SITE[$d/db]}
        if [[ $v != none ]]; then
            if ! has_item "$DB_ENGINES" "$v"; then bad "$d: неизвестная СУБД: $v"
            elif ! has_item "${PROFILE[$p/db]:-}" "$v"; then
                bad "$d: ${PROFILE[$p/label]:-} не работает с ${LABEL[$v]} (подходит: ${PROFILE[$p/db]:-база не нужна})"
            elif ! has_item "${SRV[db]}" "$v"; then bad "$d: сайт использует ${LABEL[$v]}, но на сервере выбрано: ${SRV[db]}"
            fi
            [[ ${SITE[$d/db_name]} =~ ^[a-z][a-z0-9_]{0,31}$ ]] \
                || bad "$d: имя базы: латинские строчные буквы, цифры и _, до 32 символов"
        fi
        if [[ ${SITE[$d/install_cms]} == yes ]]; then
            if [[ ${PROFILE[$p/cli]:-} != yes ]]; then bad "$d: автоматическая установка «${PROFILE[$p/label]:-}» не поддерживается"
            elif [[ $v == none ]]; then bad "$d: для установки CMS нужна база данных (db)"
            fi
            [[ ${SITE[$d/cms_user]} =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{2,19}$ ]] || bad "$d: логин администратора: 3-20 латинских букв, цифр и знаков _.-"
            norm_email "${SITE[$d/cms_email]}" && [[ $REPLY != none ]] || bad "$d: нужен e-mail администратора"
            (( ${#SITE[$d/cms_title]} <= 100 )) || bad "$d: название сайта длиннее 100 символов"
            [[ ${SITE[$d/cms_lang]} == ru || ${SITE[$d/cms_lang]} == en ]] || bad "$d: язык CMS: ru или en"
        fi
        for k in www ssl sftp locked install_cms enabled; do
            [[ ${SITE[$d/$k]} == yes || ${SITE[$d/$k]} == no ]] || bad "$d: $k: только yes или no"
        done
        if [[ ! ${SITE[$d/user]} =~ ^ws_[a-z0-9_]{1,29}$ ]]; then bad "$d: недопустимое имя пользователя: ${SITE[$d/user]}"
        elif [[ -n ${ORIG_SITE[$d/user]:-} && ${ORIG_SITE[$d/user]} != "${SITE[$d/user]}" ]]; then
            bad "$d: пользователя существующего сайта менять нельзя"
        fi
        if [[ ${SRV[web]} == none && ${SITE[$d/enabled]} == yes ]]; then bad "$d: для сайта нужен веб-сервер"; fi
        for s in "${SITE_LIST[@]}"; do
            [[ $s > $d ]] || continue
            [[ ${SITE[$d/port]} == none || ${SITE[$s/port]:-} != "${SITE[$d/port]}" ]] || bad "$d и $s: одинаковый порт ${SITE[$d/port]}"
            [[ ${SITE[$s/user]:-} != "${SITE[$d/user]}" ]] || bad "$d и $s: одинаковый пользователь ${SITE[$d/user]}"
            if [[ $v != none && ${SITE[$s/db]:-} == "$v" && ${SITE[$s/db_name]:-} == "${SITE[$d/db_name]}" ]]; then
                bad "$d и $s: одна и та же база ${SITE[$d/db_name]}"
            fi
        done
    done
    (( ${#ERRORS[@]} > 0 )) || return 0
    for v in "${ERRORS[@]}"; do err "$v"; done
    die "настройки не сохранены"
}

check_version() { # check_version PHP|Node.js ВЕРСИЯ "прежние версии"
    local date
    [[ $2 != none ]] || return 0
    if [[ $1 == PHP ]]; then date=${PHP_EOL_DATE[$2]:-}; else date=${NODE_EOL_DATE[$2]:-}; fi
    if [[ -z $date ]]; then
        if [[ $1 == PHP ]]; then bad "неизвестная версия PHP: $2 (есть: $PHP_VERSIONS)"
        else bad "неизвестная версия Node.js: $2 (есть: $NODE_VERSIONS)"; fi
    elif is_eol "$date"; then
        # Уже используемая версия не должна блокировать остальные настройки
        if has_item "$3" "$2" || [[ $ALLOW_EOL == yes ]]; then warn "$1 $2 больше не получает исправлений безопасности (с $date)"
        else bad "$1 $2 больше не получает исправлений безопасности (с $date). Если нужна именно она: --allow-eol"; fi
    fi
}

site_warnings() {
    local d=$1 p t n v=${SITE[$1/php]}
    p=${SITE[$d/profile]}
    t=${PROFILE[$p/php_tested]:-}; n=${PROFILE[$p/note]:-}
    if [[ $v != none && -n $t ]] && ! ver_ge "$t" "$v"; then
        warn "$d: работа ${PROFILE[$p/label]:-} на PHP $v не подтверждена, проверено до $t"
    fi
    [[ -z $n ]] || warn "$d: $n"
    if [[ ${PROFILE[$p/runtime]:-} == php && ${SRV[web]} != apache && ${SRV[web]} != none ]]; then
        note "$d: ${LABEL[${SRV[web]}]} не читает .htaccess, правила для CMS задаёт ws"
    fi
}

# --- разница и сохранение ---

CHANGES=()
state_diff() { # -> CHANGES
    local k d a b s
    CHANGES=()
    for k in $SRV_KEYS; do
        a=${ORIG_SRV[$k]:-} b=${SRV[$k]}
        if [[ -z $a ]]; then [[ $b == none ]] || CHANGES+=("  + сервер: $k = $b")
        elif [[ $a != "$b" ]]; then CHANGES+=("  ~ сервер: $k: $a -> $b"); fi
    done
    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        if [[ -z ${ORIG_SITES[$d]:-} ]]; then
            s=""
            for k in $SITE_KEYS; do [[ ${SITE[$d/$k]} == none ]] || s+=" $k=${SITE[$d/$k]}"; done
            CHANGES+=("  + сайт $d:$s")
            continue
        fi
        for k in $SITE_KEYS; do
            a=${ORIG_SITE[$d/$k]:-} b=${SITE[$d/$k]}
            [[ $a == "$b" ]] || CHANGES+=("  ~ сайт $d: $k: ${a:-не задано} -> $b")
        done
    done
    for d in "${!ORIG_SITES[@]}"; do
        [[ -n ${SITES[$d]:-} ]] || CHANGES+=("  - сайт $d")
    done
}

render_server() {
    local k
    printf '[server]'
    for k in $SRV_KEYS; do printf '\n%s = %s' "$k" "${SRV[$k]}"; done
}
render_site() {
    local k
    printf '[site %s]' "$1"
    for k in $SITE_KEYS; do printf '\n%s = %s' "$k" "${SITE[$1/$k]}"; done
}

state_finish() { # state_finish "описание": проверить, показать, спросить, сохранить
    local msg=$1 d k
    server_normalize
    for d in "${!TOUCHED[@]}"; do
        [[ -n ${SITES[$d]:-} ]] || continue
        site_normalize "$d"
        # Нужные сайту компоненты добавляются на сервер сами, если они известны
        for k in php node db; do server_add_item "$k" "${SITE[$d/$k]}"; done
    done
    validate_all
    state_diff
    if (( ${#CHANGES[@]} == 0 )); then
        if [[ $SANDBOX == no && $DRY_RUN == no && -e $LIB_DIR/pending ]]; then
            say "Настройки те же, но прошлое применение не завершилось. Продолжаю."
            cmd_deploy
        else say "Изменений нет."; fi
        return 0
    fi
    head_ "Изменения"
    printf '%s\n' "${CHANGES[@]}"
    for d in "${!TOUCHED[@]}"; do [[ -z ${SITES[$d]:-} ]] || site_warnings "$d"; done
    if [[ $SANDBOX == no ]]; then
        [[ $DRY_RUN == yes ]] || require_ready
        deploy_check
        deploy_plan
    fi
    if [[ $DRY_RUN == yes ]]; then
        if [[ $SANDBOX == no ]]; then deploy_files_plan; fi
        say "Пробный запуск: ничего не записано."
        return 0
    fi
    if [[ $SANDBOX == yes ]]; then confirm "Сохранить?"; else confirm "Сохранить и применить?"; fi
    state_save "$msg"
    say "${C_GRN}Настройки сохранены.${C_OFF} Отменить: ws rollback"
    if [[ $SANDBOX == yes ]]; then note "Песочница: на сервере ничего не установлено."; else deploy; fi
}

state_save() {
    local d header="# Создано ws. Менять лучше командой ws."
    take_lock
    [[ $(state_sum) == "$STATE_SUM" ]] || die "настройки только что изменил другой процесс, повторите команду"
    txn_begin "$1"
    txn_write "$ETC_DIR/server.conf" 640 "$header"$'\n'"$(render_server)"
    for d in "${!SITES[@]}"; do txn_write "$SITES_DIR/$d.conf" 640 "$header"$'\n'"$(render_site "$d")"; done
    for d in "${!ORIG_SITES[@]}"; do [[ -n ${SITES[$d]:-} ]] || txn_remove "$SITES_DIR/$d.conf"; done
    txn_commit
}

# ===== src/core/preflight.sh =====
# Проверка системы. Ничего не меняет.

CHECK_FATAL=0 CHECK_WARN=0 CHECK_QUIET=no
ck_ok()   { [[ $CHECK_QUIET == yes ]] || printf '  %sок%s   %s\n' "$C_GRN" "$C_OFF" "$1"; }
ck_warn() { CHECK_WARN=$((CHECK_WARN + 1)); [[ $CHECK_QUIET == yes ]] || printf '  %s!%s    %s\n' "$C_YEL" "$C_OFF" "$1"; }
ck_fail() { CHECK_FATAL=$((CHECK_FATAL + 1)); printf '  %sнет%s  %s\n' "$C_RED" "$C_OFF" "$1"; }

check_os() {
    local id="" ver="" name="" k v
    if [[ -r $SYSROOT/etc/os-release ]]; then
        while IFS='=' read -r k v; do
            v=${v%\"}; v=${v#\"}
            case $k in ID) id=$v ;; VERSION_ID) ver=$v ;; PRETTY_NAME) name=$v ;; esac
        done < "$SYSROOT/etc/os-release"
    fi
    if [[ " $SUPPORTED_OS " == *" $id:$ver "* ]]; then ck_ok "система: $name"
    else ck_fail "система не поддерживается: ${name:-не определена} (нужна одна из: $SUPPORTED_OS)"; fi
}

check_systemd() {
    if [[ -d $SYSROOT/run/systemd/system ]]; then ck_ok "systemd работает"
    else ck_fail "systemd не запущен: в обычном контейнере и WSL 1 службы работать не будут"; fi
}

check_panels() {
    local item found=""
    for item in "usr/local/psa:Plesk" "usr/local/cpanel:cPanel" "usr/local/mgr5:ISPmanager" \
        "usr/local/hestia:HestiaCP" "usr/local/vesta:VestaCP" "usr/local/directadmin:DirectAdmin" \
        "usr/local/fastpanel2:FASTPANEL" "usr/local/CyberCP:CyberPanel" "www/server/panel:aaPanel"; do
        [[ ! -d $SYSROOT/${item%%:*} ]] || found+="${found:+, }${item#*:}"
    done
    if [[ -n $found ]]; then ck_fail "найдена панель управления: $found. ws сломает её настройки"
    else ck_ok "других панелей управления нет"; fi
}

check_memory() {
    local k v rest total=0 swap=0
    [[ -r $SYSROOT/proc/meminfo ]] || { ck_warn "не удалось узнать объём памяти"; return 0; }
    while read -r k v rest; do
        case $k in MemTotal:) total=$((v / 1024)) ;; SwapTotal:) swap=$((v / 1024)) ;; esac
    done < "$SYSROOT/proc/meminfo"
    if (( total < 900 && swap < 512 )); then ck_warn "память: $total МБ, swap: $swap МБ. Мало для СУБД и PHP, добавьте swap: ws server set --swap auto"
    else ck_ok "память: $total МБ, swap: $swap МБ"; fi
}

check_disk() {
    local free
    free=$(df -Pm "${SYSROOT:-/}" | awk 'NR==2{print $4}')
    if (( free < 3000 )); then ck_warn "свободно на диске: $free МБ, желательно от 3000"
    else ck_ok "свободно на диске: $free МБ"; fi
}

check_ports() {
    local port
    command -v ss >/dev/null || { ck_warn "нет команды ss, занятость портов не проверена"; return 0; }
    for port in 80 443; do
        port_holder "$port"
        if [[ -z $REPLY ]]; then ck_ok "порт $port свободен"
        elif [[ $REPLY == "${SRV[web]:-nginx}" || ( $REPLY == apache2 && ${SRV[web]:-} == apache ) ]]; then
            ck_ok "порт $port занят выбранным веб-сервером ($REPLY)"
        else ck_warn "порт $port занят: $REPLY"; fi
    done
}

port_holder() { # имя процесса на порту -> REPLY (пусто - свободен)
    local out
    REPLY=""
    command -v ss >/dev/null || return 0
    out=$(ss -H -ltnp "sport = :$1" 2>/dev/null) || return 0
    [[ -n $out ]] || return 0
    REPLY="неизвестный процесс"
    if [[ $out =~ \(\(\"([^\"]+)\" ]]; then REPLY=${BASH_REMATCH[1]}; fi
}

pkgs_installed() { # какие из пакетов установлены -> REPLY=" a b "
    # Для незнакомых пакетов dpkg-query сообщает об ошибке, остальные всё равно выводит
    REPLY=" $(dpkg-query -W -f '${Package} ${db:Status-Status}\n' "$@" 2>/dev/null | awk '$2=="installed"{printf "%s ", $1}' || true)"
}

check_packages() {
    local p found=""
    command -v dpkg-query >/dev/null || return 0
    pkgs_installed nginx apache2 caddy mariadb-server mysql-server postgresql
    for p in $REPLY; do found+=" $p"; done
    if [[ -n $found ]]; then ck_warn "уже установлено:$found. Чужие сайты и базы ws не трогает"
    else ck_ok "веб-серверов и СУБД ещё нет"; fi
    if has_item "${SRV[db]:-}" mysql && [[ " $found " == *" mariadb-server "* ]]; then
        ck_fail "выбран MySQL, но установлена MariaDB: переход только через выгрузку баз"
    elif has_item "${SRV[db]:-}" mariadb && [[ " $found " == *" mysql-server "* ]]; then
        ck_fail "выбрана MariaDB, но установлен MySQL: переход только через выгрузку баз"
    fi
}

run_checks() {
    CHECK_FATAL=0 CHECK_WARN=0
    check_os; check_systemd; check_panels; check_memory; check_disk; check_ports; check_packages
}

require_ready() { # перед записью: права и обязательные условия
    # Песочница (--root) не трогает систему, ей условия не нужны
    [[ $SANDBOX == no ]] || return 0
    (( EUID == 0 )) || [[ -n $PREFIX ]] || die "нужны права root: запустите через sudo"
    CHECK_QUIET=yes; run_checks; CHECK_QUIET=no
    (( CHECK_FATAL == 0 )) || die "сервер не подходит, подробнее: ws check"
}

# ===== src/cms/joomla.sh =====
profile joomla label="Joomla 6" runtime=php php_min=8.3 php_tested=8.5 php=8.4 db=mariadb,mysql,postgresql cli=yes rules=joomla config=configuration.php installer=installation admin=administrator
profile joomla5 label="Joomla 5" runtime=php php_min=8.1 php_tested=8.4 php=8.3 db=mariadb,mysql,postgresql cli=yes rules=joomla config=configuration.php installer=installation admin=administrator

web_rules joomla front='/api/|/api/index.php /|/index.php' \
    deny='^/(images|media|files|cache|tmp|logs|administrator/(cache|logs))/.*\.(php|phtml|phar)(/|$) ^/(configuration\.php-dist|htaccess\.txt|web\.config\.txt)$'
nginx_rules_joomla() {
    put <<'CONF'
    location ~* ^/(images|media|files|cache|tmp|logs|administrator/(cache|logs))/.*\.(php|phtml|phar)$ { deny all; }
    location ~* ^/(configuration\.php-dist|htaccess\.txt|web\.config\.txt)$ { deny all; }
    location / { try_files $uri $uri/ /index.php?$args; }
    location /api/ { try_files $uri $uri/ /api/index.php?$args; }
CONF
}

cms_files_joomla() {
    local major=6
    [[ $P != joomla5 ]] || major=5
    github_release joomla/joomla-cms "$major\\.\\d+\\.\\d+" 'Joomla_[\d.]+-Stable-Full_Package\.zip'
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" installation/joomla.php
    say "Joomla $REL_VER"
}
cms_setup_joomla() {
    local db_type=mysqli
    [[ ${SITE[$D/db]} != postgresql ]] || db_type=pgsql
    run_cmd "установка Joomla" site_php_args "$PUB/installation/joomla.php" install --no-interaction \
        --site-name=@C_TITLE --admin-user=@C_USER --admin-username=@C_USER --admin-email=@C_EMAIL --admin-password=@C_PASS \
        "--db-type=$db_type" --db-host=localhost "--db-user=$U" --db-pass=@C_DBPASS "--db-name=${SITE[$D/db_name]}"
    run_cmd "адреса страниц Joomla" site_php "$PUB/cli/joomla.php" config:set sef=true sef_rewrite=true
    [[ $SCHEME != https ]] || cms_https_joomla
}
cms_moved_joomla() {
    [[ $1 != "$2" ]] || return 0
    replace_text "//$1" "//$2" "$PUB/configuration.php"
    replace_text "//www.$1" "//$2" "$PUB/configuration.php"
}
cms_https_joomla() { run_cmd "https в Joomla" site_php "$PUB/cli/joomla.php" config:set force_ssl=2; }
cms_cron_joomla() { printf '%s %s/cli/joomla.php scheduler:run --all' "$1" "$2"; }

# ===== src/cms/wordpress.sh =====
profile wordpress label=WordPress runtime=php php_min=7.4 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=wordpress config=wp-config.php admin=wp-admin

web_rules wordpress front='/|/index.php' deny='^/wp-content/(uploads|upgrade)/.*\.(php|phtml|phar)(/|$)'
nginx_rules_wordpress() {
    put <<'CONF'
    location ~* ^/wp-content/(uploads|upgrade)/.*\.(php|phtml|phar)$ { deny all; }
    location / { try_files $uri $uri/ /index.php?$args; }
CONF
}

wp_cli() { # настройки с паролями читаются из файла, а не из параметров
    WP_CLI_CONFIG_PATH=$CMS_TMP/wp.yml WP_CLI_CACHE_DIR=$ROOT/tmp/wp-cli site_php "$LIB_DIR/wp-cli.phar" --path="$PUB" "$@"
}
wp_cli_get() {
    github_release wp-cli/wp-cli '\d+\.\d+\.\d+' 'wp-cli-[\d.]+\.phar'
    fetch "$REL_URL" "$CMS_TMP/wp-cli.phar" "$REL_SHA"
    install -m 644 "$CMS_TMP/wp-cli.phar" "$LIB_DIR/wp-cli.phar"
}
cms_files_wordpress() {
    local lang=en_US
    [[ ${SITE[$D/cms_lang]} != ru ]] || lang=ru_RU
    wp_cli_get
    : > "$CMS_TMP/wp.yml"; chmod 644 "$CMS_TMP/wp.yml"
    # WP-CLI сам сверяет контрольную сумму WordPress
    run_cmd "загрузка WordPress" wp_cli core download --locale="$lang"
}
cms_setup_wordpress() {
    chmod 600 "$CMS_TMP/wp.yml"; run_cmd "доступ к настройкам WP-CLI" chown "$U" "$CMS_TMP/wp.yml"
    # Пароли состоят только из шестнадцатеричных цифр, кавычки в YAML безопасны
    printf 'config create:\n  dbpass: "%s"\ncore install:\n  admin_password: "%s"\n' "$C_DBPASS" "$C_PASS" > "$CMS_TMP/wp.yml"
    run_cmd "настройки WordPress" wp_cli config create --dbname="${SITE[$D/db_name]}" --dbuser="$U" --dbhost=localhost \
        --dbcharset=utf8mb4 --skip-check
    run_cmd "установка WordPress" wp_cli core install --url="$SCHEME://$D" --title="$C_TITLE" \
        --admin_user="$C_USER" --admin_email="$C_EMAIL" --skip-email
    run_cmd "проверка WordPress" wp_cli core is-installed
    run_cmd "адреса страниц WordPress" wp_cli rewrite structure '/%postname%/'
    run_cmd "планировщик WordPress" wp_cli config set DISABLE_WP_CRON true --raw
}
wp_cli_begin() {
    CMS_TMP=$(mktemp -d); chmod 755 "$CMS_TMP"; : > "$CMS_TMP/wp.yml"; chmod 644 "$CMS_TMP/wp.yml"
    [[ -f $LIB_DIR/wp-cli.phar ]] || wp_cli_get
}
cms_moved_wordpress() { # cms_moved_wordpress СТАРЫЙ НОВЫЙ: адрес хранится и внутри сериализованных данных
    local x
    [[ $1 != "$2" || $FILL_OLD_ROOT != "$FILL_NEW_ROOT" ]] || return 0
    wp_cli_begin
    if [[ $FILL_OLD_ROOT != "$FILL_NEW_ROOT" ]]; then
        run_cmd "новые пути в WordPress" wp_cli search-replace "$FILL_OLD_ROOT/" "$FILL_NEW_ROOT/" --all-tables-with-prefix --skip-columns=guid --skip-plugins --skip-themes
    fi
    [[ $1 != "$2" ]] || { wp_cli_end; return 0; }
    for x in "//www.$1" "//$1"; do ! as_site grep -qF -- "$x" "$PUB/wp-config.php" || replace_text "$x" "//$2" "$PUB/wp-config.php"; done
    for x in '//' '\/\/'; do
        run_cmd "новый адрес в WordPress" wp_cli search-replace "${x}www.$1" "$x$2" --all-tables-with-prefix --skip-columns=guid --skip-plugins --skip-themes
        run_cmd "новый адрес в WordPress" wp_cli search-replace "$x$1" "$x$2" --all-tables-with-prefix --skip-columns=guid --skip-plugins --skip-themes
    done
    wp_cli_end
}
wp_cli_end() { rm -rf -- "${CMS_TMP:?}"; CMS_TMP=""; }
cms_https_wordpress() {
    wp_cli_begin
    run_cmd "https в WordPress" wp_cli search-replace "http://$D" "https://$D" --skip-columns=guid
    wp_cli_end
}
cms_cron_wordpress() { printf 'cd %s && %s wp-cron.php' "$2" "$1"; }

# ===== src/cms/modx.sh =====
profile modx label="MODX Revolution 3" runtime=php php_min=8.1 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=modx config=core/config/config.inc.php installer=setup admin=manager

web_rules modx front='/|/index.php?q=' deny='^/core(/|$) ^/assets/(images|uploads|files)/.*\.(php|phtml|phar)(/|$)'
nginx_rules_modx() {
    put <<'CONF'
    location ^~ /core/ { deny all; }
    location ~* ^/assets/(images|uploads|files)/.*\.(php|phtml|phar)$ { deny all; }
    location / { try_files $uri $uri/ @modx; }
    location @modx { rewrite ^/(.*)$ /index.php?q=$1 last; }
CONF
}

cms_files_modx() {
    local ver
    run_cmd "список версий MODX" curl -fsSL --retry 3 -m 60 -o "$CMS_TMP/tags.json" "https://api.github.com/repos/modxcms/revolution/tags?per_page=50"
    ver=$(grep -oE '"v3\.[0-9]+\.[0-9]+-pl"' "$CMS_TMP/tags.json" | tr -d '"v' | sort -V | tail -1) || ver=""
    [[ -n $ver ]] || die "не нашёл версию MODX 3"
    # MODX не публикует контрольные суммы: полагаемся на https и целостность архива
    fetch "https://modx.com/download/direct/modx-$ver.zip" "$CMS_TMP/cms.zip"
    unpack "$CMS_TMP/cms.zip" setup/index.php
    run_cmd "каталог кеша MODX" as_site mkdir -p "$PUB/core/cache"
    say "MODX $ver"
}
cms_setup_modx() {
    local xml=$CMS_TMP/config.xml k v
    : > "$xml"; chmod 600 "$xml"; run_cmd "доступ к настройкам MODX" chown "$U" "$xml"
    {
        printf '<modx>\n'
        while IFS='=' read -r k v; do xml_text "$v"; printf '<%s>%s</%s>\n' "$k" "$REPLY" "$k"; done <<CONF
database_type=mysql
database_server=localhost
database=${SITE[$D/db_name]}
database_user=$U
database_password=$C_DBPASS
database_connection_charset=utf8mb4
database_charset=utf8mb4
database_collation=utf8mb4_unicode_ci
table_prefix=modx_
https_port=443
http_host=$D
inplace=1
unpacked=0
language=${SITE[$D/cms_lang]}
cmsadmin=$C_USER
cmspassword=$C_PASS
cmsadminemail=$C_EMAIL
core_path=$PUB/core/
context_mgr_path=$PUB/manager/
context_mgr_url=/manager/
context_connectors_path=$PUB/connectors/
context_connectors_url=/connectors/
context_web_path=$PUB/
context_web_url=/
remove_setup_directory=1
CONF
        printf '</modx>\n'
    } > "$xml"
    # Лимит задан явно: при -1 (так в Debian для консоли) установщик MODX сам ставит себе 24 МБ
    run_cmd "установка MODX" site_php -d memory_limit=512M "$PUB/setup/index.php" --installmode=new --config="$xml"
    # Установщик MODX и при ошибке завершается без кода сбоя
    [[ $(sql <<<"SELECT COUNT(*) FROM \`${SITE[$D/db_name]}\`.modx_users;") == 1 ]] || die "$D: MODX не установился, подробности: $LOG_DIR/deploy.log"
    modx_setting friendly_urls 1
    modx_setting use_alias_path 1
    modx_setting site_name "$C_TITLE"
    [[ $SCHEME != https ]] || modx_setting server_protocol https
    modx_cache
}
# От имени сайта: подменённая ссылка не даст удалить чужое
modx_cache() { run_cmd "кеш MODX" as_site rm -rf "$PUB/core/cache"; run_cmd "кеш MODX" as_site mkdir "$PUB/core/cache"; }
cms_moved_modx() {
    if [[ $1 != "$2" ]]; then
        replace_text "'$1'" "'$2'" "$PUB/core/config/config.inc.php"
        replace_text "'www.$1'" "'$2'" "$PUB/core/config/config.inc.php"
        note "$2: проверьте в MODX настройки контекста (site_url, http_host), если они были заданы"
    fi
    modx_cache
}
modx_setting() {
    local v
    sql_quote "$2"; v=$REPLY
    sql <<<"UPDATE \`${SITE[$D/db_name]}\`.modx_system_settings SET value=$v WHERE \`key\`='$1';"
}
cms_https_modx() {
    modx_setting server_protocol https
    modx_cache
}

# ===== src/cms/opencart.sh =====
profile opencart label="OpenCart 4" runtime=php php_min=8.1 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=opencart config=config.php installer=install admin=admin
profile opencart3 label="OpenCart 3" runtime=php php_min=7.4 php_tested=8.5 php=8.4 db=mariadb,mysql cli=yes rules=opencart setup=opencart3 \
    config=config.php installer=install admin=admin note="на PHP 8.x старые модули и темы могут не работать"
profile ocstore label="ocStore 3" runtime=php php_min=7.4 php=8.3 db=mariadb,mysql cli=yes rules=opencart setup=ocstore \
    config=config.php installer=install admin=admin note="совместимость ocStore 3 с PHP 8.x не проверена"

web_rules opencart front='/|/index.php?_route_=' deny='^/system(/|$) ^/image/.*\.(php|phtml|phar)(/|$) \.(tpl|twig|ini|txt)$' allow='/robots\.txt'
nginx_rules_opencart() {
    put <<'CONF'
    location ^~ /system/ { deny all; }
    location ~* ^/image/.*\.(php|phtml|phar)$ { deny all; }
    location = /robots.txt { }
    location ~* \.(tpl|twig|ini|txt)$ { deny all; }
    location / { try_files $uri $uri/ @opencart; }
    location @opencart { rewrite ^/(.*)$ /index.php?_route_=$1 last; }
CONF
}

cms_files_opencart() {
    github_release opencart/opencart '4\.\d+\.\d+\.\d+' 'opencart-[\d.]+\.zip'
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" install/cli_install.php
    run_cmd "файлы настроек OpenCart" as_site mv "$PUB/config-dist.php" "$PUB/config.php"
    run_cmd "файлы настроек OpenCart" as_site mv "$PUB/admin/config-dist.php" "$PUB/admin/config.php"
    say "OpenCart $REL_VER"
}
cms_files_opencart3() {
    github_release opencart/opencart '3\.\d+\.\d+\.\d+' 'opencart-[\d.]+\.zip'
    fetch "$REL_URL" "$CMS_TMP/cms.zip" "$REL_SHA"
    unpack "$CMS_TMP/cms.zip" install/cli_install.php
    say "OpenCart $REL_VER"
}
cms_files_ocstore() {
    local ver
    run_cmd "список версий ocStore" curl -fsSL --retry 3 --proto '=https' -m 60 -o "$CMS_TMP/tags.json" "https://api.github.com/repos/ocStore/ocStore/tags?per_page=50"
    ver=$(grep -oE '"v3\.[0-9]+\.[0-9]+\.[0-9]+"' "$CMS_TMP/tags.json" | tr -d '"v' | sort -V | tail -1) || ver=""
    [[ -n $ver ]] || die "не нашёл версию ocStore 3"
    # Готовых архивов и контрольных сумм ocStore не публикует: берём исходники выпуска с GitHub
    fetch "https://github.com/ocStore/ocStore/archive/refs/tags/v$ver.zip" "$CMS_TMP/cms.zip"
    unpack "$CMS_TMP/cms.zip" install/cli_install.php
    say "ocStore $ver"
}
cms_setup_opencart3() {
    local f=$PUB/install/cli_install.php
    # Обработчик ошибок установщика написан для PHP 7: в PHP 8 он сам падает от любого предупреждения.
    # Каталог install после установки удаляется, правка в магазин не попадает.
    run_cmd "установщик для PHP 8" as_site sed -i -e 's/array \$errcontext)/array $errcontext = array())/' \
        -e 's/^error_reporting(E_ALL);/error_reporting(E_ALL \& ~E_DEPRECATED);/' "$f"
    : | as_site tee "$PUB/config.php" "$PUB/admin/config.php" >/dev/null
    cms_setup_opencart
}
cms_setup_ocstore() { cms_setup_opencart3; }
cms_setup_opencart() {
    local n db=${SITE[$D/db_name]}
    local -a lang=(--language en-gb)
    [[ $P == opencart ]] || lang=()
    run_cmd "установка OpenCart" site_php_args "$PUB/install/cli_install.php" install --username @C_USER --email @C_EMAIL \
        --password @C_PASS --http_server "$SCHEME://$D/" "${lang[@]}" --db_driver mysqli --db_hostname localhost \
        --db_username "$U" --db_password @C_DBPASS --db_database "$db" --db_port 3306 --db_prefix oc_
    # Установщик OpenCart и при ошибке завершается без кода сбоя
    n=$(sql <<<"SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db' AND table_name='oc_user';")
    [[ $n == 1 ]] && grep -q "'HTTP_SERVER'" "$PUB/admin/config.php" || die "$D: OpenCart не установился, подробности: $LOG_DIR/deploy.log"
    xml_text "$C_TITLE"; sql_quote "$REPLY"   # OpenCart хранит тексты с экранированным HTML
    sql <<<"UPDATE \`$db\`.oc_setting SET value='1' WHERE \`key\`='config_seo_url'; UPDATE \`$db\`.oc_setting SET value=$REPLY WHERE \`key\`='config_name';"
    # Служебные файлы (журналы, сессии, загрузки) - за пределы сайта
    run_cmd "хранилище OpenCart" as_site mv "$PUB/system/storage" "$ROOT/private/storage"
    run_cmd "хранилище OpenCart" as_site sed -i "s|^define('DIR_STORAGE',.*|define('DIR_STORAGE', '$ROOT/private/storage/');|" "$PUB/config.php" "$PUB/admin/config.php"
    [[ $(grep -c "private/storage/" "$PUB/config.php") == 1 && $(grep -c "private/storage/" "$PUB/admin/config.php") == 1 ]] || die "$D: не удалось перенести хранилище OpenCart"
}
cms_https_opencart() { run_cmd "https в OpenCart" as_site sed -i "/'HTTPS\\{0,1\\}_/s|http://$D/|https://$D/|" "$PUB/config.php" "$PUB/admin/config.php"; }
cms_moved_opencart() {
    local x f st
    if [[ $1 != "$2" ]]; then
        for x in "//www.$1/" "//$1/"; do replace_text "$x" "//$2/" "$PUB/config.php" "$PUB/admin/config.php"; done
        note "$2: если в магазине несколько витрин, проверьте их адреса в настройках"
    fi
    # Хранилище могло лежать вне перенесённого каталога
    st=$(sed -n "s/^define('DIR_STORAGE', *'\([^']*\)').*/\1/p" "$PUB/config.php" | tail -1)
    [[ $FILL == dir && $st == /* && $st != "$ROOT"/* ]] || return 0
    [[ $st =~ ^(/[A-Za-z0-9._-]+){2,}/?$ && $st != *..* && -d $st ]] || { warn "$2: не нашёл хранилище OpenCart $st"; return 0; }
    run_cmd "хранилище OpenCart" as_site mkdir -p "$ROOT/private/storage"
    run_cmd "хранилище OpenCart" fill_copy "$st" "$ROOT/private/storage"
    replace_text "'$st'" "'$ROOT/private/storage/'" "$PUB/config.php" "$PUB/admin/config.php"
}

# ===== src/cms/drupal.sh =====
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
    unpack "$CMS_TMP/cms.zip" core/includes/install.core.inc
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

# ===== src/cms/prestashop.sh =====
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

# ===== src/cms/generic.sh =====
profile php label="Обычный сайт на PHP" runtime=php php=8.4 db=mariadb,mysql,postgresql rules=php
profile node label="Приложение Node.js" runtime=node db=mariadb,mysql,postgresql rules=node
profile static label="Статический сайт (HTML)" runtime=static db= rules=static

web_rules php front='/|/index.php'
web_rules static deny='\.php(/|$)'

nginx_rules_php() {
    put <<'CONF'
    location / { try_files $uri $uri/ /index.php?$args; }
CONF
}

nginx_rules_static() {
    put <<'CONF'
    location ~* \.(php|phtml|phar)$ { deny all; }
    location / { try_files $uri $uri/ =404; }
CONF
}

nginx_rules_node() { # d - сайт из nginx_body
    put <<CONF
    location / {
        proxy_pass http://127.0.0.1:${SITE[$d/port]};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$ws_connection;
CONF
    # Пароль закрытого сайта приложению не нужен
    [[ ${SITE[$d/locked]} == no ]] || printf '        proxy_set_header Authorization "";\n'
    printf '        proxy_read_timeout 120s;\n        expires off;\n    }\n'
}

# ===== src/deploy/apache.sh =====
# Apache: PHP через PHP-FPM, .htaccess работает.

apache_common() {
    local port conf=$PREFIX/etc/apache2/ports.conf
    printf '# Создано ws.\nServerTokens Prod\nServerSignature Off\n'
    for port in 80 443; do
        [[ $port == 80 ]] || any_site ssl yes || continue
        # В штатном ports.conf оба порта уже есть
        if [[ -f $conf ]] && ! grep -Eqi "^[[:space:]]*Listen[[:space:]]+([^#[:space:]]*:)?$port\\b" "$conf"; then printf 'Listen %s\n' "$port"; fi
    done
}

apache_acme() {
    put <<CONF
    Alias /.well-known/acme-challenge/ $ACME_ROOT/.well-known/acme-challenge/
    <Directory $ACME_ROOT>
        Options None
        AllowOverride None
        Require all granted
    </Directory>
CONF
}

apache_default() { # запрос к незнакомому домену не должен попадать на чей-то сайт
    printf '# Создано ws.\n<VirtualHost *:80>\n    ServerName default.invalid\n'
    apache_acme
    printf '    RedirectMatch 404 ^/(?!\\.well-known/acme-challenge/)\n</VirtualHost>\n'
    any_site ssl yes || return 0
    printf '<VirtualHost *:443>\n    ServerName default.invalid\n'
    apache_tls /etc/ws/ssl/default.invalid.crt /etc/ws/ssl/default.invalid.key
    printf '    RedirectMatch 404 ^/\n</VirtualHost>\n'
}

apache_tls() {
    put <<CONF
    SSLEngine on
    SSLCertificateFile $1
    SSLCertificateKeyFile $2
    SSLProtocol -all +TLSv1.2 +TLSv1.3
    Protocols h2 http/1.1
CONF
}

apache_front() { # адреса без файла отдаются CMS; свой .htaccess с RewriteEngine заменяет эти правила
    local r=${PROFILE[${SITE[$1/profile]}/rules]} x from to
    [[ -n ${RULE[$r/front]:-} ]] || return 0
    printf '        RewriteEngine On\n'
    for x in ${RULE[$r/front]}; do
        from=${x%|*} to=${x##*|}
        printf '        RewriteCond %%{REQUEST_FILENAME} !-f\n        RewriteCond %%{REQUEST_FILENAME} !-d\n'
        # B: символы &, % и пробел в адресе не должны ломать параметр
        if [[ $to == *= ]]; then printf '        RewriteRule ^%s(.*)$ %s$1 [B,QSA,L]\n' "${from#/}" "$to"
        # $1 в адресе назначения - часть исходного адреса
        else printf '        RewriteRule ^%s %s [L]\n' "${from#/}" "$to"; fi
    done
}

apache_body() {
    local d=$1 v=${SITE[$1/php]} r=${PROFILE[${SITE[$1/profile]}/rules]} x allow port=${SITE[$1/port]}
    put <<CONF
    DocumentRoot /var/www/$d/public
    DirectoryIndex index.php index.html
    LimitRequestBody 67108864
    ProxyTimeout 120
    CustomLog /var/log/apache2/$d.access.log combined
    ErrorLog /var/log/apache2/$d.error.log
    Header always set X-Content-Type-Options nosniff
    <FilesMatch "(?i)\\.(css|m?js|png|jpe?g|gif|webp|avif|svg|ico|woff2?|ttf|otf)\$">
        ExpiresActive On
        ExpiresDefault "access plus 30 days"
    </FilesMatch>
    <Directory /var/www/$d/public>
        Options SymLinksIfOwnerMatch
        AllowOverride All
        Require all granted
        CGIPassAuth On
CONF
    if [[ $v != none ]]; then
        put <<CONF
        <FilesMatch "\\.php\$">
            SetHandler "proxy:unix:/run/php/${SITE[$d/user]}-$v.sock|fcgi://localhost"
        </FilesMatch>
CONF
    fi
    apache_front "$d"
    printf '    </Directory>\n'
    apache_acme
    if [[ $port != none ]]; then
        [[ ${SITE[$d/locked]} == no ]] || printf '    RequestHeader unset Authorization\n'
        put <<CONF
    ProxyPreserveHost On
    RequestHeader unset X-Forwarded-For
    RequestHeader set X-Forwarded-Proto expr=%{REQUEST_SCHEME}
    ProxyPass /.well-known/acme-challenge/ !
    ProxyPass / http://127.0.0.1:$port/ upgrade=websocket
    ProxyPassReverse / http://127.0.0.1:$port/
CONF
    fi
    if [[ ${SITE[$d/locked]} == yes ]]; then
        put <<CONF
    <Location "/">
        AuthType Basic
        AuthName "Site is being prepared"
        AuthBasicProvider file
        AuthUserFile /etc/apache2/ws/$d.htpasswd
        Require valid-user
    </Location>
CONF
    fi
    # Разделы Location действуют после .htaccess: сайт не может снять эти запреты
    allow=${RULE[$r/allow]:-}
    for x in '/\.(?!well-known/)' $COMMON_DENY ${RULE[$r/deny]:-}; do
        [[ -z $allow ]] || x="^(?!$allow\$)(?=.*?(?:$x))"
        printf '    <LocationMatch "(?i)%s">\n        Require all denied\n    </LocationMatch>\n' "$x"
    done
    printf '    <Location "/.well-known/acme-challenge/">\n        Require all granted\n    </Location>\n'
    printf '    IncludeOptional /etc/ws/custom/%s.apache*.conf\n' "$d"
}

apache_site() {
    local d=$1 names
    names="    ServerName $d"
    [[ ${SITE[$d/www]} == no ]] || names+=$'\n'"    ServerAlias www.$d"
    printf '# Создано ws. Свои дополнения: /etc/ws/custom/%s.apache.conf\n' "$d"
    ssl_select "$d"
    printf '<VirtualHost *:80>\n%s\n' "$names"
    if [[ $CERT_KIND == le ]]; then
        apache_acme
        le_host "$d" '%{SERVER_NAME}'
        put <<CONF
    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\\.well-known/acme-challenge/
    RewriteRule ^ https://$REPLY%{REQUEST_URI} [R=301,NE,L]
CONF
    else apache_body "$d"; fi
    printf '</VirtualHost>\n'
    [[ $CERT_KIND != none ]] || return 0
    printf '<VirtualHost *:443>\n%s\n' "$names"
    apache_tls "$CERT_CRT" "$CERT_KEY"
    apache_body "$d"
    printf '</VirtualHost>\n'
}

apache_write() {
    local d text
    web_drop_stock apache2 /etc/apache2/sites-available/000-default.conf /etc/apache2/sites-enabled/000-default.conf
    text=$(apache_common); gen_file /etc/apache2/conf-enabled/ws.conf 644 "$text"
    # Первый по алфавиту сайт получает запросы к незнакомым доменам
    text=$(apache_default); gen_file /etc/apache2/sites-enabled/000-ws-default.conf 644 "$text"
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        if [[ ${SITE[$d/locked]} == yes ]]; then
            [[ $DRY_RUN == yes ]] || web_htpasswd "$d"
            secret_load "$d"
            gen_file "/etc/apache2/ws/$d.htpasswd" 640 "ws:${SECRET[http_hash]:-}"
        fi
        text=$(apache_site "$d"); gen_file "/etc/apache2/sites-enabled/ws-site-$d.conf" 644 "$text"
    done
}

apache_prepare() {
    local m f d out
    local -a mods=(proxy proxy_fcgi rewrite headers expires setenvif alias dir mime auth_basic authn_core authn_file authz_core authz_user)
    if any_site ssl yes; then
        ssl_self_signed default.invalid
        mods+=(ssl)
        [[ -e $PREFIX/etc/apache2/mods-enabled/mpm_prefork.load ]] || mods+=(http2)
    fi
    ! any_site profile node || mods+=(proxy_http)
    for m in "${mods[@]}"; do
        [[ -e $PREFIX/etc/apache2/mods-enabled/$m.load ]] || run_cmd "модуль Apache $m" a2enmod -q "$m"
    done
    web_auth_perms /etc/apache2/ws www-data
    for f in "$PREFIX"/etc/apache2/sites-enabled/*.conf; do
        [[ -f $f ]] || continue
        case ${f##*/} in ws-*|000-ws-*) continue ;; esac
        for d in "${SITE_LIST[@]}"; do
            if grep -Eqi "^[[:space:]]*Server(Name|Alias)[[:space:]]([^#]*[[:space:]])?${d//./\\.}([[:space:]:]|\$)" "$f"; then
                die "$d уже описан в другом конфиге Apache (не через ws): ${f#"$PREFIX"}"
            fi
        done
    done
    out=$(apache2ctl configtest 2>&1) || { printf '%s\n' "$out" >&2; die "Apache не принял настройки"; }
}

# ===== src/deploy/backup.sh =====
# Резервные копии, восстановление, клонирование, перенос чужого сайта под управление ws.
#
# Копия - один файл ДОМЕН-ДАТА.tar.gz: настройки сайта, пароли, база и каталоги public и private.
# Из неё сайт восстанавливается и на чистом сервере. Файлы распаковываются и база загружается
# от имени сайта, а не root: копия могла прийти с другого сервера.

BK_DOMAIN="" BK_WORK="" BK_STAGE="" BK_PART="" CHECK_DB="" CLONE_DIR="" FILL_TMP=""
declare -A BK=() BK_INFO=() BK_SECRET=()
FILL=""             # откуда наполнять сайт: archive | dir
FILL_FROM=""        # файл копии или каталог
FILL_OLD_ROOT="" FILL_NEW_ROOT="" FILL_OLD_DOMAIN="" FILL_DB=""
FILL_CLONE=no
FILL_UNDO=""        # сайт, содержимое которого сейчас меняется: при сбое вернуть прежнее

backup_dir() { REPLY=$PREFIX/var/backups/ws/sites; }

backup_space() { # backup_space КАТАЛОГ_НАЗНАЧЕНИЯ ЕЩЁ_МБ каталог...: хватит ли места
    local dst=$1 need=$2 free x; shift 2
    for x in "$@"; do [[ ! -d $x ]] || need=$((need + $(du -sm -- "$x" 2>/dev/null | cut -f1))); done
    free=$(df -Pm "$dst" | awk 'NR==2{print $4}')
    (( free > need + 200 )) || die "мало места: нужно около $((need + 200)) МБ, свободно $free МБ"
}

backup_tar() { # код 1 у tar означает «файл менялся при чтении»: для работающего сайта это нормально
    local rc=0
    tar -czf "$1" --numeric-owner --exclude=private/.npm -C "$2" site.conf info secrets db.sql -C "$3" public private || rc=$?
    (( rc <= 1 ))
}

backup_create() { # backup_create ДОМЕН "" | -auto | -before [КАТАЛОГ] -> REPLY=файл
    local d=$1 dir=${3:-} root=$PREFIX/var/www/$1 stage stamp file n=none size=0
    if [[ -z $dir ]]; then backup_dir; dir=$REPLY; fi
    [[ -d $root/public ]] || die "$d: нет каталога /var/www/$d/public, копировать нечего"
    mkdir -p "$dir"; chmod 700 "$dir"
    [[ ${SITE[$d/db]} == none ]] || size=$(db_size "$d")
    backup_space "$dir" "$((size * 2))" "$root/public" "$root/private"
    printf -v stamp '%(%Y%m%d-%H%M%S)T'
    file=$dir/$d-$stamp${2:-}.tar.gz
    stage=$(mktemp -d "$dir/.new.XXXXXX")
    BK_STAGE=$stage
    : > "$stage/db.sql"
    if [[ ${SITE[$d/db]} != none ]]; then
        n=$(db_count "$d")
        db_dump "$d" > "$stage/db.sql" || die "$d: копия базы не удалась"
        # Оборванная выгрузка не заканчивается этой строкой
        [[ $(tail -c 400 "$stage/db.sql") == *[Dd]"ump complete"* ]] || die "$d: копия базы неполная"
    fi
    printf '%s\n' "$(render_site "$d")" > "$stage/site.conf"
    printf 'version = %s\nroot = %s\ntables = %s\nengine = %s\n' "$WS_VERSION" "$root" "$n" "${SITE[$d/db]}" > "$stage/info"
    if [[ -f $ETC_DIR/secrets/$d ]]; then cat "$ETC_DIR/secrets/$d" > "$stage/secrets"; else : > "$stage/secrets"; fi
    BK_PART=$file.part
    ( umask 077; : > "$BK_PART" )
    run_cmd "копия $d" backup_tar "$file.part" "$stage" "$root"
    rm -rf -- "${stage:?}"; BK_STAGE=""
    run_cmd "проверка копии $d" gzip -t "$file.part"
    sha256sum < "$file.part" | cut -d' ' -f1 > "$file.sha256"
    mv -f -- "$file.part" "$file"; BK_PART=""
    log_event "копия $file"
    REPLY=$file
}

backup_rotate() { # backup_rotate ДОМЕН СКОЛЬКО: только автоматические копии
    local f
    local -a all=()
    backup_dir
    for f in "$REPLY/$1"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-auto.tar.gz; do [[ ! -f $f ]] || all+=("$f"); done
    while (( ${#all[@]} > $2 )); do
        rm -f -- "${all[0]:?}" "${all[0]:?}.sha256"
        all=("${all[@]:1}")
    done
}

backup_all() { # backup_all "" | -auto: сбой одного сайта не мешает остальным
    local d failed="" keep=${SRV[backup]}
    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        run_isolated backup_create "$d" "$1"
        if (( LAST_RC )); then failed+=" $d"; continue; fi
        say "  $d: готово"
        [[ $1 != -auto || $keep == none ]] || backup_rotate "$d" "$keep"
    done
    if [[ -n $failed ]]; then
        log_event "копии не созданы:$failed"
        die "копии не созданы:$failed"
    fi
}

backup_list() {
    local f any=no
    backup_dir
    for f in "$REPLY/${1:-}"*.tar.gz; do
        [[ -f $f && ( -z ${1:-} || ${f##*/} =~ ^${1//./\\.}-[0-9]{8}- ) ]] || continue
        any=yes
        printf '  %6s МБ  %s\n' "$(du -m -- "$f" | cut -f1)" "${f#"$PREFIX"}"
    done
    [[ $any == yes ]] || say "Копий пока нет. Создать: ws backup create all"
}

backup_open() { # прочитать описание копии -> BK_DOMAIN BK BK_INFO BK_SECRET BK_WORK
    local file=$1 got f k v out
    [[ -f $file ]] || die "нет файла $file"
    if [[ -f $file.sha256 ]]; then
        got=$(sha256sum < "$file")
        [[ ${got%% *} == "$(cat -- "$file.sha256")" ]] || die "копия повреждена: контрольная сумма не совпала"
    fi
    run_cmd "проверка копии" gzip -t "$file"
    BK_WORK=$(mktemp -d)
    run_cmd "чтение копии" tar -xzf "$file" -C "$BK_WORK" --no-same-owner --occurrence=1 site.conf info secrets db.sql
    for f in site.conf info secrets db.sql; do
        [[ -f $BK_WORK/$f && ! -L $BK_WORK/$f ]] || die "это не копия сайта ws: нет $f"
    done
    # Разбор в отдельном процессе: текущие настройки не затрагиваются
    out=$(SITES=() SITE=(); config_parse "$BK_WORK/site.conf" site
        for f in "${!SITES[@]}"; do printf '%s\n' "$f"; for k in $SITE_KEYS; do printf '%s=%s\n' "$k" "${SITE[$f/$k]:-none}"; done; done) || exit 1
    BK=() BK_INFO=() BK_SECRET=()
    BK_DOMAIN=${out%%$'\n'*}
    while IFS= read -r f; do
        [[ $f == *=* ]] || die "это не копия одного сайта ws"
        BK[${f%%=*}]=${f#*=}
    done <<<"${out#*$'\n'}"
    while IFS= read -r f; do
        if [[ $f =~ ^([a-z]+)\ =\ (.*)$ ]]; then BK_INFO[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; fi
    done < "$BK_WORK/info"
    while IFS= read -r f; do
        # Значения попадут в запросы к базе и файлы: лишних знаков быть не должно
        if [[ $f =~ ^(db_password|cms_state|cms_password|cms_user|cms_scheme|cms_admin|cms_clone)\ =\ ([A-Za-z0-9@._+-]+)$ ]]; then BK_SECRET[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; fi
    done < "$BK_WORK/secrets"
    [[ ${BK_INFO[root]:-} =~ ^(/[A-Za-z0-9._-]+){2,}$ ]] || die "это не копия сайта ws: неизвестен исходный каталог"
}

backup_check() { # пробное восстановление базы во временную: копия, которую не проверяли, может не сработать
    local file=$1 e n t pass got
    backup_open "$file"
    e=${BK[db]}
    say "  архив цел: $BK_DOMAIN, ${BK[profile]}, ws ${BK_INFO[version]:-?}"
    if [[ $e == none ]]; then say "  базы в копии нет"; return 0; fi
    if ! has_item "${SRV[db]}" "$e"; then warn "на сервере нет ${LABEL[$e]}, загрузка базы не проверена"; return 0; fi
    t=ws_check_$(rand_hex 4) pass=$(rand_hex 16)
    SITE[$t/db]=$e SITE[$t/db_name]=$t SITE[$t/user]=$t
    CHECK_DB=$t
    db_temp_create "$t" "$pass"
    got=ok
    db_import "$t" "$pass" < "$BK_WORK/db.sql" >/dev/null || got=bad
    n=$(db_count "$t") || n=0
    db_temp_drop "$t"
    CHECK_DB=""
    [[ $got == ok ]] || die "база из копии не загружается"
    [[ $n == "${BK_INFO[tables]}" ]] || die "в копии ${BK_INFO[tables]} таблиц, загрузилось $n"
    say "  база загружается, таблиц: $n"
}

backup_cleanup() { # из on_exit
    local rc=0
    [[ -z $CHECK_DB ]] || db_temp_drop "$CHECK_DB" || rc=1
    [[ -z $FILL_UNDO ]] || fill_undo "$FILL_UNDO" || rc=1
    [[ -z $FILL_TMP ]] || rm -rf -- "${FILL_TMP:?}"
    [[ -z $BK_STAGE ]] || rm -rf -- "${BK_STAGE:?}"
    [[ -z $BK_PART ]] || rm -f -- "${BK_PART:?}"
    [[ -z $BK_WORK ]] || rm -rf -- "${BK_WORK:?}"
    [[ -z $CLONE_DIR ]] || rm -rf -- "${CLONE_DIR:?}"
    return "$rc"
}

# --- наполнение сайта ---

fill_unpack() { as_site tar -xzf - -C "$2" --no-same-owner public private < "$1"; }
fill_copy() { # каталог чужого сайта читает root, пишет пользователь сайта
    local -a rc
    tar -cf - -C "$1" . | as_site tar -xf - -C "$2" --no-same-owner
    rc=("${PIPESTATUS[@]}")
    (( rc[0] <= 1 && rc[1] == 0 ))   # 1: файл менялся при чтении, сайт ведь работает
}

fill_site() { # заменить файлы и базу сайта содержимым копии или каталога
    local d=$1 new sqlfile="" u unit="" n=0
    cms_vars "$d"
    [[ ${SITE[$d/db]} == none ]] || n=$(db_count "$d")
    if ! is_placeholder "$PUB" || [[ $n != 0 ]]; then
        backup_create "$d" -before
        say "Прежнее содержимое $d сохранено: ${REPLY#"$PREFIX"}"
        cms_vars "$d"
    fi
    head_ "Перенос данных на $d"
    new=$ROOT/tmp/ws-restore; FILL_TMP=$new
    rm -rf -- "${new:?}"
    run_cmd "подготовка места" as_site mkdir -p "$new/public" "$new/private"
    if [[ $FILL == archive ]]; then
        backup_space "$ROOT" "$(( $(du -m -- "$FILL_FROM" | cut -f1) * 2 ))"
        run_cmd "распаковка файлов" fill_unpack "$FILL_FROM" "$new"
        sqlfile=$BK_WORK/db.sql
    else
        backup_space "$ROOT" 0 "$FILL_FROM"
        run_cmd "копирование файлов" fill_copy "$FILL_FROM" "$new/public"
        if [[ -n $FILL_DB ]]; then
            sqlfile=$BK_WORK/db.sql
            db_dump_name "${SITE[$d/db]}" "$FILL_DB" > "$sqlfile" || die "не удалось выгрузить базу $FILL_DB"
        fi
    fi

    # Архив мог подложить вместо каталога ссылку на чужое место
    for u in public private; do [[ -d $new/$u && ! -L $new/$u ]] || die "в копии нет каталога $u"; done

    # С этого места сайт закрыт, чтобы не записал ничего посреди замены
    FILL_UNDO=$d
    chmod 700 "$PUB"
    if [[ ${SITE[$d/node]} != none ]]; then app_unit "$d"; unit=$REPLY; systemctl stop "$unit" >/dev/null 2>&1 || true; fi
    if [[ ${SITE[$d/db]} != none && -s ${sqlfile:-/dev/null} ]]; then
        [[ -n ${SECRET[db_password]:-} ]] || die "$d: пароль базы неизвестен. Задать новый: ws db password $d"
        db_dump "$d" > "$BK_WORK/before.part" || die "$d: не удалось сохранить прежнюю базу"
        mv -- "$BK_WORK/before.part" "$BK_WORK/before.sql"
        db_recreate "$d" >/dev/null || die "$d: не удалось подготовить базу"
        db_import "$d" "${SECRET[db_password]}" < "$sqlfile" >> "$LOG_DIR/deploy.log" || die "$d: база не загрузилась"
    fi
    for u in public private; do
        rm -rf -- "${ROOT:?}/.old-$u"
        mv -T -- "$ROOT/$u" "$ROOT/.old-$u"
        mv -T -- "$new/$u" "$ROOT/$u"
    done
    chmod 700 "$ROOT/private" "$PUB"
    # Настройки некоторых CMS защищены от записи
    run_cmd "права файлов $d" chmod_as_user "$U" "$PUB"
    fill_relink "$d"
    cms_vars "$d"
    site_modes "$d"
    FILL_UNDO=""
    rm -rf -- "${ROOT:?}/.old-public" "${ROOT:?}/.old-private" "${new:?}"
    secret_set "$d" fill ""
    if [[ -n $unit ]] && app_ready "$d"; then systemctl start "$unit" >/dev/null 2>&1 || true; fi
    say "Данные перенесены."
}

fill_hint() { printf 'Повторить: ws restore ФАЙЛ, а для переноса и клона сначала ws site purge %s' "$1"; }

fill_undo() { # вернуть прежние файлы и базу
    local d=$1 u root=$PREFIX/var/www/$1 rc=0
    FILL_UNDO=""
    warn "$d: перенос не завершён, возвращаю прежнее содержимое"
    for u in public private; do
        [[ -d $root/.old-$u ]] || continue
        rm -rf -- "${root:?}/${u:?}"
        mv -T -- "$root/.old-$u" "$root/$u" || rc=1
    done
    if [[ -f $BK_WORK/before.sql ]]; then
        secret_load "$d"
        if ! db_recreate "$d" >/dev/null || ! db_import "$d" "${SECRET[db_password]}" < "$BK_WORK/before.sql" >/dev/null; then
            err "$d: прежняя база не вернулась, она есть в копии: ws backup list $d"; rc=1
        fi
    fi
    chmod 750 "$root/public" || rc=1
    if [[ ${SITE[$d/node]} != none ]] && app_ready "$d"; then app_unit "$d"; systemctl start "$REPLY" >/dev/null 2>&1 || true; fi
    return "$rc"
}

# --- настройки CMS после переноса ---

# Где CMS хранит доступ к базе: файлы | вид записи | хост имя пользователь пароль префикс
declare -A CONF_MAP=(
    [joomla]='configuration.php|var|host db user password dbprefix'
    [wordpress]='wp-config.php|define|DB_HOST DB_NAME DB_USER DB_PASSWORD -'
    [opencart]='config.php admin/config.php|define|DB_HOSTNAME DB_DATABASE DB_USERNAME DB_PASSWORD DB_PREFIX'
    [modx]='core/config/config.inc.php|var|database_server dbase database_user database_password table_prefix'
    [drupal]='sites/default/settings.php|array|host database username password prefix'
    [prestashop]='app/config/parameters.php|array|database_host database_name database_user database_password database_prefix'
)

conf_read() { # conf_read ПРАВИЛА КАТАЛОГ -> CONF_HOST CONF_NAME CONF_USER CONF_PASS CONF_PREFIX; код 1, если настроек нет
    local files kind keys file k re v text
    local -a got=()
    CONF_HOST="" CONF_NAME="" CONF_USER="" CONF_PASS="" CONF_PREFIX=""
    [[ -n ${CONF_MAP[$1]:-} ]] || return 1
    IFS='|' read -r files kind keys <<<"${CONF_MAP[$1]}"
    file=$2/${files%% *}
    [[ -f $file ]] || return 1
    # Без строк-комментариев: в них бывают примеры
    text=$(grep -Ev '^[[:space:]]*(\*|//|#|/\*)' "$file") || return 1
    if [[ $1 == drupal ]]; then
        # Только описание основной базы: дальше в файле могут быть, например, пароли Redis
        v=$(sed -n "/\$databases\['default'\]\['default'\] *=/,/^[])];/p" <<<"$text")
        text=${v:-$text}
    fi
    for k in $keys; do
        case $kind in
            var) re="\\\$$k\\s*=\\s*" ;;
            define) re="define\\(\\s*['\"]$k['\"]\\s*,\\s*" ;;
            array) re="['\"]$k['\"]\\s*=>\\s*" ;;
        esac
        v=$(grep -oP -- "$re(['\"])\\K.*?(?=(?<!\\\\)\\1)" <<<"$text" | tail -1) || v=""
        got+=("$v")
    done
    CONF_HOST=${got[0]} CONF_NAME=${got[1]} CONF_USER=${got[2]} CONF_PASS=${got[3]} CONF_PREFIX=${got[4]}
    [[ -n $CONF_NAME ]]
}

conf_write() { # вписать новую базу; вызывать после cms_vars
    local rules=${PROFILE[$P/rules]} files kind keys
    IFS='|' read -r files kind keys <<<"${CONF_MAP[$rules]}"
    # Меняются только прежние значения: в файле бывают примеры и пароли других служб
    export O_HOST=$CONF_HOST O_NAME=$CONF_NAME O_USER=$CONF_USER O_PASS=$CONF_PASS
    export C_HOST=localhost C_NAME=${SITE[$D/db_name]} C_USER=$U C_PASS=${SECRET[db_password]}
    # shellcheck disable=SC2016
    run_cmd "доступ к базе в настройках $D" site_php -r '
        [$files, $kind, $keys] = array_slice($argv, 1);
        $keys = array_combine(["C_HOST", "C_NAME", "C_USER", "C_PASS"], array_slice(explode(" ", $keys), 0, 4));
        foreach (explode(" ", $files) as $f) {
            if (!is_file($f)) { echo "нет файла $f\n"; exit(1); }
            @chmod(dirname($f), 0750); @chmod($f, 0640);
            $s = file_get_contents($f);
            foreach ($keys as $env => $k) {
                $re = ["var" => "\\$$k\\s*=\\s*", "define" => "define\\(\\s*[\x27\"]{$k}[\x27\"]\\s*,\\s*", "array" => "[\x27\"]{$k}[\x27\"]\\s*=>\\s*"][$kind];
                $n = 0; $old = (string) getenv("O" . substr($env, 1));
                $s = preg_replace_callback("~($re)([\x27\"])((?:(?!\\2)[^\\\\]|\\\\.)*)\\2~", function ($m) use ($env, $old, &$n) {
                    if ($m[3] !== $old) return $m[0];
                    $n++;
                    return $m[1] . var_export((string) getenv($env), true);
                }, $s);
                if (!$n) { echo "$f: нет параметра $k\n"; exit(1); }
            }
            # У MODX имя базы есть ещё и в строке подключения
            $s = preg_replace_callback("~(\\\$database_dsn\\s*=\\s*.*?host=)[^;]*(;dbname=)[^;]*~", fn($m) => $m[1] . getenv("C_HOST") . $m[2] . getenv("C_NAME"), $s);
            if (file_put_contents($f, $s) === false) exit(1);
        }
    ' -- "$files" "$kind" "$keys"
    unset C_HOST C_NAME C_USER C_PASS O_HOST O_NAME O_USER O_PASS
}

replace_text() { # replace_text СТАРОЕ НОВОЕ файлы...: от имени пользователя сайта, буквально
    local a=$1 b=$2; shift 2
    sed_quote "$a" "$b"
    run_cmd "замена адресов и путей" as_site sed -i "s|$QA|$QB|g" "$@"
}
replace_dir() { # то же для каталога: /var/www/a не заденет /var/www/ab
    local a=$1 b=$2; shift 2
    sed_quote "$a" "$b"
    run_cmd "замена путей" as_site sed -i "s|$QA\\([/'\"]\\)|$QB\\1|g" "$@"
}
sed_quote() { # -> QA QB
    QA=$(printf '%s' "$1" | sed 's/[][\.*^$|]/\\&/g')
    QB=$(printf '%s' "$2" | sed 's/[\&|]/\\&/g')
}

files_with() { # текстовые файлы сайта, где встречается строка из stdin -> FOUND
    local tmp
    tmp=$(mktemp); chmod 644 "$tmp"
    as_site grep -rlZIF --exclude-dir={cache,logs,node_modules,vendor,.git} -f - -- "$PUB" "$ROOT/private" > "$tmp" || true
    mapfile -d '' -t FOUND < "$tmp"
    rm -f -- "$tmp"
}

fill_relink() { # пути, доступ к базе и адрес сайта
    local d=$1 rules old=${FILL_OLD_DOMAIN:-$1} oldpass=${BK_SECRET[db_password]:-} f
    cms_vars "$d"
    rules=${PROFILE[$P/rules]}
    # В копии лежит весь каталог сайта, при переносе чужого - только то, что станет public
    FILL_NEW_ROOT=$ROOT; [[ $FILL != dir ]] || FILL_NEW_ROOT=$PUB
    if [[ $FILL_OLD_ROOT != "$FILL_NEW_ROOT" ]]; then
        files_with <<<"$FILL_OLD_ROOT"
        (( ${#FOUND[@]} == 0 )) || replace_dir "$FILL_OLD_ROOT" "$FILL_NEW_ROOT" "${FOUND[@]}"
    fi
    if [[ ${SITE[$d/db]} != none && ${SITE[$d/node]} == none ]]; then
        if conf_read "$rules" "$PUB"; then conf_write
        elif [[ -z ${CONF_MAP[$rules]:-} ]]; then
            # Обычный PHP: файл с настройками находим по паролю, он случайный и больше нигде не встретится
            FOUND=()
            [[ ! $oldpass =~ ^[0-9a-f]{32}$ ]] || files_with <<<"$oldpass"
            if (( ${#FOUND[@]} )); then
                # Пароль - через файл с командами: в списке процессов его не видно
                f=$(mktemp)
                printf 's/%s/%s/g\ns/\\b%s\\b/%s/g\ns/\\b%s\\b/%s/g\n' "$oldpass" "${SECRET[db_password]}" "${BK[db_name]}" "${SITE[$d/db_name]}" "${BK[user]}" "$U" > "$f"
                run_cmd "доступ к списку замен" chown "$U" "$f"
                run_cmd "доступ к базе в настройках $d" as_site sed -i -f "$f" "${FOUND[@]}"
                rm -f -- "$f"
            elif [[ $oldpass != "${SECRET[db_password]}" || ${BK[db_name]:-} != "${SITE[$d/db_name]}" ]]; then
                warn "$d: не нашёл, где сайт хранит пароль базы. Впишите новый доступ сами: ws site access $d"
                [[ $FILL_CLONE == no ]] || warn "$d: пока он не вписан, клон может работать с базой $old!"
            fi
        fi
    fi
    f=cms_moved_$rules
    if declare -F "$f" >/dev/null && conf_read "$rules" "$PUB"; then "$f" "$old" "$d"
    elif [[ $old != "$d" ]]; then note "$d: проверьте, не записан ли в настройках сайта прежний адрес $old"; fi
}

# --- команды ---

fill_secrets() { # пароли и состояние CMS из копии
    local k
    local -a kv=(cms_state none cms_clone "")
    secret_load "$DOMAIN"
    if [[ $DOMAIN == "$BK_DOMAIN" && -n ${BK_SECRET[db_password]:-} && -z ${SECRET[db_password]:-} ]]; then kv+=(db_password "${BK_SECRET[db_password]}"); fi
    [[ ${BK_SECRET[cms_state]:-} == "done" ]] || unset 'BK_SECRET[cms_state]'   # оборванную установку не воскрешаем
    for k in cms_state cms_password cms_user cms_scheme cms_admin cms_clone; do
        [[ -z ${BK_SECRET[$k]:-} ]] || kv+=("$k" "${BK_SECRET[$k]}")
    done
    [[ $FILL_CLONE == no ]] || kv+=(cms_clone yes)
    secret_set "$DOMAIN" "${kv[@]}"
}

restore_new() { # сайта ещё нет: создать его по описанию из копии
    local k
    SITES[$DOMAIN]=1 TOUCHED[$DOMAIN]=1
    # MariaDB и MySQL вместе не живут: сайт переходит на ту, что есть на сервере
    case ${BK[db]} in
        mariadb) ! has_item "${SRV[db]}" mysql || BK[db]=mysql ;;
        mysql) ! has_item "${SRV[db]}" mariadb || BK[db]=mariadb ;;
    esac
    for k in profile php node start db ssl sftp cms_title cms_user cms_email cms_lang; do
        [[ ${BK[$k]:-none} == none ]] || SITE[$DOMAIN/$k]=${BK[$k]}
    done
    SITE[$DOMAIN/install_cms]=no
    if [[ ${BK[install_cms]} == yes && ${BK_SECRET[cms_state]:-} == "done" ]]; then SITE[$DOMAIN/install_cms]=yes; fi
    if [[ $DOMAIN == "$BK_DOMAIN" ]]; then
        for k in user db_name www locked; do SITE[$DOMAIN/$k]=${BK[$k]}; done
    else
        SITE[$DOMAIN/locked]=yes
        SITE[$DOMAIN/www]=no
    fi
    if [[ $FILL_CLONE == yes ]]; then state_finish "копия $BK_DOMAIN на $DOMAIN"; else state_finish "восстановлен сайт $DOMAIN"; fi
}

restore_file() { # restore_file ФАЙЛ [НОВЫЙ_ДОМЕН]
    backup_open "$1"
    FILL=archive FILL_FROM=$1 FILL_OLD_ROOT=${BK_INFO[root]} FILL_OLD_DOMAIN=$BK_DOMAIN
    DOMAIN=${2:-$BK_DOMAIN}
    say "Копия: $BK_DOMAIN, ${PROFILE[${BK[profile]}/label]:-${BK[profile]}}, база: ${LABEL[${BK[db]}]:-${BK[db]}}"
    if [[ -z ${SITES[$DOMAIN]:-} ]]; then restore_new; return 0; fi

    [[ ${SITE[$DOMAIN/profile]} == "${BK[profile]}" ]] || die "$DOMAIN: на сервере ${SITE[$DOMAIN/profile]}, а в копии ${BK[profile]}"
    if [[ ${BK[db]} != "${SITE[$DOMAIN/db]}" ]]; then
        [[ ${BK[db]} != none && ${SITE[$DOMAIN/db]} != none && ${BK[db]} != postgresql && ${SITE[$DOMAIN/db]} != postgresql ]] \
            || die "$DOMAIN: база сайта - ${LABEL[${SITE[$DOMAIN/db]}]}, а в копии ${LABEL[${BK[db]}]}"
    fi
    [[ $DRY_RUN == no ]] || { say "Пробный запуск: ничего не записано."; return 0; }
    warn "Файлы и база $DOMAIN будут заменены. Нынешнее содержимое сначала сохраню"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите домен: "
        [[ $REPLY == "$DOMAIN" ]] || { say "Отменено, ничего не изменено."; return 0; }
    fi
    take_lock
    fill_site "$DOMAIN"
    fill_secrets
    # Планировщик и адреса зависят от того, что теперь лежит на сайте
    sorted_sites
    configs_deploy
    cms_https_sync "$DOMAIN"
}

cmd_restore() {
    local file=${1:-} as=""
    [[ -n $file ]] || die "использование: ws restore ФАЙЛ [--as ДОМЕН]. Список копий: ws backup list"
    shift
    if [[ ${1:-} == --as ]]; then need_arg "$@"; norm_domain "$2" || exit 1; as=$REPLY; shift 2; fi
    (( $# == 0 )) || die "лишний параметр: $1"
    [[ $file != */* && ! -e $file ]] && { backup_dir; file=$REPLY/$file; }
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    require_ready
    if [[ -n $as && -n ${SITES[$as]:-} ]]; then die "сайт $as уже есть. Восстановить в него можно только его собственную копию"; fi
    restore_file "$file" "$as"
}

cmd_backup() {
    local sub=${1:-list} target
    (( $# == 0 )) || shift
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ ${WS_FSROOT:-} || $EUID == 0 ]] || die "нужны права root: запустите через sudo"
    case $sub in
        list) (( $# <= 1 )) || die "лишний параметр: $2"; backup_list "${1:-}"; return ;;
        create|check) ;;
        *) die "использование: ws backup create all|ДОМЕН, ws backup list [ДОМЕН], ws backup check ФАЙЛ" ;;
    esac
    on_server
    target=${1:-}
    [[ -n $target ]] || die "укажите $([[ $sub == check ]] && echo 'файл копии' || echo 'домен или all')"
    if [[ $sub == check ]]; then
        (( $# == 1 )) || die "лишний параметр: $2"
        [[ $target == */* || -e $target ]] || { backup_dir; target=$REPLY/$target; }
        take_lock
        backup_check "$target"
        return
    fi
    # Ночная копия подождёт, если в это время идут другие изменения
    [[ ${2:-} != --auto ]] || WS_LOCK_WAIT=${WS_LOCK_WAIT:-3600}
    take_lock
    state_load   # пока ждали, настройки могли измениться
    if [[ $target == all ]]; then
        [[ -z ${2:-} || $2 == --auto ]] || die "лишний параметр: $2"
        backup_all "${2:+-auto}"
    else
        (( $# == 1 )) || die "лишний параметр: $2"
        need_site "$target"
        backup_create "$DOMAIN" ""
        say "Копия: ${REPLY#"$PREFIX"}"
    fi
    if [[ -z ${2:-} ]]; then note "Копия лежит на этом же сервере и содержит пароли. Перенесите её в надёжное место"; fi
}

site_clone() { # ws site clone ОТКУДА КУДА
    local from=$1 to
    norm_domain "${2:-}" || exit 1
    to=$REPLY
    [[ -z ${SITES[$to]:-} ]] || die "сайт $to уже есть"
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ $DRY_RUN == no ]] || die "у этой команды нет пробного запуска"
    require_ready
    take_lock
    backup_dir
    mkdir -p "$REPLY"; chmod 700 "$REPLY"
    CLONE_DIR=$(mktemp -d "$REPLY/.clone.XXXXXX")
    backup_create "$from" "" "$CLONE_DIR"
    FILL_CLONE=yes
    restore_file "$REPLY" "$to"
    note "Клон закрыт паролем и не выполняет задания по расписанию"
    note "Почта, оплата и другие внешние службы в нём настроены как на $from: не оформляйте в клоне настоящих заказов"
}

# --- перенос сайта, созданного не через ws ---

ADOPT_LINKS=()

vhost_find() { # включённые файлы Nginx и Apache, где описан домен -> VHOSTS
    local f re="${1//./\\.}"
    VHOSTS=()
    for f in "$PREFIX"/etc/nginx/sites-enabled/* "$PREFIX"/etc/nginx/conf.d/*.conf "$PREFIX"/etc/apache2/sites-enabled/*.conf; do
        [[ -f $f ]] || continue
        case ${f##*/} in ws-*|000-ws-*) continue ;; esac
        if grep -Eqi "^[^#]*(server_name|ServerName|ServerAlias)[[:space:]]([^#;]*[[:space:]])?(www\\.)?$re([[:space:];:]|\$)" "$f"; then VHOSTS+=("$f"); fi
    done
}

vhost_only() { # vhost_only ФАЙЛ ДОМЕН: нет ли в файле других сайтов
    local n
    while read -r n; do
        n=${n%%:*}
        [[ -z $n || $n == "$2" || $n == "www.$2" || $n == _ ]] || return 1
    done < <(grep -Ehi '^[^#]*(server_name|ServerName|ServerAlias)[[:space:]]' "$1" | sed -E 's/#.*//; s/.*(server_name|ServerName|ServerAlias)[[:space:]]+//I; s/;.*//' | tr -s '[:space:]' '\n')
}

adopt_unlink() { # внутри транзакции: при откате ссылка вернётся
    local f
    for f in "${ADOPT_LINKS[@]}"; do
        [[ -L $f ]] || continue
        txn_remove_link "$f"; WEB_FORCE=yes
    done
}

site_adopt() { # ws site adopt ДОМЕН --profile ТИП --from КАТАЛОГ [--from-db ИМЯ] [параметры сайта]
    local d f e rules engine=""
    local -a opts=()
    [[ -n ${1:-} ]] || die "использование: ws site adopt ДОМЕН --profile ТИП --from КАТАЛОГ [параметры сайта]"
    norm_domain "$1" || exit 1
    d=$REPLY DOMAIN=$REPLY; shift
    [[ -z ${SITES[$d]:-} ]] || die "сайт $d уже управляется ws"
    while (( $# )); do
        case $1 in
            --from) need_arg "$@"; FILL_FROM=$2; shift 2 ;;
            --from-db) need_arg "$@"; FILL_DB=$2; shift 2 ;;
            *) opts+=("$1"); shift ;;
        esac
    done
    [[ -n $FILL_FROM && -d $FILL_FROM ]] || die "укажите каталог с файлами сайта: --from /var/www/старый"
    FILL_FROM=$(cd -- "$FILL_FROM" && pwd -P)
    [[ $FILL_FROM =~ ^/[A-Za-z0-9._/-]+$ && $FILL_FROM != / ]] || die "--from: в пути допустимы латинские буквы, цифры и знаки . _ - /"
    [[ $FILL_FROM/ != "$PREFIX/var/www/$d/"* ]] || die "/var/www/$d нужен самому ws. Сначала переименуйте этот каталог, например в /var/www/$d.old, и поправьте путь в прежнем конфиге веб-сервера"
    SITES[$d]=1 TOUCHED[$d]=1
    parse_site_opts "$d" "${opts[@]}"
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    require_ready
    profile_exists "${SITE[$d/profile]:-}" || die "укажите тип сайта: --profile. Список: ws profiles"
    [[ ${SITE[$d/install_cms]:-no} == no ]] || die "сайт уже есть, CMS устанавливать не нужно"
    set_site "$d" install_cms no
    rules=${PROFILE[${SITE[$d/profile]}/rules]}

    if [[ -z $FILL_DB ]] && conf_read "$rules" "$FILL_FROM"; then
        case $CONF_HOST in localhost|127.0.0.1|localhost:*|127.0.0.1:*|"") ;; *) die "$d: база сайта на другом сервере ($CONF_HOST), перенесите её вручную" ;; esac
        FILL_DB=$CONF_NAME
    fi
    if [[ -n $FILL_DB ]]; then
        [[ $FILL_DB =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "недопустимое имя базы: $FILL_DB"
        for e in mariadb mysql postgresql; do   # MariaDB первой: она отзывается и на имя mysql
            if db_exists "$e" "$FILL_DB"; then engine=$e; break; fi
        done
        [[ -n $engine ]] || die "не нашёл на сервере базу $FILL_DB"
        [[ -z ${SITE[$d/db]:-} || ${SITE[$d/db]} == "$engine" ]] || die "база $FILL_DB находится в ${LABEL[$engine]}, укажите --db $engine"
        set_site "$d" db "$engine"
    elif [[ -n ${CONF_MAP[$rules]:-} ]]; then die "$d: в $FILL_FROM нет настроек ${PROFILE[${SITE[$d/profile]}/label]}. Проверьте --profile и --from"
    fi
    # Готовый сайт не нужно закрывать паролем
    set_site "$d" locked no

    vhost_find "$d"
    for f in "${VHOSTS[@]}"; do
        [[ -L $f ]] && vhost_only "$f" "$d" || die "$d описан в ${f#"$PREFIX"}. Этот файл отключить сам не могу: в нём есть другие сайты или это не ссылка. Уберите из него $d и повторите"
        ADOPT_LINKS+=("$f")
    done

    FILL=dir FILL_OLD_ROOT=$FILL_FROM FILL_OLD_DOMAIN=$d
    BK_WORK=$(mktemp -d)
    head_ "Перенос $d под управление ws"
    say "  файлы: копия из $FILL_FROM"
    [[ -z $FILL_DB ]] || say "  база:  копия $FILL_DB (${LABEL[$engine]})"
    for f in "${ADOPT_LINKS[@]}"; do say "  будет отключён прежний конфиг ${f#"$PREFIX"}"; done
    note "Прежние файлы и база останутся на месте. Изменения, сделанные на сайте во время копирования, в новую копию не попадут"
    state_finish "сайт $d перенесён под управление ws"
    [[ $DRY_RUN == no ]] || return 0
    note "Проверьте сайт. Прежние задания cron, пул PHP и резервные копии уберите сами, затем можно удалить $FILL_FROM"
}

# --- полное удаление ---

site_purge() {
    local d=$1 u=${SITE[$1/user]} web x copy
    on_server
    warn "Сайт $d будет удалён полностью: файлы, база, пользователь, пароли. Сначала сохраню копию"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите домен: "
        [[ $REPLY == "$d" ]] || { say "Отменено, ничего не изменено."; return 0; }
        ASSUME_YES=yes
    fi
    take_lock
    backup_create "$d" -before; copy=$REPLY
    unset "SITES[$d]"
    state_finish "удалён сайт $d"
    # Каталоги и база - только после того, как веб-сервер и PHP перестали их использовать
    [[ ${SITE[$d/db]} == none ]] || db_drop "$d"
    [[ $u =~ ^ws_[a-z0-9_]+$ && $(user_home "$u") == "/var/www/$d" ]] || die "$d: пользователь $u не принадлежит этому сайту, файлы оставлены"
    rm -rf -- "${PREFIX}/var/www/${d:?}"
    for web in www-data caddy; do
        if [[ " $(id -nG "$web" 2>/dev/null) " == *" $u "* ]]; then run_cmd "отзыв доступа $web" gpasswd -d "$web" "$u"; fi
    done
    for x in {1..20}; do   # процессы PHP этого сайта завершаются не мгновенно
        ! userdel "$u" 2>/dev/null || break
        sleep 0.5
    done
    [[ -z $(user_home "$u") ]] || run_cmd "удаление пользователя $u" userdel "$u"
    if getent group "$u" >/dev/null; then run_cmd "удаление группы $u" groupdel "$u"; fi
    if [[ -d $PREFIX/etc/letsencrypt/live/ws-$d ]]; then run_cmd "удаление сертификата $d" certbot delete --non-interactive --cert-name "ws-$d"; fi
    rm -f -- "${ETC_DIR:?}/secrets/${d:?}" "${ETC_DIR:?}/env/${d:?}" "${ETC_DIR:?}/ssl/${d:?}.crt" "${ETC_DIR:?}/ssl/${d:?}.key"
    say "Сайт $d удалён. Копия: ${copy#"$PREFIX"}"
}

# ===== src/deploy/caddy.sh =====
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

# ===== src/deploy/cms.sh =====
# Установка CMS.
#
# Ставим только на пустое место: в public лежит лишь заготовка ws, в базе нет таблиц.
# Поэтому при сбое можно всё убрать и начать заново, не рискуя чужими данными.
# Пока идёт установка, public закрыт для веб-сервера (права 700).
#
# <правила> - поле setup профиля, а если его нет, rules.
# Файл CMS описывает: cms_files_<правила> (положить файлы) и cms_setup_<правила> (установить),
# cms_https_<правила> (перевести на https). Они выполняются внутри run_cmd, где set -e не действует,
# поэтому шаги соединены через &&.

CMS_BUSY=""      # сайт, установка которого сейчас идёт: при сбое его надо очистить
CMS_TMP=""
CMS_CHANGED=no

cms_vars() { # общие переменные для функций CMS
    D=$1 P=${SITE[$1/profile]} U=${SITE[$1/user]} V=${SITE[$1/php]}
    ROOT=$PREFIX/var/www/$1 PUB=$PREFIX/var/www/$1/public
    RULES=${PROFILE[$P/setup]:-${PROFILE[$P/rules]:-}}
    ssl_select "$1"
    SCHEME=http; [[ $CERT_KIND != le ]] || SCHEME=https
    secret_load "$1"
}

cms_admin() { # путь к странице входа -> REPLY
    REPLY=${SECRET[cms_admin]:-${PROFILE[${SITE[$1/profile]}/admin]:-}}
    [[ -z $REPLY || $REPLY == */* ]] || REPLY+=/
}

cms_https() { # перевести на https; у родственных CMS функция общая
    if declare -F "cms_https_$RULES" >/dev/null; then "cms_https_$RULES"; else "cms_https_${PROFILE[$P/rules]}"; fi
}

# От имени пользователя сайта. Пароли передаются через окружение: в списке процессов их не видно
as_site() { ( cd "$PUB" && HOME=$ROOT/tmp TMPDIR=$ROOT/tmp exec runuser -u "$U" -- "$@" ); }
site_php() { as_site "php$V" "$@"; }

# php с параметрами из окружения: site_php_args СКРИПТ аргумент... ; @ИМЯ заменяется значением переменной
site_php_args() {
    # shellcheck disable=SC2016
    site_php -r '
        $a = array_slice($argv, 1);
        foreach ($a as $k => $v) {
            $a[$k] = preg_replace_callback("/@([A-Z_]+)$/", fn($m) => (string) getenv($m[1]), $v);
        }
        $_SERVER["argv"] = $argv = $a;
        $_SERVER["argc"] = $argc = count($a);
        $_SERVER["SCRIPT_FILENAME"] = $_SERVER["SCRIPT_NAME"] = $_SERVER["PHP_SELF"] = $a[0];
        require $a[0];
    ' -- "$@"
}

xml_text() { # замены взяты в кавычки: в bash 5.2 голый & означал бы найденный текст
    local t=${1//&/"&amp;"}
    t=${t//</"&lt;"}; t=${t//>/"&gt;"}; REPLY=${t//\"/"&quot;"}
}
sql_quote() { REPLY=${1//\\/\\\\}; REPLY="'${REPLY//\'/\'\'}'"; }

is_placeholder() { # в каталоге только заготовка ws
    local dir=$1
    [[ $(find "$dir" -mindepth 1 -printf x | head -c 2) == x && -f $dir/index.html ]] && grep -q 'подготовлен. Загрузите файлы' "$dir/index.html"
}

cms_check() { # для deploy_check: можно ли ставить
    local d=$1 dir=$PREFIX/var/www/$1/public
    [[ ${SITE[$d/install_cms]} == yes && ${SITE[$d/enabled]} == yes ]] || return 0
    secret_load "$d"
    case ${SECRET[cms_state]:-none} in
        done)
            [[ ${ORIG_SITE[$d/profile]:-${SITE[$d/profile]}} == "${SITE[$d/profile]}" ]] \
                || bad "$d: на сайте уже стоит другая CMS. Сначала очистите его: ws site reset $d"
            return 0 ;;
        installing) bad "$d: прошлая установка CMS оборвалась на середине. Очистить и начать заново: ws site reset $d"; return 0 ;;
    esac
    if [[ -d $dir ]] && ! is_placeholder "$dir"; then
        bad "$d: в public уже есть файлы, CMS поверх них не ставлю. Уберите файлы или укажите --no-install-cms"
    fi
}

# --- загрузка ---

# Последний выпуск с GitHub: github_release РЕПОЗИТОРИЙ ШАБЛОН_ВЕРСИИ ШАБЛОН_ФАЙЛА -> REL_VER REL_URL REL_SHA
github_release() {
    local json=$CMS_TMP/releases.json
    run_cmd "список версий $1" curl -fsSL --retry 3 -m 60 -o "$json" "https://api.github.com/repos/$1/releases?per_page=50"
    # shellcheck disable=SC2016
    read -r REL_VER REL_URL REL_SHA < <("php$V" -r '
        $best = null;
        foreach (json_decode(file_get_contents($argv[1]), true) ?: [] as $r) {
            $ver = ltrim($r["tag_name"], "v");
            if ($r["draft"] || $r["prerelease"] || !preg_match("/^$argv[2]$/", $ver)) continue;
            foreach ($r["assets"] as $a) {
                if (!preg_match("/^$argv[3]$/", $a["name"]) || !preg_match("/^sha256:([0-9a-f]{64})$/", $a["digest"] ?? "", $m)) continue;
                if (!$best || version_compare($ver, $best[0], ">")) $best = [$ver, $a["browser_download_url"], $m[1]];
            }
        }
        echo implode(" ", $best ?? []), "\n";
    ' -- "$json" "$2" "$3") || true
    [[ -n ${REL_SHA:-} && $REL_URL == https://github.com/"$1"/* ]] || die "$1: не нашёл выпуск с контрольной суммой"
}

fetch() { # fetch АДРЕС ФАЙЛ [SHA256 или MD5: некоторые CMS публикуют только его]
    local got
    run_cmd "загрузка ${1##*/}" curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' -m 900 -o "$2" "$1"
    if [[ -n ${3:-} ]]; then
        if (( ${#3} == 32 )); then got=$(md5sum < "$2"); else got=$(sha256sum < "$2"); fi
        [[ ${got%% *} == "$3" ]] || die "контрольная сумма ${1##*/} не совпала, файл не использую"
    fi
    chmod 644 "$2"
}

unpack() { # unpack АРХИВ ФАЙЛ-ПРИЗНАК: распаковать и перенести в public каталог, где лежит признак
    local dir=$ROOT/tmp/ws-unpack src="" x
    rm -rf -- "$dir"
    run_cmd "распаковка" as_site unzip -q "$1" -d "$dir"
    for x in "$dir" "$dir"/* "$dir"/*/*; do
        if [[ -f $x/$2 ]]; then src=$x; break; fi
    done
    [[ -n $src ]] || die "в архиве нет $2: формат изменился, установка невозможна"
    # Не cp каталог/. : он перенёс бы и права каталога, открыв public посреди установки
    run_cmd "перенос файлов" as_site find "$src" -mindepth 1 -maxdepth 1 -exec mv -t "$PUB" -- {} +
    rm -rf -- "$dir"
}

# --- установка ---

cms_clean() { # вернуть заготовку и пустую базу; вызывать, только если содержимое поставил ws
    local d=$1
    CMS_BUSY=""
    cms_vars "$d"
    rm -rf -- "${PUB:?}" "${ROOT:?}/private/storage" "${ROOT:?}/private/drupal" "${ROOT:?}/tmp/ws-unpack" "${ROOT:?}/tmp/ws-outer"
    make_public "$d"
    db_recreate "$d" || return 1
    secret_set "$d" cms_state none cms_admin ""
}

cms_abort() { # из on_exit
    [[ -z $CMS_TMP ]] || rm -rf -- "$CMS_TMP"
    [[ -n $CMS_BUSY ]] || return 0
    warn "$CMS_BUSY: установка CMS не удалась, возвращаю пустой каталог и базу"
    cms_clean "$CMS_BUSY"
}

cms_install() {
    local d=$1 n
    cms_vars "$d"
    [[ ${SECRET[cms_state]:-none} != done ]] || return 0
    head_ "Установка ${PROFILE[$P/label]} на $d"
    is_placeholder "$PUB" || die "$d: в public уже есть файлы, CMS поверх них не ставлю"
    n=$(db_count "$d")
    [[ $n == 0 ]] || die "$d: в базе ${SITE[$d/db_name]} уже есть таблицы, CMS поверх них не ставлю"
    [[ -n ${SECRET[db_password]:-} ]] || die "$d: пароль базы неизвестен. Задать новый: ws db password $d"

    CMS_TMP=$(mktemp -d); chmod 755 "$CMS_TMP"
    # Пароль: OpenCart принимает не больше 20 символов, Joomla - не меньше 12
    secret_set "$d" cms_state installing cms_user "${SITE[$d/cms_user]}" cms_password "${SECRET[cms_password]:-$(rand_hex 9)}"
    CMS_BUSY=$d
    chmod 700 "$PUB"
    rm -f -- "$PUB/index.html"
    "cms_files_$RULES"
    export C_TITLE=${SITE[$d/cms_title]} C_USER=${SITE[$d/cms_user]} C_EMAIL=${SITE[$d/cms_email]} \
        C_PASS=${SECRET[cms_password]} C_DBPASS=${SECRET[db_password]}
    "cms_setup_$RULES"
    unset C_TITLE C_USER C_EMAIL C_PASS C_DBPASS
    n=${PROFILE[$P/installer]:-}
    [[ -z $n ]] || rm -rf -- "${PUB:?}/$n"
    [[ -s $PUB/${PROFILE[$P/config]} ]] || die "$d: установщик не создал ${PROFILE[$P/config]}, подробности: $LOG_DIR/deploy.log"
    n=$(db_count "$d")
    [[ $n != 0 ]] || die "$d: установщик не создал таблицы в базе, подробности: $LOG_DIR/deploy.log"
    site_modes "$d"
    CMS_BUSY=""
    secret_set "$d" cms_state done cms_scheme "$SCHEME"
    rm -rf -- "$CMS_TMP"; CMS_TMP=""
    CMS_CHANGED=yes
    say "${PROFILE[$P/label]} установлен. Вход: $SCHEME://$d/$(cms_admin "$d"; printf %s "$REPLY")"
    cms_probe "$d"
}

cms_probe() { # отвечают ли главная и страница входа
    local d=$1 path code port=80 auth=""
    [[ $SCHEME == http ]] || port=443
    [[ ${SITE[$d/locked]} == no ]] || auth="user = \"ws:${SECRET[http_password]:-}\""
    cms_admin "$d"
    for path in "" "$REPLY"; do
        code=$(curl -sk --noproxy '*' -m 60 -K - -o /dev/null -w '%{http_code}' --resolve "$d:$port:127.0.0.1" "$SCHEME://$d/$path" <<<"$auth") || code=000
        [[ $code =~ ^[23] ]] || warn "$d: страница /$path отвечает кодом $code. Журналы: /var/www/$d/logs, ${WEB_LOGS[${SRV[web]}]}"
    done
}

cms_deploy() {
    local d
    CMS_CHANGED=no
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        [[ ${SITE[$d/install_cms]} == no ]] || cms_install "$d"
        cms_https_sync "$d"
    done
}

cms_https_sync() { # сертификат мог появиться уже после установки
    local d=$1
    cms_vars "$d"
    [[ ${SECRET[cms_state]:-} == done && ${SECRET[cms_scheme]:-} == http && $SCHEME == https && -s $PUB/${PROFILE[$P/config]:-.} ]] || return 0
    cms_https
    secret_set "$d" cms_scheme https
    say "$d: ${PROFILE[$P/label]} переведён на https"
}

cms_cron() { # задания установленных CMS -> текст
    local d f
    for d in "${SITE_LIST[@]}"; do
        secret_load "$d"
        # Клон не должен рассылать письма и обрабатывать заказы, пока его не открыли
        [[ ${SECRET[cms_clone]:-} != yes || ${SITE[$d/locked]} == no ]] || continue
        f=cms_cron_${PROFILE[${SITE[$d/profile]}/rules]:-}
        if [[ ${SITE[$d/enabled]} == yes && -s $PREFIX/var/www/$d/public/${PROFILE[${SITE[$d/profile]}/config]:-.} ]] && declare -F "$f" >/dev/null; then
            printf '*/5 * * * * %s %s >/dev/null 2>&1\n' "${SITE[$d/user]}" "$("$f" "/usr/bin/php${SITE[$d/php]}" "/var/www/$d/public")"
        fi
    done
}

cms_reset() { # ws site reset: копия, затем пустой сайт
    local d=$1
    cms_vars "$d"
    [[ ${SECRET[cms_state]:-none} != none ]] || die "$d: CMS ставил не ws, очищать не буду"
    backup_create "$d" -before
    say "Копия: ${REPLY#"$PREFIX"}"
    cms_clean "$d"
    say "Сайт $d очищен."
}

# ===== src/deploy/db.sh =====
# Базы данных. Запросы идут через stdin: пароли не видны в ps.

declare -A DB_SVC=([mariadb]=mariadb [mysql]=mysql [postgresql]=postgresql)

# MariaDB и MySQL вместе не ставятся, язык запросов у них здесь общий
sql() { if has_item "${SRV[db]}" mysql; then mysql --batch --skip-column-names; else mariadb --batch --skip-column-names; fi; }
pg() { ( cd / && exec runuser -u postgres -- psql -X -q -A -t -v ON_ERROR_STOP=1 -d "${1:-postgres}" ); } # pg [БАЗА]

# Какой PostgreSQL ставит система; у профиля может быть свой минимум (pg_min)
declare -A OS_PG=([ubuntu:24.04]=16 [ubuntu:26.04]=18 [debian:13]=17)

db_check() { # для deploy_check
    local d min have=${OS_PG[$(os_field ID):$(os_field VERSION_ID)]:-}
    for d in "${SITE_LIST[@]}"; do
        min=${PROFILE[${SITE[$d/profile]}/pg_min]:-}
        [[ ${SITE[$d/db]} == postgresql && -n $min && -n $have ]] || continue
        (( have >= min )) || bad "$d: ${PROFILE[${SITE[$d/profile]}/label]} требует PostgreSQL от $min, а в этой системе $have. Подойдёт MariaDB"
    done
    if has_item "${SRV[db]}" mysql && [[ $(os_field ID) == debian ]]; then
        bad "MySQL: в Debian нет такого пакета. Выберите MariaDB: она подходит всем CMS из списка"
    fi
}

db_deploy() {
    local d e
    for e in ${SRV[db]//,/ }; do
        [[ $e != none ]] || continue
        svc_active "${DB_SVC[$e]}" || run_cmd "запуск ${LABEL[$e]}" systemctl enable --now "${DB_SVC[$e]}"
        if [[ $e == postgresql ]]; then pg_ready; else sql_ready "$e"; fi
    done
    for d in "${SITE_LIST[@]}"; do
        case ${SITE[$d/db]} in none) ;; postgresql) pg_site "$d" ;; *) sql_site "$d" ;; esac
    done
}

db_owned() { # база есть и создана не для этого сайта - не отдаём
    local d=$1 name=${SITE[$1/db_name]}
    if [[ ${SECRET[db_name]:-} != "$name" && $name != "${SITE[$d/user]}" ]]; then
        die "$d: база $name уже есть и создана не для этого сайта. Выберите другое имя: --db-name"
    fi
}

db_new_password() { # db_new_password ДОМЕН ЕСТЬ_ЛИ_ПОЛЬЗОВАТЕЛЬ
    if [[ $2 == 0 ]]; then
        # Пароль сохраняется раньше, чем начинает действовать: при обрыве он не потеряется
        secret_set "$1" db_password "${SECRET[db_password]:-$(rand_hex 16)}"
    elif [[ -z ${SECRET[db_password]:-} ]]; then
        warn "$1: пароль базы неизвестен, оставляю прежний. Задать новый: ws db password $1"
    fi
}

db_remember() {
    local n=${SITE[$1/db_name]} u=${SITE[$1/user]}
    if [[ ${SECRET[db_name]:-}/${SECRET[db_user]:-} != "$n/$u" ]]; then secret_set "$1" db_name "$n" db_user "$u"; fi
}

# --- MariaDB и MySQL ---

sql_ready() {
    sql <<<"SELECT 1;" >/dev/null || die "нет доступа к ${LABEL[$1]} от имени root"
    case $(sql <<<"SELECT @@bind_address;") in
        127.0.0.1|localhost|::1) ;;
        *) warn "${LABEL[$1]} принимает подключения не только с этого сервера (bind-address)" ;;
    esac
}

sql_site() {
    local d=$1 name=${SITE[$1/db_name]} u=${SITE[$1/user]} db_there user_there esc
    db_there=$(sql <<<"SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$name';")
    user_there=$(sql <<<"SELECT COUNT(*) FROM mysql.user WHERE user='$u' AND host='localhost';")
    secret_load "$d"
    [[ $db_there == 0 ]] || db_owned "$d"
    db_new_password "$d" "$user_there"
    # В GRANT символ _ означает «любой символ»
    esc=${name//_/\\_}
    sql <<SQL || die "$d: не удалось создать базу"
CREATE DATABASE IF NOT EXISTS \`$name\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
$( [[ $user_there != 0 ]] || printf "CREATE USER '%s'@'localhost' IDENTIFIED BY '%s';" "$u" "${SECRET[db_password]}" )
GRANT ALL PRIVILEGES ON \`$esc\`.* TO '$u'@'localhost';
SQL
    db_remember "$d"
}

# --- PostgreSQL ---

pg_ready() {
    local i ok=no
    for (( i = 0; i < 50; i++ )); do   # служба postgresql отвечает раньше, чем запустится сам сервер
        if pg <<<"SELECT 1;" >/dev/null 2>&1; then ok=yes; break; fi
        sleep 0.2
    done
    [[ $ok == yes ]] || die "нет доступа к PostgreSQL от имени postgres"
    case $(pg <<<"SHOW listen_addresses;") in
        ""|localhost|127.0.0.1|::1) ;;
        *) warn "PostgreSQL принимает подключения не только с этого сервера (listen_addresses)" ;;
    esac
}

pg_create() { # pg_create БАЗА ВЛАДЕЛЕЦ
    # Начиная с PostgreSQL 15 создавать таблицы в схеме public может только владелец базы
    pg <<SQL
CREATE DATABASE "$1" OWNER "$2" ENCODING 'UTF8' LC_COLLATE 'C.UTF-8' LC_CTYPE 'C.UTF-8' TEMPLATE template0;
REVOKE ALL ON DATABASE "$1" FROM PUBLIC;
SQL
}

pg_site() {
    local d=$1 name=${SITE[$1/db_name]} u=${SITE[$1/user]} db_there user_there
    db_there=$(pg <<<"SELECT COUNT(*) FROM pg_database WHERE datname='$name';")
    user_there=$(pg <<<"SELECT COUNT(*) FROM pg_roles WHERE rolname='$u';")
    secret_load "$d"
    [[ $db_there == 0 ]] || db_owned "$d"
    db_new_password "$d" "$user_there"
    if [[ $user_there == 0 ]]; then
        pg <<<"CREATE ROLE \"$u\" LOGIN PASSWORD '${SECRET[db_password]}';" || die "$d: не удалось создать пользователя базы"
    fi
    if [[ $db_there == 0 ]]; then
        pg_create "$name" "$u" || die "$d: не удалось создать базу"
    else
        # Обрыв между двумя командами создания оставил бы базу открытой для других сайтов
        pg <<<"REVOKE ALL ON DATABASE \"$name\" FROM PUBLIC;" || die "$d: не удалось закрыть базу от других сайтов"
    fi
    db_remember "$d"
}

# --- общие действия с базой сайта ---

db_count() { # сколько в базе таблиц
    local n=${SITE[$1/db_name]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then
        pg "$n" <<<"SELECT COUNT(*) FROM pg_class c JOIN pg_namespace s ON s.oid=c.relnamespace WHERE c.relkind IN ('r','p') AND s.nspname NOT IN ('pg_catalog','information_schema') AND s.nspname NOT LIKE 'pg_toast%';"
    else sql <<<"SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$n';"; fi
}

db_recreate() { # пустая база вместо прежней
    local n=${SITE[$1/db_name]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then
        pg <<<"DROP DATABASE IF EXISTS \"$n\" WITH (FORCE);" && pg_create "$n" "${SITE[$1/user]}"
    else
        sql <<<"DROP DATABASE IF EXISTS \`$n\`; CREATE DATABASE \`$n\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
    fi
}

db_size() { # размер базы в мегабайтах
    local n=${SITE[$1/db_name]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then pg <<<"SELECT pg_database_size('$n') / 1048576;"
    else sql <<<"SELECT COALESCE(CEILING(SUM(data_length + index_length) / 1048576), 0) FROM information_schema.tables WHERE table_schema='$n';"; fi
}

db_dump() { db_dump_name "${SITE[$1/db]}" "${SITE[$1/db_name]}"; }
db_dump_name() { # db_dump_name СУБД БАЗА: содержимое базы в stdout
    case $1 in
        postgresql) ( cd / && exec runuser -u postgres -- pg_dump --no-owner --no-privileges "$2" ) ;;
        mysql) mysqldump --single-transaction --routines --comments --no-tablespaces "$2" ;;
        *) mariadb-dump --single-transaction --routines --comments "$2" ;;
    esac
}

db_exists() { # db_exists СУБД БАЗА: есть ли такая на сервере, даже если ws этой СУБД не управляет
    local n
    command -v "${1/postgresql/psql}" >/dev/null && svc_active "${DB_SVC[$1]}" || return 1
    case $1 in
        postgresql) n=$(pg <<<"SELECT COUNT(*) FROM pg_database WHERE datname='$2';") ;;
        *) n=$("$1" --batch --skip-column-names <<<"SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$2';") ;;
    esac
    [[ $n == 1 ]]
}

# Загрузить выгрузку из stdin: db_import ДОМЕН ПАРОЛЬ.
# Подключается пользователь базы этого сайта, и сам клиент работает не от root:
# в выгрузке могут быть команды оболочки (\!) и запросы к чужим базам.
db_import() {
    local d=$1 u=${SITE[$1/user]} n=${SITE[$1/db_name]} os=nobody conf rc=0 fix='/^(\/\*!|CREATE )/ s/DEFINER=`[^`]*`@`[^`]*`//g'
    [[ -z $(user_home "$u") ]] || os=$u
    if [[ ${SITE[$d/db]} == postgresql ]]; then
        ( cd / && PGPASSWORD=$2 exec runuser -u "$os" -- psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$u" -d "$n" -o /dev/null )
        return
    fi
    if [[ ${SITE[$d/db]} == mysql ]]; then fix+='; /^\/\*M!999999/d; /^INSERT /! s/utf8mb4_uca1400_ai_ci/utf8mb4_unicode_ci/g'
    else fix+='; /^INSERT /! s/utf8mb4_0900_ai_ci/utf8mb4_unicode_ci/g'; fi
    conf=$(mktemp)
    printf '[client]\nuser=%s\npassword=%s\nhost=localhost\ndefault-character-set=utf8mb4\n' "$u" "$2" > "$conf"
    # Владелец меняется после записи: в /tmp чужой файл на запись не откроет даже root
    chown "$os" "$conf"
    sed -E "$fix" | ( cd / && exec runuser -u "$os" -- "${SITE[$d/db]}" "--defaults-file=$conf" --batch "$n" ) || rc=1
    rm -f -- "$conf"
    return "$rc"
}

db_drop() { # удалить базу и пользователя сайта
    local n=${SITE[$1/db_name]} u=${SITE[$1/user]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then pg <<<"DROP DATABASE IF EXISTS \"$n\" WITH (FORCE);" && pg <<<"DROP ROLE IF EXISTS \"$u\";"
    else sql <<<"DROP DATABASE IF EXISTS \`$n\`; DROP USER IF EXISTS '$u'@'localhost';"; fi
}

db_temp_create() { # db_temp_create ИМЯ ПАРОЛЬ: база для проверки копии
    if [[ ${SITE[$1/db]} == postgresql ]]; then pg <<<"CREATE ROLE \"$1\" LOGIN PASSWORD '$2';" && pg_create "$1" "$1"
    else sql <<<"CREATE DATABASE \`$1\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; CREATE USER '$1'@'localhost' IDENTIFIED BY '$2'; GRANT ALL PRIVILEGES ON \`${1//_/\\_}\`.* TO '$1'@'localhost';"; fi
}
db_temp_drop() { db_drop "$1" >/dev/null; }

db_password() { # новый пароль базы по явной команде
    local d=$1 pass
    pass=$(rand_hex 16)
    case ${SITE[$d/db]} in
        none) die "у сайта $d нет базы" ;;
        postgresql) pg <<<"ALTER ROLE \"${SITE[$d/user]}\" PASSWORD '$pass';" || die "пароль не изменён" ;;
        *) sql <<<"ALTER USER '${SITE[$d/user]}'@'localhost' IDENTIFIED BY '$pass';" || die "пароль не изменён" ;;
    esac
    secret_set "$d" db_password "$pass"
}

# ===== src/deploy/deploy.sh =====
# Приведение сервера к сохранённым настройкам.
#
# Настройки сохраняются до применения. Если применение сорвалось, конфиги возвращаются,
# а настройки остаются: исправить причину и повторить (ws deploy) или отменить (ws rollback).

deploy_check() { # до вопроса «Продолжить?»: всё, что можно узнать заранее
    local d p v home
    ERRORS=()
    for v in ${SRV[php]//,/ }; do has_item "$READY_PHP,none" "$v" || bad "PHP $v: ws пока устанавливает только $READY_PHP"; done
    for d in "${SITE_LIST[@]}"; do
        p=${SITE[$d/profile]}
        [[ -n ${PROFILE[$p/rules]:-} ]] || bad "$d: у «${PROFILE[$p/label]:-}» нет правил веб-сервера"
        cms_check "$d"
        if [[ -e $PREFIX/var/www/$d ]]; then
            home=$(user_home "${SITE[$d/user]}") || home=""
            [[ $home == "/var/www/$d" ]] || bad "$d: каталог /var/www/$d уже есть и создан не через ws"
        fi
    done
    web_check
    db_check
    node_check
    fw_check
    (( ${#ERRORS[@]} == 0 )) && return 0
    for v in "${ERRORS[@]}"; do err "$v"; done
    die "применить эти настройки нельзя"
}

deploy_plan() { # что произойдёт на сервере
    local d
    packages_missing
    if (( ${#MISSING[@]} )); then
        head_ "Будут установлены пакеты"
        say "  ${MISSING[*]}"
        if need_sury && ! sury_configured; then note "Для PHP будет подключён сторонний репозиторий packages.sury.org"; fi
        if need_caddy_repo; then note "Для Caddy будет подключён его официальный репозиторий dl.cloudsmith.io"; fi
    fi
    node_missing
    [[ -z $REPLY ]] || note "Node.js ${REPLY// /, } будет загружен с nodejs.org в /opt/node"
    web_managed
    if [[ -n $REPLY && $REPLY != "${SRV[web]}" ]]; then warn "${LABEL[$REPLY]} будет остановлен, сайты прервутся на несколько секунд"; fi
    web_notes
    fw_plan
    f2b_plan
    swap_plan
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/install_cms]} == yes && ${SITE[$d/enabled]} == yes ]] || continue
        [[ -z $FILL || $d != "$DOMAIN" ]] || continue   # CMS придёт вместе с данными
        secret_load "$d"
        [[ ${SECRET[cms_state]:-none} == done ]] || say "  на $d будет установлен ${PROFILE[${SITE[$d/profile]}/label]}, последняя версия"
    done
    if any_site ssl yes; then note "Выпуск сертификатов означает согласие с условиями Let's Encrypt: https://letsencrypt.org/repository/"; fi
}

configs_write() {
    local cron
    php_write
    web_write
    node_write
    logrotate_write
    cron=$(cms_cron)
    [[ -z $cron ]] || gen_file /etc/cron.d/ws 644 "# Создано ws: планировщики CMS."$'\n'"$cron"
    # Ошибки cron отправит письмом root, если на сервере есть почта; их же показывает ws doctor
    [[ ${SRV[backup]} == none ]] || gen_file /etc/cron.d/ws-backup 644 $'# Создано ws: ночные копии сайтов.\n30 3 * * * root /usr/local/sbin/ws --yes backup create all --auto >/dev/null'
    gen_cleanup /etc/cron.d/
    if need_sury; then
        # Сторонний репозиторий тоже должен получать обновления безопасности
        gen_file /etc/apt/apt.conf.d/52ws-sury 644 'Unattended-Upgrade::Origins-Pattern:: "site=packages.sury.org";'
    fi
    if [[ ${SRV[web]} == caddy ]]; then
        gen_file /etc/apt/apt.conf.d/52ws-caddy 644 'Unattended-Upgrade::Origins-Pattern:: "origin=cloudsmith/caddy/stable";'
    fi
    if any_site ssl yes; then
        web_hook
    fi
    gen_cleanup /etc/logrotate.d/
    gen_cleanup /etc/apt/
    gen_cleanup /etc/letsencrypt/
}

logrotate_write() {
    local d out=""
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/php]} != none ]] || continue
        out+="/var/www/$d/logs/*.log {
    su ${SITE[$d/user]} ${SITE[$d/user]}
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
"
    done
    [[ -z $out ]] || gen_file /etc/logrotate.d/ws 644 "# Создано ws."$'\n'"${out%$'\n'}"
}

deploy_files_plan() { # для --dry-run
    head_ "Изменятся файлы"
    gen_begin
    configs_write
    sftp_write
    gen_cleanup /etc/php/
    gen_cleanup /etc/systemd/system/ws-app-
    (( ${#GEN_CHANGED[@]} )) || say "  нет, всё уже соответствует настройкам"
}

configs_deploy() { # все конфиги одной транзакцией
    gen_begin
    web_managed; WEB_OLD=$REPLY WEB_SWITCHED=""
    txn_begin "конфигурация серверов"
    TXN_SERVICES="" NODE_RESTORE="" NODE_STARTED="" TXN_UNDO_HOOK=services_after_undo
    configs_write
    adopt_unlink
    # Новые пулы работают до переключения веб-сервера, старые убираются после него
    php_apply
    web_apply
    node_apply
    GEN_CHANGED=()
    gen_cleanup /etc/php/
    php_apply
    sftp_write
    sftp_apply
    gen_end
    txn_discard
    TXN_UNDO_HOOK="" WEB_SWITCHED=""
    rm -f -- "$LIB_DIR/web-switch"
}

services_after_undo() { # файлы уже возвращены: вернуть и службы
    local s
    web_undo
    node_undo
    for s in $TXN_SERVICES; do systemctl reload "$s" >/dev/null 2>&1 || systemctl restart "$s" >/dev/null 2>&1 || warn "служба $s не перезапустилась"; done
}

self_install() { # чтобы дальше работала просто команда ws
    local src=${BASH_SOURCE[0]} dst=$PREFIX/usr/local/sbin/ws
    [[ -f $src && $(readlink -f "$src") != "$(readlink -f "$dst")" ]] || return 0
    if [[ -e $dst ]] && ! grep -q 'Собрано build.sh из src/' "$dst"; then warn "$dst занят другой программой"; return 0; fi
    if [[ -e $dst ]] && cmp -s "$src" "$dst"; then return 0; fi
    install -D -m 755 "$src" "$dst"
    note "Команда ws установлена в /usr/local/sbin/ws"
}

deploy() {
    local d
    take_lock
    sorted_sites
    install -d -m 755 "$LIB_DIR"
    mkdir -p "$LOG_DIR"
    : > "$LIB_DIR/pending"
    if [[ -n $FILL ]]; then fill_secrets; secret_set "$DOMAIN" fill pending; fi
    swap_deploy
    packages_deploy
    head_ "Настройка"
    self_install
    node_deploy
    db_deploy
    for d in "${SITE_LIST[@]}"; do
        user_deploy "$d"
        [[ ${SITE[$d/ssl]} == no ]] || ssl_self_signed "$d"
    done
    # До веб-сервера: пока данные не на месте, прежний сайт продолжает работать
    [[ -z $FILL ]] || fill_site "$DOMAIN"
    configs_deploy
    sftp_users
    fw_deploy
    ssl_deploy
    [[ $SSL_CHANGED == no ]] || configs_deploy
    cms_deploy
    [[ $CMS_CHANGED == no ]] || configs_deploy   # задания планировщика
    f2b_deploy
    rm -f -- "$LIB_DIR/pending"
    for d in "${SITE_LIST[@]}"; do
        secret_load "$d"
        [[ ${SECRET[fill]:-} != pending ]] || warn "$d: данные на сайт так и не перенесены, прошлая попытка оборвалась. $(fill_hint "$d")"
    done
    log_event "настройки применены"
    head_ "Готово"
    for d in "${!TOUCHED[@]}"; do
        [[ -n ${SITES[$d]:-} && ${SITE[$d/enabled]} == yes ]] || continue
        ssl_select "$d"
        say "  $d: файлы в /var/www/$d/public$([[ $CERT_KIND != self ]] || echo ', сертификат пока временный')"
        if [[ ${SITE[$d/node]} != none ]]; then note "после загрузки приложения: ws app install $d (зависимости и запуск) или ws app restart $d"; fi
        [[ ${SITE[$d/locked]} == no ]] || note "сайт закрыт паролем до команды: ws site open $d"
        note "пароли: ws site access $d"
    done
}

# ===== src/deploy/fail2ban.sh =====
# fail2ban: блокировка адресов, с которых подбирают пароли.
# ssh - только SSH и SFTP, all - ещё вход на закрытые сайты и в админки, где попытку входа видно по адресу.

F2B_JAIL=/etc/fail2ban/jail.d/ws.conf
F2B_LOGIN=/etc/fail2ban/filter.d/ws-login.conf
F2B_AUTH=/etc/fail2ban/filter.d/ws-auth.conf

f2b_logs() { # f2b_logs login|auth: журналы сайтов, по одному в строке
    local d dir f
    [[ ${SRV[web]} != none ]] || return 0
    dir=/var/log/${WEB_SVC[${SRV[web]}]}
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        if [[ $1 == login ]]; then
            # У Joomla, MODX и PrestaShop вход не отличить от обычной работы в админке
            case ${PROFILE[${SITE[$d/profile]}/rules]} in wordpress|opencart|drupal) f=$dir/$d.access.log ;; *) continue ;; esac
        else
            [[ ${SITE[$d/locked]} == yes && ${SRV[web]} != caddy ]] || continue
            f=$dir/$d.error.log
        fi
        # Без файла журнала fail2ban не запустится, и SSH останется без защиты
        [[ ! -f $PREFIX$f ]] || printf '%s\n' "$f"
    done
}

f2b_section() { # f2b_section ФИЛЬТР ЖУРНАЛЫ
    printf '\n[%s]\nenabled = true\nfilter = %s\nbackend = polling\nlogpath = %s\nport = http,https\nbanaction = nftables[type=multiport]\nmaxretry = 10\nfindtime = 10m\nbantime = 1h\n' \
        "$1" "$1" "${2//$'\n'/$'\n'          }"
}

f2b_jail() {
    local logs
    printf '# Создано ws. Свои настройки: /etc/fail2ban/jail.local, они важнее.\n[sshd]\nenabled = true\nbackend = systemd\n'
    # Порт SSH может быть любым, поэтому адрес блокируется на всех
    printf 'banaction = nftables[type=allports]\nmaxretry = 5\nfindtime = 10m\nbantime = 1h\nbantime.increment = true\nbantime.maxtime = 1w\n'
    [[ ${SRV[fail2ban]} == all ]] || return 0
    logs=$(f2b_logs login); [[ -z $logs ]] || f2b_section ws-login "$logs"
    logs=$(f2b_logs auth); [[ -z $logs ]] || f2b_section ws-auth "$logs"
}

f2b_filter_login() {
    # WordPress: запись, закрытая паролем, отправляется на тот же адрес с action=postpass
    local url='/+(?:wp-login\.php(?!\?action=postpass)|\S*index\.php\?\S*route=(?:common|account)/login|(?:[a-z-]{2,7}/)?user/login)'
    printf '# Создано ws. Считаются все попытки входа, удачные тоже.\n[Definition]\n'
    if [[ ${SRV[web]} == caddy ]]; then
        # Заголовки запроса идут в строке позже, поэтому подделать адрес через них нельзя
        printf 'failregex = ^\\{"level":"\\w+",.{0,200}?"request":\\{"remote_ip":"<HOST>","remote_port":"\\d+",(?:"client_ip":"[^"]*",)?"proto":"[^"]*","method":"POST","host":"[^"]*","uri":"%s\n' "$url"
        printf 'datepattern = "ts":{EPOCH}\n'
    else printf 'failregex = ^<HOST> \\S+ \\S+ \\[[^\\]]*\\] "POST %s\n' "$url"; fi
}

f2b_filter_auth() {
    printf '# Создано ws.\n[Definition]\n'
    printf 'failregex = ^\\s*\\[error\\] \\d+#\\d+: \\*\\d+ user "[^"]*":? (?:password mismatch|was not found in "[^"]*"), client: <HOST>, server:\n'
    printf '            ^\\s*\\[[^\\]]*\\]\\s*\\[auth_basic:error\\] \\[pid \\d+(?::tid \\d+)?\\] \\[client <HOST>(?::\\d+)?\\] AH0161[78]: \n'
}

f2b_put() { # f2b_put ПУТЬ СОДЕРЖИМОЕ (пусто - удалить); прежнее запоминается
    local full=$PREFIX$1 old=""
    if [[ -f $full ]]; then read_file "$full"; old=$REPLY; fi
    [[ $old != "${2:+$2$'\n'}" ]] || return 0
    F2B_OLD[$1]=$old F2B_CHANGED=yes
    f2b_write "$full" "${2:+$2$'\n'}"
}
f2b_write() {
    if [[ -z $2 ]]; then rm -f -- "$1"; return 0; fi
    mkdir -p "${1%/*}"
    printf '%s' "$2" > "$1.ws-new"; chmod 644 "$1.ws-new"; mv -f -- "$1.ws-new" "$1"
}

f2b_plan() {
    [[ ${ORIG_SRV[fail2ban]:-none} != "${SRV[fail2ban]}" ]] || return 0
    case ${SRV[fail2ban]} in
        none) note "fail2ban останется установленным с настройками системы. Выключить: systemctl disable --now fail2ban" ;;
        ssh) say "  fail2ban: 5 неверных паролей SSH или SFTP за 10 минут - блокировка адреса на час, дальше дольше" ;;
        all)
            say "  fail2ban: блокировка за подбор паролей SSH, SFTP, закрытых сайтов и входа в WordPress, OpenCart и Drupal"
            warn "если сайты работают через Cloudflare или другой прокси, выберите fail2ban = ssh: иначе заблокируется сам прокси" ;;
    esac
}

f2b_deploy() { # после веб-сервера: журналы сайтов уже созданы
    local text p
    declare -gA F2B_OLD=()
    F2B_CHANGED=no
    command -v fail2ban-client >/dev/null || return 0
    if [[ ${SRV[fail2ban]} == none ]]; then
        for p in "$F2B_JAIL" "$F2B_LOGIN" "$F2B_AUTH"; do f2b_put "$p" ""; done
    else
        text=$(f2b_jail); f2b_put "$F2B_JAIL" "$text"
        text=""; [[ ${SRV[fail2ban]} != all ]] || text=$(f2b_filter_login); f2b_put "$F2B_LOGIN" "$text"
        text=""; [[ ${SRV[fail2ban]} != all ]] || text=$(f2b_filter_auth); f2b_put "$F2B_AUTH" "$text"
    fi
    if [[ $F2B_CHANGED == no ]] && { [[ ${SRV[fail2ban]} == none ]] || svc_active fail2ban; }; then return 0; fi
    if [[ ${SRV[fail2ban]} == none ]] && ! svc_active fail2ban; then return 0; fi
    # Блокировки хранятся в базе fail2ban и перезапуск переживают
    if try_cmd "проверка fail2ban" fail2ban-client -t && try_cmd "автозапуск fail2ban" systemctl enable fail2ban \
        && try_cmd "перезапуск fail2ban" systemctl restart fail2ban; then
        [[ ${SRV[fail2ban]} == none ]] || say "fail2ban работает"
        return 0
    fi
    for p in "${!F2B_OLD[@]}"; do f2b_write "$PREFIX$p" "${F2B_OLD[$p]}"; done
    try_cmd "перезапуск fail2ban" systemctl restart fail2ban || true
    warn "fail2ban не принял настройки, возвращены прежние. Подробности: $LOG_DIR/deploy.log"
}

# ===== src/deploy/firewall.sh =====
# Файрвол ufw. Включается только по настройке firewall = ufw, порт SSH открывается до включения.

ufw_active() { # без LC_ALL ufw отвечает на языке системы
    local s
    command -v ufw >/dev/null || return 1
    s=$(LC_ALL=C ufw status 2>/dev/null) || return 1
    [[ $s == *"Status: active"* ]]
}

fw_other() { # другой работающий файрвол -> REPLY (пусто - нет)
    REPLY=""
    # Пакет ufw вытесняет netfilter-persistent вместе с его правилами
    pkgs_installed iptables-persistent netfilter-persistent
    if [[ $REPLY == *persistent* ]]; then REPLY="iptables (netfilter-persistent)"; return 0; fi
    REPLY=""
    if svc_active firewalld; then REPLY=firewalld; elif svc_active nftables; then REPLY=nftables; fi
}

fw_check() {
    [[ ${SRV[firewall]} == ufw ]] && ! ufw_active || return 0
    fw_other
    [[ -z $REPLY ]] || ERRORS+=("уже работает другой файрвол: $REPLY. Настройте порты в нём и оставьте firewall = none")
}

listen_ports() { # listen_ports t|u: внешние порты, строки «порт процесс»
    command -v ss >/dev/null || return 0
    ss -H "-l${1}np" 2>/dev/null | awk '{
        a = $4; p = a; sub(/.*:/, "", p); sub(/:[^:]*$/, "", a); sub(/%.*/, "", a)
        if (a ~ /^127\./ || a == "[::1]" || a ~ /^\[::ffff:127\./ || p !~ /^[0-9]+$/) next
        n = $0; if (n ~ /\(\("/) { sub(/.*\(\("/, "", n); sub(/".*/, "", n) } else n = "?"
        print p, n }' | sort -un || true
}

ssh_ports() { # все порты, по которым сейчас или после перезапуска доступен SSH -> SSH_PORTS
    local p list
    SSH_PORTS=()
    install -d -m 755 "$PREFIX/run/sshd" 2>/dev/null || true   # без него sshd -T не работает
    list=$({
        sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }'
        listen_ports t | awk '$2 == "sshd" || $2 == "dropbear" { print $1 }'
        # В Ubuntu порт может держать systemd, а не sshd
        if svc_active ssh.socket; then systemctl show -p Listen ssh.socket | grep -oE '[0-9]+ \(Stream\)' | cut -d' ' -f1; fi
        # Порт этого подключения; sudo эту переменную обычно убирает
        awk '{ print $4 }' <<<"${SSH_CONNECTION:-}"
    } || true)
    for p in $(sort -un <<<"$list"); do
        if [[ $p =~ ^[0-9]{1,5}$ ]] && (( p > 0 && p < 65536 )); then SSH_PORTS+=("$p"); fi
    done
}

fw_plan() { # что изменится, до подтверждения
    local proto p name extra="" web=""
    if [[ ${SRV[firewall]} == none ]]; then
        if [[ ${ORIG_SRV[firewall]:-none} == ufw ]] && ufw_active; then note "Файрвол ufw останется включённым. Выключить: ufw disable"; fi
        return 0
    fi
    ! ufw_active || return 0
    ssh_ports
    (( ${#SSH_PORTS[@]} )) || { warn "порт SSH определить не удалось, поэтому файрвол не будет включён"; return 0; }
    [[ ${SRV[web]} == none ]] || web=", 80, 443"
    p="${SSH_PORTS[*]}"
    head_ "Файрвол"
    say "  будет включён ufw, снаружи останутся порты: SSH ${p// /, }$web"
    for proto in t u; do
        while read -r p name; do
            [[ -n $p ]] || continue
            if [[ $proto == t ]]; then
                [[ " ${SSH_PORTS[*]} " != *" $p "* ]] || continue
                [[ ${SRV[web]} == none || ( $p != 80 && $p != 443 ) ]] || continue
            else [[ $p != 68 && $p != 546 ]] || continue; fi   # DHCP ufw пропускает сам
            extra+="${extra:+, }$p/${proto}"; extra=${extra/%\/t//tcp}; extra=${extra/%\/u//udp}
            [[ $name == "?" ]] || extra+=" ($name)"
        done < <(listen_ports "$proto")
    done
    [[ -z $extra ]] || warn "сейчас слушают и снаружи закроются: $extra. Нужный порт откройте заранее: ufw allow ПОРТ"
}

fw_deploy() {
    local p added
    command -v ufw >/dev/null || return 0
    if ufw_active; then fw_web_ports; return 0; fi
    [[ ${SRV[firewall]} == ufw ]] || return 0
    head_ "Файрвол"
    ssh_ports
    if (( ${#SSH_PORTS[@]} == 0 )); then
        warn "порт SSH определить не удалось, файрвол не включён, чтобы не закрыть доступ. Включите сами: ufw allow ПОРТ/tcp, затем ufw enable"
        return 0
    fi
    # Запрет, записанный раньше, сработает прежде нашего разрешения
    added=$(LC_ALL=C ufw show added 2>/dev/null) || added=""
    if grep -Eq '^ufw (route )?(insert [0-9]+ )?(deny|reject)' <<<"$added"; then
        warn "в ufw уже есть запрещающие правила, файрвол не включён, чтобы не закрыть доступ по SSH. Проверьте их: ufw show added, затем ufw enable"
        return 0
    fi
    for p in "${SSH_PORTS[@]}"; do run_cmd "порт SSH $p в файрволе" ufw allow "$p/tcp"; done
    fw_web_ports
    added=$(LC_ALL=C ufw show added 2>/dev/null) || added=""
    for p in "${SSH_PORTS[@]}"; do
        grep -Eq "^ufw allow $p/tcp( |\$)" <<<"$added" || { warn "правило для порта SSH $p не сохранилось, файрвол не включён"; return 0; }
    done
    # В некоторых контейнерах ufw не работает: сайты из-за этого останавливать не нужно
    if ( umask 022; ufw --force enable ) >>"$LOG_DIR/deploy.log" 2>&1 </dev/null && ufw_active; then
        p="${SSH_PORTS[*]}"
        say "Файрвол включён, SSH открыт на порту ${p// /, }"
        note "Не закрывая это подключение, проверьте вход по SSH в новом окне. Если не получается: ufw disable"
    else
        ufw --force disable >>"$LOG_DIR/deploy.log" 2>&1 </dev/null || true
        warn "ufw не включился, сервер работает без файрвола. Подробности: $LOG_DIR/deploy.log"
    fi
}

fw_web_ports() {
    [[ ${SRV[web]} != none ]] || return 0
    run_cmd "порт 80 в файрволе" ufw allow 80/tcp
    run_cmd "порт 443 в файрволе" ufw allow 443/tcp
}

# ===== src/deploy/nginx.sh =====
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

# ===== src/deploy/node.sh =====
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
            run_cmd "запуск $d" systemctl restart "$u"
        elif app_ready "$d" && ! svc_active "$u"; then
            run_cmd "запуск $d" systemctl restart "$u"
        fi
    done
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

# ===== src/deploy/packages.sh =====
# Пакеты.

# Что уже умеет устанавливать эта версия
READY_WEB="nginx,apache,caddy"
READY_DB="mariadb,mysql,postgresql"
READY_PHP="8.3,8.4,8.5"
READY_CMS_INSTALL=yes

PHP_EXT="mysql gd xml mbstring zip curl intl bcmath soap imagick"
declare -A OS_PHP=([ubuntu:24.04]=8.3 [ubuntu:26.04]=8.5 [debian:13]=8.4)
APT=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -y -o DPkg::Lock::Timeout=600
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

os_field() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$SYSROOT/etc/os-release" 2>/dev/null || true; }

need_sury() { # нужна ли версия PHP, которой нет в системе
    local v native
    native=${OS_PHP[$(os_field ID):$(os_field VERSION_ID)]:-}
    for v in ${SRV[php]//,/ }; do [[ $v == none || $v == "$native" ]] || return 0; done
    return 1
}

any_site() { # any_site ключ значение: есть ли такой включённый сайт
    local d
    for d in "${!SITES[@]}"; do
        if [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/$1]} == "$2" ]]; then return 0; fi
    done
    return 1
}

packages_missing() { # -> MISSING
    local v e p
    local -a need=(ca-certificates curl openssl)
    MISSING=()
    [[ ${SRV[web]} == none ]] || need+=("${WEB_SVC[${SRV[web]}]}")
    [[ ${SRV[web]} == none && ${SRV[php]} == none ]] || need+=(logrotate)
    ! has_item "${SRV[db]}" mariadb || need+=(mariadb-server)
    ! has_item "${SRV[db]}" mysql || need+=(mysql-server)
    ! has_item "${SRV[db]}" postgresql || need+=(postgresql)
    ! any_site ssl yes || need+=(certbot bind9-dnsutils iproute2)
    ! any_site install_cms yes || need+=(unzip)
    [[ ${SRV[php]} == none && ${SRV[backup]} == none ]] || need+=(cron)
    [[ ${SRV[firewall]} != ufw ]] || need+=(ufw)
    # Правила nftables действуют и вместе с ufw
    [[ ${SRV[fail2ban]} == none ]] || need+=(fail2ban nftables python3-systemd)
    for v in ${SRV[php]//,/ }; do
        [[ $v != none ]] || continue
        need+=("php$v-fpm" "php$v-cli")
        for e in $PHP_EXT $(! has_item "${SRV[db]}" postgresql || echo pgsql); do need+=("php$v-$e"); done
    done
    pkgs_installed "${need[@]}"
    for p in "${need[@]}"; do [[ $REPLY == *" $p "* ]] || MISSING+=("$p"); done
}

sury_configured() { grep -rqs 'packages\.sury\.org/php' "$PREFIX/etc/apt/sources.list" "$PREFIX/etc/apt/sources.list.d"; }

caddy_repo() { grep -rqs 'dl\.cloudsmith\.io/public/caddy/stable' "$PREFIX/etc/apt/sources.list" "$PREFIX/etc/apt/sources.list.d"; }
need_caddy_repo() { [[ ${SRV[web]} == caddy && " ${MISSING[*]} " == *" caddy "* ]] && ! caddy_repo; }

caddy_repo_add() { # в Ubuntu и Debian лежат старые версии Caddy
    local key=/usr/share/keyrings/ws-caddy.asc
    run_cmd "подготовка репозитория Caddy" "${APT[@]}" install ca-certificates curl
    mkdir -p "$PREFIX/usr/share/keyrings" "$PREFIX/etc/apt/sources.list.d"
    run_cmd "ключ репозитория Caddy" curl -fsSL --retry 3 --proto '=https' -o "$PREFIX$key" https://dl.cloudsmith.io/public/caddy/stable/gpg.key
    chmod 644 "$PREFIX$key"
    printf 'Types: deb\nURIs: https://dl.cloudsmith.io/public/caddy/stable/deb/debian\nSuites: any-version\nComponents: main\nSigned-By: %s\n' "$key" \
        > "$PREFIX/etc/apt/sources.list.d/ws-caddy.sources"
    chmod 644 "$PREFIX/etc/apt/sources.list.d/ws-caddy.sources"
    apt_update
}

apt_update() {
    local i
    # Список пакетов может быть занят автообновлением
    for i in 1 2 3; do
        if ( umask 022; "${APT[@]}" update ) >>"$LOG_DIR/deploy.log" 2>&1 </dev/null; then return 0; fi
        (( i == 3 )) || sleep "${WS_RETRY_WAIT:-10}"
    done
    die "не удалось обновить список пакетов, подробности: $LOG_DIR/deploy.log"
}

packages_deploy() {
    local tmp p
    packages_missing
    (( ${#MISSING[@]} )) || return 0
    head_ "Установка пакетов (может занять несколько минут)"
    mkdir -p "$LOG_DIR"
    apt_update
    if need_sury && ! sury_configured; then
        run_cmd "подготовка репозитория PHP" "${APT[@]}" install ca-certificates curl
        tmp=$(mktemp -d)
        run_cmd "ключ packages.sury.org" curl -fsSL --retry 3 -o "$tmp/keyring.deb" \
            https://packages.sury.org/debsuryorg-archive-keyring.deb
        run_cmd "установка ключа packages.sury.org" dpkg -i "$tmp/keyring.deb"
        rm -rf -- "$tmp"
        mkdir -p "$PREFIX/etc/apt/sources.list.d"
        printf 'Types: deb\nURIs: https://packages.sury.org/php/\nSuites: %s\nComponents: main\nSigned-By: /usr/share/keyrings/debsuryorg-archive-keyring.gpg\n' \
            "$(os_field VERSION_CODENAME)" > "$PREFIX/etc/apt/sources.list.d/ws-sury-php.sources"
        chmod 644 "$PREFIX/etc/apt/sources.list.d/ws-sury-php.sources"
        apt_update
    fi
    ! need_caddy_repo || caddy_repo_add
    # Пакет сразу запускает веб-сервер со штатной страницей, а порт ещё может держать прежний
    for p in "${MISSING[@]}"; do
        case $p in nginx|apache2|caddy) run_cmd "запрет автозапуска $p" systemctl mask "$p" ;; esac
    done
    run_cmd "установка пакетов" "${APT[@]}" install "${MISSING[@]}"
    say "Установлено: ${MISSING[*]}"
}

# ===== src/deploy/sftp.sh =====
# SFTP: пользователь сайта видит только каталог своего сайта и не получает консоль.

SFTP_GROUP=ws-sftp
SSHD_CONF=/etc/ssh/sshd_config.d/50-ws-sftp.conf

sftp_write() {
    if any_sftp && command -v sshd >/dev/null; then
        gen_file "$SSHD_CONF" 644 "# Создано ws. Действует только на группу $SFTP_GROUP.
Match Group $SFTP_GROUP
    ChrootDirectory %h
    ForceCommand internal-sftp -u 0027 -d /public
    PasswordAuthentication yes
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
Match all"
    fi
    gen_cleanup /etc/ssh/
}

any_sftp() {
    local d
    for d in "${SITE_LIST[@]}"; do [[ ${SITE[$d/sftp]} != yes ]] || return 0; done
    return 1
}

sftp_apply() {
    gen_changed /etc/ssh/ || return 0
    # При запуске sshd через сокет каталога может ещё не быть, а проверка его требует
    install -d -m 755 "$PREFIX/run/sshd"
    run_cmd "проверка настроек SSH" sshd -t
    TXN_SERVICES+=" ssh"
    # Через ssh.socket служба может быть ещё не запущена: тогда она прочитает настройки сама
    if svc_active ssh; then run_cmd "перезагрузка настроек SSH" systemctl reload ssh; fi
}

sftp_users() { # состав группы и пароли
    local d u want=" " member eff
    if ! any_sftp && ! getent group "$SFTP_GROUP" >/dev/null; then return 0; fi
    if ! command -v sshd >/dev/null; then warn "SSH-сервер не установлен, SFTP не настроен"; return 0; fi
    getent group "$SFTP_GROUP" >/dev/null || run_cmd "группа $SFTP_GROUP" groupadd --system "$SFTP_GROUP"
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/sftp]} == yes ]] || continue
        u=${SITE[$d/user]} want+="$u "
        if [[ ",$(getent group "$SFTP_GROUP" | cut -d: -f4)," == *",$u,"* ]]; then continue; fi
        # Сначала ограничения (группа), потом пароль
        run_cmd "SFTP для $d" usermod -aG "$SFTP_GROUP" "$u"
        sftp_password "$d"
        eff=$(sshd -T -C "user=$u,host=localhost,addr=127.0.0.1" 2>/dev/null) || eff=""
        if ! grep -qx "forcecommand internal-sftp -u 0027 -d /public" <<<"$eff"; then
            run_cmd "отключение SFTP для $d" usermod -L "$u"
            run_cmd "отключение SFTP для $d" gpasswd -d "$u" "$SFTP_GROUP"
            warn "$d: SSH не применяет ограничения (нет строки Include в /etc/ssh/sshd_config?), SFTP отключён"
        elif grep -Eq '^allow(users|groups) ' <<<"$eff"; then
            warn "$d: в настройках SSH есть AllowUsers или AllowGroups, добавьте туда $u"
        fi
    done
    for member in $(getent group "$SFTP_GROUP" | cut -d: -f4 | tr ',' ' '); do
        [[ $want != *" $member "* ]] || continue
        run_cmd "отключение SFTP для $member" usermod -L "$member"
        run_cmd "отключение SFTP для $member" gpasswd -d "$member" "$SFTP_GROUP"
    done
}

sftp_password() { # sftp_password ДОМЕН [new]
    local d=$1
    secret_load "$d"
    if [[ ${2:-} == new || -z ${SECRET[sftp_password]:-} ]]; then secret_set "$d" sftp_password "$(rand_hex 12)"; fi
    chpasswd <<<"${SITE[$d/user]}:${SECRET[sftp_password]}" || die "$d: пароль SFTP не установлен"
}

# ===== src/deploy/sites.sh =====
# Пользователи и каталоги сайтов, пулы PHP.

user_home() { getent passwd "$1" | cut -d: -f6; }

make_public() { # каталог сайта с заготовкой
    local d=$1 u=${SITE[$1/user]} full=$PREFIX/var/www/$1
    # Собирается в стороне, чтобы прерванный запуск не оставил половину
    rm -rf -- "$full/.new"
    mkdir -p "$full/.new"
    printf '<!doctype html><meta charset="utf-8"><title>%s</title><p>Сайт %s подготовлен. Загрузите файлы в каталог public.</p>\n' \
        "$d" "$d" > "$full/.new/index.html"
    chmod 640 "$full/.new/index.html"; chmod 750 "$full/.new"
    run_cmd "владелец /var/www/$d/public" chown -R "$u:$u" "$full/.new"
    mv -T -- "$full/.new" "$full/public"
}

user_deploy() {
    local d=$1 u=${SITE[$1/user]} dir=/var/www/$1 full=$PREFIX/var/www/$1 home new=no web
    home=$(user_home "$u") || home=""
    if [[ -z $home ]]; then
        [[ ! -e $full ]] || die "$dir уже существует и создан не через ws, не трогаю"
        run_cmd "пользователь $u" useradd --system --user-group --no-create-home --home-dir "$dir" \
            --shell /usr/sbin/nologin "$u"
    elif [[ $home != "$dir" ]]; then
        die "пользователь $u уже есть и относится к $home"
    fi
    # Корень сайта принадлежит root: это требование SFTP и защита от подмены каталогов
    run_cmd "каталог $dir" install -d -m 755 -o root -g root "$full"
    [[ -d $full/public ]] || new=yes
    [[ $new == no ]] || make_public "$d"
    run_cmd "права $dir/public" install -d -m 750 -o "$u" -g "$u" "$full/public"
    run_cmd "права служебных каталогов $dir" install -d -m 700 -o "$u" -g "$u" "$full/private" "$full/tmp" "$full/logs"
    [[ ${SRV[web]} != none ]] || return 0
    web_user; web=$REPLY
    # Сокеты PHP принадлежат группе www-data
    if [[ $web != www-data && " $(id -nG "$web") " != *" www-data "* ]]; then run_cmd "доступ $web к PHP" usermod -aG www-data "$web"; WEB_FORCE=yes; fi
    if [[ " $(id -nG "$web") " != *" $u "* ]]; then
        run_cmd "доступ веб-сервера к $dir" usermod -aG "$u" "$web"
        WEB_FORCE=yes   # рабочие процессы должны получить новую группу
    fi
}

# --- PHP ---

php_children() { # процессов на сайт: по памяти и числу сайтов -> REPLY
    local mem=1024 n=0 d
    if [[ -r $SYSROOT/proc/meminfo ]]; then mem=$(awk '$1=="MemTotal:"{print int($2/1024)}' "$SYSROOT/proc/meminfo"); fi
    for d in "${!SITES[@]}"; do [[ ${SITE[$d/php]} == none || ${SITE[$d/enabled]} == no ]] || n=$((n + 1)); done
    REPLY=$(( (mem - 600) * 6 / 10 / 80 / (n > 0 ? n : 1) ))
    if (( REPLY < 4 )); then REPLY=4; elif (( REPLY > 40 )); then REPLY=40; fi
}

php_pool() { # php_pool ДОМЕН -> текст
    local d=$1 u=${SITE[$1/user]} v=${SITE[$1/php]} dir=/var/www/$1 custom=$ETC_DIR/custom/$1.php.conf
    local mem=${PROFILE[${SITE[$1/profile]}/memory]:-256}
    php_children
    put <<CONF
; Создано ws. Свои дополнения: /etc/ws/custom/$d.php.conf
[$u]
user = $u
group = $u
listen = /run/php/$u-$v.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = ondemand
pm.max_children = $REPLY
pm.process_idle_timeout = 30s
pm.max_requests = 500
security.limit_extensions = .php
php_admin_value[memory_limit] = ${mem}M
php_admin_value[upload_max_filesize] = 64M
php_admin_value[post_max_size] = 64M
php_admin_value[max_execution_time] = 120
php_admin_value[max_input_vars] = 5000
php_admin_flag[expose_php] = off
php_admin_flag[display_errors] = off
php_admin_flag[log_errors] = on
php_value[error_log] = $dir/logs/php-error.log
php_admin_value[sys_temp_dir] = $dir/tmp
php_admin_value[upload_tmp_dir] = $dir/tmp
php_value[session.save_path] = $dir/tmp
php_value[session.gc_probability] = 1
php_value[session.gc_divisor] = 1000
CONF
    [[ ! -f $custom ]] || cat -- "$custom"
}

php_write() {
    local d text
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/php]} != none ]] || continue
        text=$(php_pool "$d")
        gen_file "/etc/php/${SITE[$d/php]}/fpm/pool.d/${SITE[$d/user]}.conf" 644 "$text"
    done
}

php_apply() { # проверить и перечитать версии, где что-то изменилось
    local v d i sock
    for v in 7.4 8.0 8.1 8.2 8.3 8.4 8.5 8.6; do
        [[ -d $PREFIX/etc/php/$v/fpm ]] || continue
        if ! gen_changed "/etc/php/$v/"; then
            # Нужная версия должна работать, даже если настройки не менялись
            if ! has_item "${SRV[php]}" "$v" || svc_active "php$v-fpm"; then continue; fi
        fi
        if ! compgen -G "$PREFIX/etc/php/$v/fpm/pool.d/*.conf" >/dev/null; then
            # Без единого пула PHP-FPM не запускается
            run_cmd "отключение PHP $v" systemctl disable --now "php$v-fpm"
            continue
        fi
        run_cmd "проверка настроек PHP $v" "php-fpm$v" -t
        TXN_SERVICES+=" php$v-fpm"
        svc_reload "php$v-fpm"
    done
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/php]} != none ]] || continue
        sock=/run/php/${SITE[$d/user]}-${SITE[$d/php]}.sock
        for (( i = 0; i < 50; i++ )); do [[ ! -e $PREFIX$sock ]] || break; sleep 0.1; done
        [[ -e $PREFIX$sock ]] || die "$d: PHP не создал $sock"
    done
}

# ===== src/deploy/ssl.sh =====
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
    [[ -n $ips ]] || { REASON="нет записи A или AAAA"; return 1; }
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

# ===== src/deploy/swap.sh =====
# Файл подкачки. Включается своей службой systemd, /etc/fstab не меняется:
# ошибка в нём может помешать серверу загрузиться.

SWAP_UNIT=var-lib-ws-swapfile.swap   # имя обязано совпадать с путём /var/lib/ws/swapfile

swap_size_mb() { # 2G или 512M -> REPLY в МБ
    [[ $1 =~ ^([1-9][0-9]{0,5})([GM])$ ]] || return 1
    REPLY=${BASH_REMATCH[1]}
    [[ ${BASH_REMATCH[2]} == M ]] || REPLY=$((REPLY * 1024))
}

swap_have() { # размер нашего файла в МБ, 0 - нет -> REPLY
    REPLY=0
    [[ ! -f $LIB_DIR/swapfile ]] || REPLY=$(( $(stat -c %s -- "$LIB_DIR/swapfile") / 1048576 ))
}
swap_on() { grep -q "^$LIB_DIR/swapfile[[:space:]]" "$SYSROOT/proc/swaps" 2>/dev/null; }
swap_other() { # подкачка, созданная не ws, в МБ -> REPLY
    REPLY=$(awk -v f="$LIB_DIR/swapfile" 'NR > 1 && $1 != f { s += $3 } END { print int(s / 1024) }' "$SYSROOT/proc/swaps" 2>/dev/null) || REPLY=0
}
swap_free() { # свободное место там, где будет файл -> REPLY
    local dir=$LIB_DIR
    while [[ ! -d $dir ]]; do dir=${dir%/*}; dir=${dir:-/}; done
    REPLY=$(df -Pm "$dir" | awk 'NR == 2 { print $4 }')
}

swap_want() { # нужный размер в МБ -> REPLY
    local have
    case ${SRV[swap]} in
        none) REPLY=0 ;;
        auto)
            swap_have; have=$REPLY
            (( have == 0 )) || return 0
            swap_other
            if (( REPLY > 0 )); then REPLY=0; return 0; fi
            swap_free
            # Диск важнее: заполненный остановит базы и сайты
            if (( REPLY >= 8192 )); then REPLY=2048; elif (( REPLY >= 4096 )); then REPLY=1024; else REPLY=0; fi ;;
        *) swap_size_mb "${SRV[swap]}" ;;
    esac
}

swap_plan() { # до подтверждения
    local want have
    swap_have; have=$REPLY
    swap_want; want=$REPLY
    if (( want == have )); then
        [[ ${SRV[swap]} != auto || $want != 0 ]] || { swap_other; if (( REPLY )); then note "Подкачка уже есть ($REPLY МБ), файл swap не нужен"; else warn "мало места на диске, файл подкачки не будет создан"; fi; }
        return 0
    fi
    if (( want )); then say "  файл подкачки (swap): $want МБ в /var/lib/ws/swapfile"; else say "  файл подкачки (swap) будет отключён и удалён"; fi
}

swap_remove() {
    local unit=$PREFIX/etc/systemd/system/$SWAP_UNIT
    # Не хватит памяти - ядро откажет, и подкачка останется как была
    if swap_on && ! try_cmd "отключение подкачки" swapoff "$LIB_DIR/swapfile"; then
        warn "подкачка сейчас занята, отключить её нельзя: не хватит памяти. Повторите позже: ws deploy"
        return 1
    fi
    if [[ -f $unit ]]; then
        try_cmd "отключение службы подкачки" systemctl disable "$SWAP_UNIT" || true
        rm -f -- "$unit"
        try_cmd "список служб" systemctl daemon-reload || true
    fi
    rm -f -- "${LIB_DIR:?}/swapfile"
}

swap_deploy() { # до установки пакетов: на маленьком сервере им самим не хватает памяти
    local want have file=$LIB_DIR/swapfile
    swap_have; have=$REPLY
    swap_want; want=$REPLY
    if (( want == 0 && have == 0 )); then return 0; fi
    if (( want == have )) && swap_on; then return 0; fi
    head_ "Подкачка (swap)"
    if (( want == 0 )); then
        if swap_remove; then say "Файл подкачки удалён"; fi
        return 0
    fi
    if systemd-detect-virt --container --quiet >/dev/null 2>&1; then
        warn "сервер работает в контейнере, подкачкой управляет хостер. Файл не создан"; return 0
    fi
    case $(stat -f -c %T -- "$LIB_DIR") in
        ext2/ext3|xfs) ;;
        *) warn "файл подкачки поддерживается только на ext4 и xfs, здесь $(stat -f -c %T -- "$LIB_DIR"). Не создан"; return 0 ;;
    esac
    swap_free
    if (( REPLY + have < want + 1024 )); then
        warn "на диске свободно $REPLY МБ, для подкачки $want МБ этого мало. Не создана"; return 0
    fi
    if (( want != have )); then
        (( have == 0 )) || swap_remove || return 0
        rm -f -- "$file"
        ( umask 077; : > "$file" )   # в подкачку попадает память всех программ
    fi
    # shellcheck disable=SC2015
    if { (( want == have )) || { try_cmd "место под подкачку" fallocate -l "${want}M" "$file" && try_cmd "разметка подкачки" mkswap "$file"; }; } \
        && swap_unit && try_cmd "список служб" systemctl daemon-reload \
        && try_cmd "включение подкачки" systemctl enable --now "$SWAP_UNIT"; then
        say "Файл подкачки включён: $want МБ"
    else
        swap_remove || true
        warn "включить подкачку не удалось, сервер работает без неё. Подробности: $LOG_DIR/deploy.log"
    fi
}

swap_unit() {
    mkdir -p "$PREFIX/etc/systemd/system"
    printf '# Создано ws.\n[Unit]\nDescription=ws swap file\n\n[Swap]\nWhat=/var/lib/ws/swapfile\n\n[Install]\nWantedBy=swap.target\n' > "$PREFIX/etc/systemd/system/$SWAP_UNIT"
    chmod 644 "$PREFIX/etc/systemd/system/$SWAP_UNIT"
}

# ===== src/deploy/web.sh =====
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

# ===== src/cmd/commands.sh =====
# Команды.

usage() {
    cat <<TXT
ws $WS_VERSION - настройка веб-сервера без панели управления

  ws                          меню (при первом запуске - мастер)
  ws site list                список сайтов
  ws site show ДОМЕН          параметры сайта
  ws site add ДОМЕН --profile ТИП [параметры]
  ws site set ДОМЕН [параметры]
  ws site enable|disable ДОМЕН
  ws site remove ДОМЕН        убрать сайт из настроек, файлы и базы не удаляются
  ws site access ДОМЕН        пароли: база, SFTP, вход на закрытый сайт
  ws site open|close ДОМЕН    открыть сайт для всех или закрыть паролем
  ws site fix ДОМЕН           исправить владельца и права файлов после загрузки
  ws site reset ДОМЕН         сделать копию и очистить сайт, CMS на который ставил ws
  ws site clone ОТКУДА КУДА   копия сайта на другом домене, закрытая паролем
  ws site adopt ДОМЕН --profile ТИП --from КАТАЛОГ [--from-db БАЗА]
                              перенести под управление ws сайт, созданный вручную
  ws site purge ДОМЕН         сделать копию и удалить сайт полностью: файлы, базу, пользователя
  ws backup create all|ДОМЕН  копия сайта: файлы, база, настройки
  ws backup list [ДОМЕН]
  ws backup check ФАЙЛ        цела ли копия и загружается ли её база
  ws restore ФАЙЛ [--as ДОМЕН]  вернуть сайт из копии, в том числе на новом сервере
  ws doctor                   найти неполадки и показать, чем их исправить
  ws deploy                   привести сервер к сохранённым настройкам
  ws app install ДОМЕН        приложение Node.js: зависимости, сборка и запуск
  ws app restart|stop|status|logs ДОМЕН
  ws app update               свежие выпуски Node.js, приложения перезапускаются
  ws ssl status               сертификаты и сроки
  ws ssl issue ДОМЕН [--skip-dns-check]
  ws db password ДОМЕН        новый пароль базы
  ws sftp password ДОМЕН      новый пароль SFTP
  ws server show              компоненты сервера
  ws server set [--web nginx|apache|caddy] [--db СПИСОК] [--php СПИСОК] [--node СПИСОК] [--email E]
                [--backup ЧИСЛО|none]   ночные копии всех сайтов, сколько хранить
                [--firewall ufw|none]   файрвол: открыты только SSH, 80 и 443
                [--fail2ban ssh|all|none]   блокировать подбор паролей: SSH или ещё и вход на сайты
                [--swap auto|2G|none]   файл подкачки
  ws profiles                 типы сайтов и требования
  ws info                     сведения о сервере: ОС, процессор, память, диски, сеть, программы
  ws check                    проверка системы, ничего не меняет
  ws export                   все настройки одним файлом
  ws apply ФАЙЛ               применить настройки из файла
  ws history                  история изменений
  ws rollback                 отменить последнее изменение (повторно - вернуть)

Параметры сайта:
  --php 8.4   --node 24   --db mariadb|mysql|postgresql|none   --db-name ИМЯ
  для Node.js: --start npm|npm:КОМАНДА|server.js   --port 3001
  --www | --no-www   --ssl | --no-ssl   --sftp | --no-sftp
  --install-cms | --no-install-cms
  для установки CMS: --cms-title "Название"   --cms-user ЛОГИН   --cms-email E   --cms-lang ru|en

Общие:
  --dry-run     показать изменения и ничего не записывать
  --yes         не спрашивать подтверждение
  --allow-eol   разрешить версии без исправлений безопасности
  --root DIR    песочница: все файлы ws создаются внутри DIR
TXT
}

need_arg() { [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "после $1 нужно значение"; }

need_site() { # -> DOMAIN
    [[ -n ${1:-} ]] || die "укажите домен"
    norm_domain "$1" || exit 1
    DOMAIN=$REPLY
    [[ -n ${SITES[$DOMAIN]:-} ]] || die "сайта $DOMAIN нет. Список: ws site list"
}

set_site() { SITE[$1/$2]=$3; EXPLICIT[$1/$2]=1; }

parse_site_opts() { # parse_site_opts ДОМЕН параметры...
    local d=$1; shift
    while (( $# )); do
        case $1 in
            --profile|--php|--node|--port|--db|--db-name)
                need_arg "$@"
                local key=${1#--}
                set_site "$d" "${key//-/_}" "${2,,}"; shift 2 ;;
            --start) need_arg "$@"; set_site "$d" start "$2"; shift 2 ;;
            --cms-title|--cms-email|--cms-user|--cms-lang)
                need_arg "$@"
                [[ $2 != *[[:cntrl:]]* ]] || die "$1: управляющие символы"
                trim "$2"; [[ -n $REPLY ]] || die "$1: пустое значение"
                local key=${1#--}
                set_site "$d" "${key//-/_}" "$REPLY"; shift 2 ;;
            --www|--ssl|--sftp|--install-cms)
                local key=${1#--}
                set_site "$d" "${key//-/_}" yes; shift ;;
            --no-www|--no-ssl|--no-sftp|--no-install-cms)
                local key=${1#--no-}
                set_site "$d" "${key//-/_}" no; shift ;;
            *) die "неизвестный параметр: $1" ;;
        esac
    done
}

cmd_site() {
    local sub=${1:-list}; (( $# == 0 )) || shift
    state_load
    case $sub in
        list) (( $# == 0 )) || die "лишний параметр: $1"; site_list; return ;;
        add)
            [[ -n ${1:-} ]] || die "укажите домен"
            norm_domain "$1" || exit 1
            DOMAIN=$REPLY; shift
            [[ -z ${SITES[$DOMAIN]:-} ]] || die "сайт $DOMAIN уже есть. Изменить: ws site set $DOMAIN ..."
            SITES[$DOMAIN]=1 TOUCHED[$DOMAIN]=1
            parse_site_opts "$DOMAIN" "$@"
            state_finish "добавлен сайт $DOMAIN" ;;
        set)
            need_site "${1:-}"; shift
            (( $# )) || die "укажите, что изменить"
            TOUCHED[$DOMAIN]=1
            parse_site_opts "$DOMAIN" "$@"
            state_finish "изменён сайт $DOMAIN" ;;
        adopt) site_adopt "$@" ;;
        clone)
            need_site "${1:-}"
            (( $# == 2 )) || die "использование: ws site clone ОТКУДА КУДА"
            site_clone "$DOMAIN" "$2" ;;
        show|enable|disable|remove|open|close|fix|access|reset|purge)
            need_site "${1:-}"
            (( $# == 1 )) || die "лишний параметр: $2"
            case $sub in
                show) render_site "$DOMAIN"; echo ;;
                open) site_open_check "$DOMAIN"; SITE[$DOMAIN/locked]=no; TOUCHED[$DOMAIN]=1; state_finish "сайт $DOMAIN открыт" ;;
                close) SITE[$DOMAIN/locked]=yes; TOUCHED[$DOMAIN]=1; state_finish "сайт $DOMAIN закрыт паролем" ;;
                reset) site_reset "$DOMAIN" ;;
                purge) site_purge "$DOMAIN" ;;
                fix) site_fix "$DOMAIN" ;;
                access) site_access "$DOMAIN" ;;
                enable) SITE[$DOMAIN/enabled]=yes; state_finish "включён сайт $DOMAIN" ;;
                disable) SITE[$DOMAIN/enabled]=no; state_finish "отключён сайт $DOMAIN" ;;
                remove) unset "SITES[$DOMAIN]"; state_finish "удалён из настроек сайт $DOMAIN" ;;
            esac ;;
        *) die "неизвестная команда: ws site $sub" ;;
    esac
}

on_server() { # команда работает только с настоящим сервером
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ $DRY_RUN == no ]] || die "у этой команды нет пробного запуска"
    require_ready
}

site_open_check() { # не открыть случайно незаконченную установку
    local d=$1 p=${SITE[$1/profile]} dir=$PREFIX/var/www/$1/public inst conf
    inst=${PROFILE[$p/installer]:-} conf=${PROFILE[$p/config]:-}
    [[ $SANDBOX == no && -d $dir ]] || return 0
    if [[ -n $inst && -d $dir/$inst ]]; then
        die "$d: сначала удалите каталог установщика public/$inst, иначе сайт смогут переустановить посторонние"
    fi
    if [[ -n $conf && ! -s $dir/$conf ]]; then
        warn "$d: ${PROFILE[$p/label]:-} ещё не установлен (нет $conf). Открытую установку может закончить посторонний"
        if [[ $DRY_RUN == no ]]; then confirm "Всё равно открыть?"; fi
    fi
}

chmod_as_user() { # от имени пользователя сайта: подменённая ссылка не заденет чужие файлы
    cd /
    runuser -u "$1" -- find "$2" -type d -exec chmod 750 {} +
    runuser -u "$1" -- find "$2" -type f -exec chmod 640 {} +
}

site_modes() { # после cms_vars
    local f="cms_modes_${PROFILE[$P/rules]:-}"
    run_cmd "права файлов $1" chmod_as_user "$U" "$PUB"
    if declare -F "$f" >/dev/null && [[ -s $PUB/${PROFILE[$P/config]:-.} ]]; then run_cmd "права настроек $1" "$f"; fi
}

site_fix() {
    local d=$1 u=${SITE[$1/user]} dir=$PREFIX/var/www/$1/public inst
    on_server
    [[ -d $dir ]] || die "нет каталога $dir. Сначала: ws deploy"
    run_cmd "владелец файлов $d" chown -hR "$u:$u" "$dir"
    cms_vars "$d"
    site_modes "$d"
    say "Права исправлены: $d"
    inst=${PROFILE[${SITE[$d/profile]}/installer]:-}
    [[ -z $inst || ! -d $dir/$inst ]] || warn "после установки CMS удалите каталог public/$inst"
}

site_reset() {
    on_server
    warn "Все файлы и база сайта $1 будут удалены после создания копии в /var/backups/ws/sites"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите домен: "
        [[ $REPLY == "$1" ]] || { say "Отменено, ничего не изменено."; return 0; }
    fi
    take_lock
    cms_reset "$1"
    if [[ ${SITE[$1/install_cms]} == yes ]]; then note "Установить CMS заново: ws deploy"; fi
}

site_access() {
    local d=$1 scheme=http
    on_server
    secret_load "$d"
    ssl_select "$d"
    [[ $CERT_KIND != le ]] || scheme=https
    say "Сайт:   $scheme://$d/"
    say "Файлы:  /var/www/$d/public"
    if [[ ${SITE[$d/locked]} == yes ]]; then
        say "Вход на закрытый сайт: ws / ${SECRET[http_password]:-ещё не создан}"
    fi
    if [[ -n ${SECRET[cms_password]:-} && ${SECRET[cms_state]:-} == done ]]; then
        cms_admin "$d"
        say "Админка: $scheme://$d/$REPLY"
        say "        ${SECRET[cms_user]} / ${SECRET[cms_password]} (если не меняли после установки)"
    fi
    if [[ ${SITE[$d/db]} != none ]]; then
        say "База:   ${SITE[$d/db_name]}, сервер localhost"
        say "        ${SITE[$d/user]} / ${SECRET[db_password]:-пароль неизвестен}"
    fi
    if [[ ${SITE[$d/sftp]} == yes ]]; then
        say "SFTP:   ${SITE[$d/user]} / ${SECRET[sftp_password]:-ещё не создан}, порт SSH, каталог public"
    fi
}

cmd_deploy() {
    state_load
    state_exists || die "настроек ещё нет. Начните с: ws"
    [[ $SANDBOX == no ]] || die "в песочнице ничего не устанавливается"
    [[ $DRY_RUN == yes ]] || require_ready
    validate_all
    deploy_check
    deploy_plan
    if [[ $DRY_RUN == yes ]]; then deploy_files_plan; return 0; fi
    confirm "Применить настройки?"
    deploy
}

cmd_ssl() {
    local sub=${1:-status}; (( $# == 0 )) || shift
    state_load
    case $sub in
        status) on_server; sorted_sites; ssl_status ;;
        issue)
            need_site "${1:-}"; shift
            if [[ ${1:-} == --skip-dns-check ]]; then SKIP_DNS=yes; shift; fi
            (( $# == 0 )) || die "лишний параметр: $1"
            [[ ${SITE[$DOMAIN/ssl]} == yes ]] || die "SSL выключен. Включить: ws site set $DOMAIN --ssl"
            on_server
            deploy_check
            deploy_plan
            confirm "Запросить сертификат для $DOMAIN?"
            deploy ;;
        *) die "неизвестная команда: ws ssl $sub" ;;
    esac
}

cmd_password() { # cmd_password db|sftp password ДОМЕН
    local kind=$1
    [[ ${2:-} == password && $# -le 3 ]] || die "использование: ws $kind password ДОМЕН"
    state_load
    need_site "${3:-}"
    on_server
    [[ $kind != sftp || ${SITE[$DOMAIN/sftp]} == yes ]] || die "SFTP выключен. Включить: ws site set $DOMAIN --sftp"
    if [[ $kind == db ]]; then warn "сайт перестанет открываться, пока новый пароль не вписан в настройки CMS"; fi
    confirm "Сменить пароль?"
    take_lock
    if [[ $kind == db ]]; then db_password "$DOMAIN"; else sftp_password "$DOMAIN" new; fi
    say "Пароль сменён. Посмотреть: ws site access $DOMAIN"
}

site_list() {
    local d s
    sorted_sites
    if (( ${#SITE_LIST[@]} == 0 )); then say "Сайтов пока нет."; return 0; fi
    for d in "${SITE_LIST[@]}"; do
        s="${PROFILE[${SITE[$d/profile]:-}/label]:-}"
        [[ ${SITE[$d/php]:-none} == none ]] || s+=", PHP ${SITE[$d/php]}"
        [[ ${SITE[$d/node]:-none} == none ]] || s+=", Node.js ${SITE[$d/node]}"
        [[ ${SITE[$d/db]:-none} == none ]] || s+=", ${LABEL[${SITE[$d/db]}]:-${SITE[$d/db]}}"
        [[ ${SITE[$d/ssl]:-no} == no ]] || s+=", SSL"
        [[ ${SITE[$d/locked]:-no} == no ]] || s+=" (закрыт паролем)"
        [[ ${SITE[$d/enabled]:-yes} == yes ]] || s+=" (отключён)"
        printf '  %-30s %s\n' "$d" "$s"
    done
}

cmd_server() {
    local sub=${1:-show} key; (( $# == 0 )) || shift
    state_load
    case $sub in
        show) (( $# == 0 )) || die "лишний параметр: $1"; render_server; echo ;;
        set)
            (( $# )) || die "укажите, что изменить"
            while (( $# )); do
                case $1 in
                    --web|--db|--php|--node|--email|--backup|--firewall|--fail2ban|--swap) need_arg "$@"; key=${1#--}; SRV[$key]=$2; shift 2 ;;
                    *) die "неизвестный параметр: $1" ;;
                esac
            done
            state_finish "изменены компоненты сервера" ;;
        *) die "неизвестная команда: ws server $sub" ;;
    esac
}

cmd_profiles() {
    local p req db
    for p in "${PROFILES[@]}"; do
        req="" db=${PROFILE[$p/db]:-}
        case ${PROFILE[$p/runtime]:-} in
            php) req="PHP"; [[ -z ${PROFILE[$p/php_min]:-} ]] || req+=" от ${PROFILE[$p/php_min]:-}"; req+=", обычно ${PROFILE[$p/php]:-}" ;;
            node) req="Node.js" ;;
            static) req="без PHP" ;;
        esac
        printf '  %-12s %s: %s; база: %s\n' "$p" "${PROFILE[$p/label]:-}" "$req" "${db:-не нужна}"
    done
}

cmd_check() {
    state_load
    head_ "Проверка системы"
    run_checks
    if (( CHECK_FATAL )); then say "Сервер не подходит, препятствий: $CHECK_FATAL"; exit 1; fi
    say "Можно продолжать. Предупреждений: $CHECK_WARN"
}

cmd_export() {
    local d
    state_load
    render_server; echo
    sorted_sites
    for d in "${SITE_LIST[@]}"; do echo; render_site "$d"; echo; done
}

cmd_apply() {
    (( $# == 1 )) || die "использование: ws apply ФАЙЛ"
    local d missing=""
    state_load
    config_parse "$1" any
    sorted_sites
    for d in "${SITE_LIST[@]}"; do [[ -n ${TOUCHED[$d]:-} ]] || missing+=" $d"; done
    [[ -z $missing ]] || warn "нет в файле, остаются без изменений:$missing"
    state_finish "применён файл ${1##*/}"
}

cmd_history() {
    local i
    history_ids
    if (( ${#HISTORY[@]} == 0 )); then say "Изменений ещё не было."; return 0; fi
    for (( i = ${#HISTORY[@]} - 1; i >= 0; i-- )); do
        printf '  %s  %s\n' "${HISTORY[i]}" "$(head -1 "$HISTORY_DIR/${HISTORY[i]}/message")"
    done
}

cmd_rollback() {
    local id dir kind n path msg
    history_ids
    (( ${#HISTORY[@]} > 0 )) || die "отменять нечего"
    id=${HISTORY[-1]} dir=$HISTORY_DIR/${HISTORY[-1]}
    msg=$(head -1 "$dir/message")
    say "Последнее изменение: $msg ($id)"
    while read -r kind n path; do
        if [[ $kind == new ]]; then say "  - убрать $path"; else say "  ~ вернуть $path"; fi
    done < "$dir/journal"
    if [[ $DRY_RUN == yes ]]; then say "Пробный запуск: ничего не записано."; return 0; fi
    require_ready
    [[ $SANDBOX == yes ]] || note "Файлы сайтов, базы и установленные пакеты останутся на месте"
    confirm "Отменить?"
    take_lock
    history_ids
    [[ ${HISTORY[-1]} == "$id" ]] || die "настройки только что изменил другой процесс, повторите команду"
    txn_begin "отмена: $msg"
    while read -r kind n path; do
        case $kind in
            new) txn_remove "$path" ;;
            old) txn_write "$path" "$(stat -c %a -- "$dir/$n")" "$(cat -- "$dir/$n")" ;;
        esac
    done < "$dir/journal"
    state_load
    validate_all
    [[ $SANDBOX == yes ]] || deploy_check
    txn_commit
    say "${C_GRN}Изменение отменено.${C_OFF}"
    if [[ $SANDBOX == no ]]; then deploy; fi
}

# ===== src/cmd/doctor.sh =====
# ws doctor: что не так с работающим сервером и какой командой это исправить. Ничего не меняет.

DOC_BAD=0 DOC_WARN=0
doc_ok()   { printf '  %sок%s   %s\n' "$C_GRN" "$C_OFF" "$1"; }
doc_fix()  { [[ -z ${1:-} ]] || printf '         исправить: %s\n' "$1"; }
doc_warn() { DOC_WARN=$((DOC_WARN + 1)); printf '  %s!%s    %s\n' "$C_YEL" "$C_OFF" "$1"; doc_fix "${2:-}"; }
doc_bad()  { DOC_BAD=$((DOC_BAD + 1)); printf '  %sсбой%s %s\n' "$C_RED" "$C_OFF" "$1"; doc_fix "${2:-}"; }

# Исправления PHP2Shell (CVE-2026-109618): номер выпуска в каждой ветке
declare -A PHP_FIXED=([8.2]=35 [8.3]=36 [8.4]=27 [8.5]=12)

doc_state() {
    local sum path now
    local -a changed=()
    [[ ! -e $LIB_DIR/pending ]] || doc_bad "прошлое применение настроек не завершилось" "ws deploy"
    [[ -f $LIB_DIR/manifest ]] || return 0
    while read -r sum path; do
        [[ -n $path ]] || continue
        if [[ ! -f $PREFIX$path ]]; then changed+=("$path (удалён)"); continue; fi
        now=$(sha256sum < "$PREFIX$path")
        [[ ${now%% *} == "$sum" ]] || changed+=("$path")
    done < "$LIB_DIR/manifest"
    if (( ${#changed[@]} )); then doc_warn "изменены вручную: ${changed[*]}" "посмотреть разницу и вернуть: ws deploy. Свои дополнения: /etc/ws/custom"
    else doc_ok "конфиги соответствуют настройкам"; fi
}

doc_service() { # doc_service СЛУЖБА НАЗВАНИЕ
    if svc_active "$1"; then doc_ok "$2 работает"; else doc_bad "$2 не работает" "systemctl restart $1, причина: journalctl -u $1 -n 50"; fi
}

doc_services() {
    local v
    local -a test=()
    if [[ ${SRV[web]} != none ]]; then
        doc_service "${WEB_SVC[${SRV[web]}]}" "${LABEL[${SRV[web]}]}"
        case ${SRV[web]} in
            nginx) test=(nginx -t) ;;
            apache) test=(apache2ctl configtest) ;;
            caddy) test=(caddy validate --config "$PREFIX/etc/caddy/Caddyfile" --adapter caddyfile) ;;
        esac
        "${test[@]}" >/dev/null 2>&1 </dev/null || doc_bad "${LABEL[${SRV[web]}]}: ошибка в конфигах, следующий запуск не удастся" "посмотреть: ${test[*]}"
    fi
    for v in ${SRV[db]//,/ }; do [[ $v == none ]] || doc_service "${DB_SVC[$v]}" "${LABEL[$v]}"; done
    for v in ${SRV[php]//,/ }; do
        # Без сайтов PHP-FPM намеренно остановлен
        if [[ $v != none ]] && any_site php "$v"; then doc_service "php$v-fpm" "PHP $v"; fi
    done
    if any_site ssl yes; then doc_service certbot.timer "автопродление сертификатов"; fi
    if [[ -f $PREFIX/etc/cron.d/ws || -f $PREFIX/etc/cron.d/ws-backup ]]; then doc_service cron "планировщик cron"; fi
}

doc_cert() { # что сервер отдаёт на самом деле
    local d=$1 pem
    ssl_select "$d"
    case $CERT_KIND in
        none) return 0 ;;
        self) doc_warn "$d: временный сертификат, браузеры показывают предупреждение" "ws ssl issue $d"; return 0 ;;
    esac
    pem=$(openssl s_client -connect 127.0.0.1:443 -servername "$d" </dev/null 2>/dev/null) || pem=""
    if ! openssl x509 -noout <<<"$pem" 2>/dev/null; then doc_bad "$d: порт 443 не отдаёт сертификат" "ws deploy"
    elif ! openssl x509 -noout -checkend 1209600 <<<"$pem" >/dev/null; then
        doc_bad "$d: сертификату осталось меньше двух недель, продление не работает" "certbot renew --dry-run покажет причину"
    fi
}

doc_site() {
    local d=$1 p=${SITE[$1/profile]} u=${SITE[$1/user]} dir=$PREFIX/var/www/$1/public code scheme=http port=80 auth="" x bad=$((DOC_BAD + DOC_WARN))
    if [[ ! -d $dir ]]; then doc_bad "$d: нет каталога /var/www/$d/public" "ws deploy"; return 0; fi
    secret_load "$d"
    [[ ${SECRET[fill]:-} != pending ]] || doc_bad "$d: данные на сайт не перенесены" "$(fill_hint "$d")"
    [[ ${SECRET[cms_state]:-} != installing ]] || doc_bad "$d: установка CMS оборвалась" "ws site reset $d"
    ssl_select "$d"
    if [[ $CERT_KIND != none ]]; then scheme=https port=443; fi
    [[ ${SITE[$d/locked]} == no ]] || auth="user = \"ws:${SECRET[http_password]:-}\""
    code=$(curl -sk --noproxy '*' -m 20 -K - -o /dev/null -w '%{http_code}' --resolve "$d:$port:127.0.0.1" "$scheme://$d/" <<<"$auth") || code=000
    case $code in
        000) doc_bad "$d: сайт не отвечает" "ws deploy" ;;
        5*) doc_bad "$d: сайт отвечает ошибкой $code" "причина в /var/www/$d/logs и ${WEB_LOGS[${SRV[web]}]}" ;;
        403|404) doc_warn "$d: главная страница отвечает кодом $code" "проверьте, загружены ли файлы в /var/www/$d/public" ;;
    esac
    doc_cert "$d"
    if [[ ${SITE[$d/locked]} == no ]]; then
        x=${PROFILE[$p/installer]:-}
        if [[ -n $x && -d $dir/$x ]]; then doc_bad "$d: остался каталог установщика, сайт могут переустановить посторонние" "rm -r /var/www/$d/public/$x"; fi
        x=${PROFILE[$p/config]:-}
        if [[ -n $x && ! -s $dir/$x ]]; then doc_warn "$d: открыт для всех, но ${PROFILE[$p/label]} ещё не установлен" "ws site close $d"; fi
        if command -v dig >/dev/null && [[ -d $LIB_DIR/acme/.well-known/acme-challenge ]] && ! ssl_name_ready "$d"; then
            doc_warn "$d: $REASON" "поправьте DNS у регистратора домена"
        fi
    fi
    x=$(find "$dir" ! -user "$u" -print -quit 2>/dev/null) || x=""
    [[ -z $x ]] || doc_warn "$d: у части файлов чужой владелец (${x#"$PREFIX"})" "ws site fix $d"
    x=$(find "$dir" ! -type l -perm -o+w -print -quit 2>/dev/null) || x=""
    [[ -z $x ]] || doc_warn "$d: файлы доступны на запись всем (${x#"$PREFIX"})" "ws site fix $d"
    if [[ ${SITE[$d/node]} != none ]]; then doc_app "$d"; fi
    (( bad != DOC_BAD + DOC_WARN )) || doc_ok "$d: отвечает, код $code"
}

doc_app() {
    local d=$1 u
    app_unit "$d"; u=$REPLY
    if ! app_ready "$d"; then doc_warn "$d: приложение ещё не загружено, нет файла $REPLY"
    elif ! svc_active "$u"; then doc_bad "$d: приложение не запущено" "ws app restart $d, причина: ws app logs $d"
    elif ! app_local "$d"; then doc_warn "$d: приложение слушает не только 127.0.0.1" "пусть оно берёт адрес из переменной HOST"; fi
}

doc_versions() {
    local v rel log soon
    soon=$(date -d "${WS_TODAY:-today} +90 days" +%F)
    for v in ${SRV[php]//,/ }; do
        [[ $v != none ]] || continue
        if is_eol "${PHP_EOL_DATE[$v]}"; then doc_bad "PHP $v больше не получает исправлений безопасности" "ws site set ДОМЕН --php НОВАЯ_ВЕРСИЯ"
        elif [[ $soon > ${PHP_EOL_DATE[$v]} ]]; then doc_warn "PHP $v: исправления закончатся ${PHP_EOL_DATE[$v]}"; fi
        [[ -n ${PHP_FIXED[$v]:-} ]] && command -v "php$v" >/dev/null || continue
        rel=$("php$v" -n -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION . " " . PHP_RELEASE_VERSION;' 2>/dev/null) || rel=""
        [[ $rel == "$v "* ]] && (( ${rel#* } < PHP_FIXED[$v] )) || continue
        # Дистрибутив мог перенести исправление в старый номер версии
        log=$(zcat -f "$SYSROOT/usr/share/doc/php$v-common"/changelog.Debian* 2>/dev/null) || log=""
        [[ $log == *CVE-2026-109618* ]] || doc_bad "PHP $v.${rel#* }: нет исправления критической уязвимости PHP2Shell (нужна $v.${PHP_FIXED[$v]})" "apt update && apt upgrade"
    done
    for v in ${SRV[node]//,/ }; do
        [[ $v != none ]] || continue
        if is_eol "${NODE_EOL_DATE[$v]}"; then doc_bad "Node.js $v больше не получает исправлений безопасности" "ws site set ДОМЕН --node НОВАЯ_ВЕРСИЯ"; fi
        node_current "$v"; rel=$REPLY
        # Node.js ставится не из пакетов: система его сама не обновит
        # shellcheck disable=SC2310
        if log=$(node_latest "$v" 2>/dev/null && printf %s "$NODE_VER") && [[ -n $rel && $log != "$rel" ]]; then doc_warn "Node.js $rel: вышла $log" "ws app update"; fi
    done
    return 0
}

doc_updates() {
    local out n
    if command -v apt-get >/dev/null; then
        out=$(LC_ALL=C apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null) || out=""
        n=$(grep -Ec '^Inst .*(-security|Debian-Security|sury|cloudsmith)' <<<"$out") || n=0
        if (( n )); then doc_warn "ждут установки обновления безопасности: $n" "apt update && apt upgrade"; else doc_ok "обновления безопасности установлены (по последнему apt update)"; fi
    fi
    pkgs_installed unattended-upgrades
    [[ $REPLY == *" unattended-upgrades "* ]] || doc_warn "обновления безопасности не ставятся сами" "apt install unattended-upgrades"
    [[ ! -e $SYSROOT/run/reboot-required && ! -e $SYSROOT/var/run/reboot-required ]] || doc_warn "для обновлений нужна перезагрузка" "reboot"
}

doc_resources() {
    local free pct k v rest avail=0 total=0
    read -r free pct < <(df -Pm "${PREFIX:-/}" | awk 'NR==2{sub(/%/,"",$5); print $4, $5}')
    if (( free < 500 )); then doc_bad "на диске осталось $free МБ: базы и сайты скоро остановятся" "что занимает место: du -xhd1 /var | sort -h"
    elif (( pct >= 90 )); then doc_warn "диск заполнен на $pct%, свободно $free МБ" "du -xhd1 /var | sort -h"
    else doc_ok "диск: свободно $free МБ"; fi
    pct=$(df -Pi "${PREFIX:-/}" | awk 'NR==2{sub(/%/,"",$5); print $5}') || pct=0
    if [[ $pct =~ ^[0-9]+$ ]] && (( pct >= 90 )); then doc_warn "заканчиваются индексные узлы диска ($pct%): слишком много мелких файлов" "ищите разросшийся кеш и сессии в /var/www"; fi
    if [[ -r $SYSROOT/proc/meminfo ]]; then
        while read -r k v rest; do case $k in MemTotal:) total=$((v / 1024)) ;; MemAvailable:) avail=$((v / 1024)) ;; esac; done < "$SYSROOT/proc/meminfo"
        if (( avail > 0 && avail * 100 / total < 7 )); then doc_warn "свободно памяти: $avail из $total МБ" "ps -eo rss,comm --sort=-rss | head"; fi
    fi
}

doc_backups() {
    local d f new age now
    [[ -n ${SITE_LIST[*]:-} ]] || return 0
    if [[ ${SRV[backup]} == none ]]; then doc_warn "ночные копии сайтов выключены" "ws server set --backup 7"; fi
    printf -v now '%(%s)T' -1
    backup_dir
    for d in "${SITE_LIST[@]}"; do
        [[ -d $PREFIX/var/www/$d/public ]] || continue
        new=""
        for f in "$REPLY/$d"-[0-9]*.tar.gz; do [[ ! -f $f ]] || new=$f; done
        if [[ -z $new ]]; then doc_warn "$d: нет ни одной копии" "ws backup create $d"; continue; fi
        age=$(( (now - $(stat -c %Y -- "$new")) / 86400 ))
        (( age <= 7 )) || doc_warn "$d: последней копии $age дн." "ws backup create $d"
    done
}

doc_exposed() { # базы не должны быть видны из интернета
    local v
    for v in ${SRV[db]//,/ }; do
        [[ $v != none ]] && svc_active "${DB_SVC[$v]}" || continue
        case $v in postgresql) v=$(pg <<<"SHOW listen_addresses;" 2>/dev/null) ;; *) v=$(sql <<<"SELECT @@bind_address;" 2>/dev/null) ;; esac || { doc_bad "база не отвечает на запросы"; continue; }
        case $v in ""|localhost|127.0.0.1|::1) ;; *) doc_warn "база данных принимает внешние подключения ($v)" "закройте порт в файрволе или верните bind-address = 127.0.0.1" ;; esac
    done
}

doc_firewall() {
    if ufw_active; then doc_ok "файрвол ufw включён"; return 0; fi
    if [[ ${SRV[firewall]} == ufw ]]; then doc_bad "файрвол ufw выключен" "ws deploy"; return 0; fi
    fw_other
    if [[ -n $REPLY ]]; then doc_ok "файрвол: $REPLY"
    else doc_warn "файрвол на сервере не включён" "ws server set --firewall ufw, если порты не закрыты у хостера"; fi
}

doc_guard() { # подкачка и защита от подбора паролей
    local total
    if [[ ${SRV[fail2ban]} != none ]]; then doc_service fail2ban "fail2ban"
    elif ! svc_active fail2ban; then doc_warn "подбор паролей SSH не блокируется" "ws server set --fail2ban ssh"; fi
    swap_have
    if (( REPLY > 0 )) && ! swap_on; then doc_bad "файл подкачки не включён" "ws deploy"; return 0; fi
    swap_other
    if (( REPLY > 0 )) || swap_on; then return 0; fi
    total=$(awk '$1 == "MemTotal:" { print int($2 / 1024) }' "$SYSROOT/proc/meminfo" 2>/dev/null) || total=0
    if (( ${total:-0} > 0 && total < 3900 )); then doc_warn "нет подкачки: при нехватке памяти ядро остановит базу или PHP" "ws server set --swap auto"; fi
}

cmd_doctor() {
    local d
    state_load
    state_exists || die "настроек ещё нет. Начните с: ws"
    on_server
    sorted_sites
    head_ "Настройки и службы"
    doc_state; doc_services; doc_exposed; doc_firewall; doc_guard
    head_ "Сайты"
    (( ${#SITE_LIST[@]} )) || say "  сайтов нет"
    for d in "${SITE_LIST[@]}"; do
        if [[ ${SITE[$d/enabled]} == yes ]]; then doc_site "$d"; else say "  -    $d: отключён"; fi
    done
    head_ "Версии и обновления"
    doc_versions; doc_updates
    head_ "Ресурсы и копии"
    doc_resources; doc_backups
    echo
    if (( DOC_BAD )); then say "Неполадок: $DOC_BAD, предупреждений: $DOC_WARN"; exit 1; fi
    say "Неполадок нет, предупреждений: $DOC_WARN"
}

# ===== src/cmd/info.sh =====
# ws info: что за сервер и сколько у него ресурсов. Ничего не меняет, root и настройки ws не нужны.

INFO_TIPS=()
inf() { local n=$((22 - ${#1})); printf '  %s%*s %s\n' "$1" "$(( n > 0 ? n : 0 ))" "" "$2"; }   # printf считает байты, а не буквы
tip() { INFO_TIPS+=("$1"); }
size_mb() { # МБ -> «1.9 ГБ»
    local x
    if (( $1 < 1024 )); then REPLY="$1 МБ"; else x=$(( $1 * 10 / 1024 )); REPLY="$((x / 10)).$((x % 10)) ГБ"; fi
}

info_system() {
    local v new f s
    head_ "Система"
    v=$(os_field PRETTY_NAME); inf "ОС" "${v:-не определена}"
    v=$(uname -r); inf "Ядро" "$v ($(uname -m))"
    # Самое новое из установленных ядер начнёт работать только после перезагрузки
    new=$(for f in "$SYSROOT"/boot/vmlinuz-*; do [[ ! -f $f ]] || printf '%s\n' "${f##*/vmlinuz-}"; done | sort -V | tail -n 1)
    if [[ -n $new && $new != "$v" && $(printf '%s\n%s\n' "$v" "$new" | sort -V | tail -n 1) == "$new" ]]; then tip "установлено более новое ядро $new, для него нужна перезагрузка"; fi
    v=$(systemd-detect-virt 2>/dev/null) || true
    case $v in none) v="нет, физический сервер" ;; "") v="не определена" ;; esac
    inf "Виртуализация" "$v"
    inf "Имя сервера" "$(uname -n)"
    if [[ -r $SYSROOT/proc/uptime ]] && read -r s v < "$SYSROOT/proc/uptime"; then s=${s%%.*}; inf "Работает без перерыва" "$((s / 86400)) дн. $((s % 86400 / 3600)) ч."; fi
    v=$(timedatectl show -p NTPSynchronized --value 2>/dev/null) || v=""
    case $v in yes) s=", сверено с сетью" ;; no) s=", не сверено с сетью"; tip "время не сверяется с сетью, это мешает SSL и входу с кодами: timedatectl set-ntp true" ;; *) s="" ;; esac
    inf "Время" "$(date '+%d.%m.%Y %H:%M %Z')$s"
}

cpu_sample() { local x; read -r x CPU_U CPU_N CPU_S CPU_I CPU_W CPU_Q CPU_SQ CPU_ST x < "$SYSROOT/proc/stat"; }

info_cpu() {
    local model n one five fifteen rest total busy u w st
    head_ "Процессор"
    model=$(sed -n 's/^model name[[:space:]]*: //p' "$SYSROOT/proc/cpuinfo" 2>/dev/null | head -n 1) || model=""
    [[ -n $model ]] || model=$(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1) || model=""
    n=$(nproc)
    inf "Модель" "${model:-не определена}"
    inf "Ядер" "$n"
    if [[ -r $SYSROOT/proc/loadavg ]] && read -r one five fifteen rest < "$SYSROOT/proc/loadavg"; then
        inf "Средняя нагрузка" "$one за 1 мин, $five за 5 мин, $fifteen за 15 мин (предел без очереди: $n)"
        rest=${fifteen/./}; if (( 10#$rest > n * 150 )); then tip "процессор перегружен последние 15 минут. Чем занят: top"; fi
    fi
    [[ -r $SYSROOT/proc/stat ]] || return 0
    cpu_sample; u=$((CPU_U + CPU_N + CPU_S + CPU_Q + CPU_SQ)) w=$CPU_W st=${CPU_ST:-0} total=$((CPU_U + CPU_N + CPU_S + CPU_Q + CPU_SQ + CPU_I + CPU_W + ${CPU_ST:-0}))
    sleep 1
    cpu_sample; busy=$((CPU_U + CPU_N + CPU_S + CPU_Q + CPU_SQ - u)) w=$((CPU_W - w)) st=$((${CPU_ST:-0} - st))
    total=$((CPU_U + CPU_N + CPU_S + CPU_Q + CPU_SQ + CPU_I + CPU_W + ${CPU_ST:-0} - total))
    (( total > 0 )) || return 0
    inf "Занят сейчас" "$((busy * 100 / total))%, ожидание диска $((w * 100 / total))%, отнято соседями $((st * 100 / total))%"
    if (( st * 100 / total >= 10 )); then tip "хостер отдаёт процессорное время другим клиентам ($((st * 100 / total))%). Если так постоянно, пишите в поддержку"; fi
    if (( w * 100 / total >= 25 )); then tip "сервер ждёт диск. Кто его загружает: iotop"; fi
}

info_memory() {
    local k v rest total=0 avail=0 stotal=0 sfree=0 a b
    head_ "Память"
    [[ -r $SYSROOT/proc/meminfo ]] || { inf "ОЗУ" "не определено"; return 0; }
    while read -r k v rest; do
        case $k in MemTotal:) total=$((v / 1024)) ;; MemFree:) avail=$((v / 1024)) ;; MemAvailable:) avail=$((v / 1024)) ;; SwapTotal:) stotal=$((v / 1024)) ;; SwapFree:) sfree=$((v / 1024)) ;; esac
    done < "$SYSROOT/proc/meminfo"
    size_mb "$total"; a=$REPLY; size_mb "$avail"; b=$REPLY
    (( total > 0 )) || total=1
    inf "ОЗУ" "всего $a, доступно $b ($((avail * 100 / total))%)"
    if (( avail > 0 && avail * 100 / total < 10 )); then tip "почти вся память занята"; fi
    if (( stotal )); then
        size_mb "$stotal"; a=$REPLY; size_mb "$((stotal - sfree))"
        inf "Подкачка (swap)" "всего $a, занято $REPLY"
        if (( (stotal - sfree) * 100 / stotal >= 60 )); then tip "подкачка занята больше чем на 60%: серверу не хватает памяти"; fi
    else
        inf "Подкачка (swap)" "нет"
        if (( total < 3900 )); then tip "нет подкачки: при нехватке памяти ядро остановит базу или PHP. Добавить: ws server set --swap auto"; fi
    fi
    v=$(ps -eo rss=,comm= 2>/dev/null | awk '{ r = $1; $1 = ""; m[$0] += r } END { for (n in m) printf "%d%s\n", m[n] / 1024, n }' | sort -rn | head -n 5 \
        | awk '{ v = $1; $1 = ""; printf "%s%s %d МБ", (NR > 1 ? ", " : ""), substr($0, 2), v }') || v=""
    [[ -z $v ]] || inf "Больше всего занимают" "$v"
    v=$(journalctl -k -q --no-pager --since "-7 days" 2>/dev/null | grep -c 'Out of memory: Killed') || true
    if [[ $v =~ ^[1-9] ]]; then tip "за 7 дней ядро останавливало программы из-за нехватки памяти, раз: $v. Какие: journalctl -k | grep 'Out of memory'"; fi
}

info_disks() {
    local name size rota type fs total used avail pct mnt ip seen=" "
    head_ "Диски"
    while read -r name size rota type; do
        [[ $type == disk && $name != @(loop|ram|zram|fd|sr)* ]] || continue
        size_mb $((size / 1048576))
        # На VPS признак SSD задаёт гипервизор, поэтому он может быть неверным
        inf "$name" "$REPLY, $([[ $rota == 0 ]] && echo SSD || echo 'HDD или не указано')"
    done < <(lsblk -dnbo NAME,SIZE,ROTA,TYPE 2>/dev/null || true)
    while read -r fs type total used avail pct mnt; do
        [[ $type =~ ^(ext[234]|xfs|btrfs|zfs|f2fs|overlay|vfat|wslfs)$ && $total =~ ^[0-9]+$ && $seen != *" $fs "* ]] || continue
        seen+="$fs "; pct=${pct%\%}
        size_mb "$total"; total=$REPLY; size_mb "$avail"
        ip=$(df -Pi "$mnt" 2>/dev/null | awk 'NR == 2 { sub(/%/, "", $5); print $5 }') || ip=""
        inf "$mnt" "$type, всего $total, свободно $REPLY, занято $pct%$([[ ! $ip =~ ^[0-9]+$ ]] || echo ", индексных узлов $ip%")"
        if (( pct >= 85 )); then tip "раздел $mnt заполнен на $pct%. Что занимает место: du -xhd1 $mnt | sort -h"; fi
        if [[ $ip =~ ^[0-9]+$ ]] && (( ip >= 85 )); then tip "на $mnt заканчиваются индексные узлы ($ip%): слишком много мелких файлов"; fi
    done < <(df -PTm 2>/dev/null | tail -n +2)
}

info_network() {
    local v proto p name out=""
    head_ "Сеть"
    v=$(ip -o addr show scope global 2>/dev/null | awk '$4 !~ /^127\./ { print $4 }' | cut -d/ -f1 | paste -sd' ') || v=""
    inf "Адреса" "${v:-не определены}"
    if ! command -v ss >/dev/null; then return 0; fi
    for proto in t u; do
        while read -r p name; do
            [[ -n $p ]] || continue
            out+="${out:+, }$p/$([[ $proto == t ]] && echo tcp || echo udp)"; [[ $name == "?" ]] || out+=" ($name)"
        done < <(listen_ports "$proto")
    done
    inf "Слушают снаружи" "${out:-ничего}"
    if ufw_active 2>/dev/null; then v="ufw включён, закрыто всё, что не разрешено"; else fw_other 2>/dev/null; v=${REPLY:-не включён}; fi
    inf "Файрвол" "$v"
}

info_software() {
    local v name ver rest
    head_ "Программы"
    v=$(dpkg-query -W -f '${Package} ${Version} ${db:Status-Status}\n' nginx apache2 caddy mariadb-server mysql-server postgresql 'php*-fpm' fail2ban ufw certbot docker-ce docker.io 2>/dev/null) || true
    while read -r name ver rest; do
        [[ $rest == installed ]] || continue
        ver=${ver#*:}; inf "$name" "${ver%%[-+~]*}"
    done <<<"$v"
    for v in "$PREFIX"/opt/node/*/bin/node; do [[ ! -x $v ]] || { v=${v%/bin/node}; inf "node" "${v##*/}"; }; done
    v=$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{ print $1 }' | paste -sd' ') || v=""
    [[ -z $v ]] || tip "не работают службы: $v. Причина: systemctl status ИМЯ"
    [[ ! -e $SYSROOT/run/reboot-required ]] || tip "для обновлений нужна перезагрузка"
}

cmd_info() {
    local t
    state_load
    info_system; info_cpu; info_memory; info_disks; info_network; info_software
    head_ "На что обратить внимание"
    (( ${#INFO_TIPS[@]} )) || say "  замечаний нет"
    for t in "${INFO_TIPS[@]}"; do printf '  %s!%s  %s\n' "$C_YEL" "$C_OFF" "$t"; done
    note "Сайты, сертификаты и копии проверяет ws doctor"
}

# ===== src/cmd/menu.sh =====
# Меню и мастер первого запуска.

check_new_domain() {
    norm_domain "$1" || return 1
    [[ -z ${SITES[$REPLY]:-} ]] || { err "сайт $REPLY уже есть"; return 1; }
}

check_cms_user() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{2,19}$ ]] || { err "3-20 латинских букв, цифр и знаков _.-"; return 1; }; }
check_cms_email() { norm_email "$1" && [[ $REPLY != none ]] || { warn "нужен e-mail"; return 1; }; }

wizard_server() {
    local web=${SRV[web]} db pg fw f2b swap
    local -a items
    # Предлагаем только то, что эта версия умеет устанавливать
    if [[ $READY_WEB == *,* ]]; then
        choose web "Веб-сервер" "${SRV[web]}" "nginx|Nginx (подходит большинству)" \
            "apache|Apache (если нужны файлы .htaccess)" "caddy|Caddy (современный, без .htaccess)"
    else say "Веб-сервер: ${LABEL[$web]}"; fi
    db=none
    if has_item "${SRV[db]}" mariadb; then db=mariadb; elif has_item "${SRV[db]}" mysql; then db=mysql
    elif ! state_exists; then db=mariadb; fi
    if has_item "$READY_DB" mysql; then
        items=("mariadb|MariaDB (подходит всем CMS)")
        # В Debian пакета MySQL нет
        [[ $(os_field ID) == debian ]] || items+=("mysql|MySQL")
        choose db "База данных для CMS" "$db" "${items[@]}" "none|не нужна"
    else
        ask_yesno pg "Установить базу данных MariaDB?" "$([[ $db == none ]] && echo no || echo yes)"
        db=none
        if [[ $pg == yes ]]; then db=mariadb; fi
    fi
    pg=no
    if has_item "${SRV[db]}" postgresql; then pg=yes; fi
    if has_item "$READY_DB" postgresql; then ask_yesno pg "Нужен ещё и PostgreSQL?" "$pg"; fi
    SRV[web]=$web SRV[db]=$db
    if [[ $pg == yes ]]; then server_add_item db postgresql; fi
    ask_yesno fw "Включить файрвол ufw? Снаружи останутся SSH, 80 и 443" "$([[ ${SRV[firewall]} == none ]] && state_exists && echo no || echo yes)"
    if [[ $fw == yes ]]; then SRV[firewall]=ufw; else SRV[firewall]=none; fi
    f2b=${SRV[fail2ban]}
    if [[ $f2b == none ]] && ! state_exists; then f2b=ssh; fi
    choose f2b "Блокировать подбор паролей (fail2ban)?" "$f2b" "ssh|SSH и SFTP" "all|ещё и вход на сайты (не для Cloudflare)" "none|не нужно"
    SRV[fail2ban]=$f2b
    swap_other
    ask_yesno swap "Создать файл подкачки (swap)? Сейчас подкачки $REPLY МБ" "$([[ ${SRV[swap]} == none ]] && { state_exists || (( REPLY > 0 )); } && echo no || echo yes)"
    if [[ $swap == no ]]; then SRV[swap]=none; elif [[ ${SRV[swap]} == none ]]; then
        # Явная просьба при уже имеющейся подкачке: auto её бы не создал
        if (( $(swap_other; echo "$REPLY") > 0 )); then SRV[swap]=2G; else SRV[swap]=auto; fi
    fi
}

wizard_php() { # wizard_php ПРОФИЛЬ ТЕКУЩАЯ -> CHOICE
    local v mark
    local -a items=()
    for v in $PHP_VERSIONS; do
        profile_php_ok "$1" "$v" && has_item "$READY_PHP" "$v" || continue
        if is_eol "${PHP_EOL_DATE[$v]}" && [[ $ALLOW_EOL == no && $v != "$2" ]]; then continue; fi
        mark="PHP $v, исправления безопасности до ${PHP_EOL_DATE[$v]}"
        [[ $v != "${PROFILE[$1/php]:-}" ]] || mark+=" (рекомендуется)"
        items+=("$v|$mark")
    done
    choose CHOICE "Версия PHP" "$2" "${items[@]}"
}

wizard_site() { # добавить сайт в память, без сохранения
    local d p a def e have
    local -a items=()
    ask_text d "Домен (например, example.com)" "" check_new_domain
    for p in "${PROFILES[@]}"; do [[ -z ${PROFILE[$p/rules]:-} ]] || items+=("$p|${PROFILE[$p/label]:-}"); done
    choose p "Что будет на $d?" "" "${items[@]}"
    SITES[$d]=1 TOUCHED[$d]=1
    set_site "$d" profile "$p"
    case ${PROFILE[$p/runtime]:-} in
        php) pick_php "$p"; wizard_php "$p" "$REPLY"; set_site "$d" php "$CHOICE" ;;
        node)
            items=()
            for a in $NODE_VERSIONS; do is_eol "${NODE_EOL_DATE[$a]}" || items+=("$a|Node.js $a, поддержка до ${NODE_EOL_DATE[$a]}"); done
            choose a "Версия Node.js" "$NODE_DEFAULT" "${items[@]}"; set_site "$d" node "$a"
            note "Приложение должно слушать адрес HOST и порт PORT из переменных окружения"
            ask_text a "Что запускать: npm (npm start), npm:команда или файл" npm; set_site "$d" start "$a" ;;
    esac
    if [[ $READY_CMS_INSTALL == yes && ${PROFILE[$p/cli]:-} == yes ]]; then
        ask_yesno a "Установить саму CMS? (нет - только подготовить место)" no
        set_site "$d" install_cms "$a"
        if [[ $a == yes ]]; then
            ask_text a "Название сайта" "$d"; set_site "$d" cms_title "$a"
            ask_text a "Логин администратора" siteadmin check_cms_user; set_site "$d" cms_user "$a"
            def=""
            [[ ${SRV[email]} == none ]] || def=${SRV[email]}
            ask_text a "E-mail администратора" "$def" check_cms_email; set_site "$d" cms_email "$a"
            note "Пароль администратора ws создаст сам: ws site access $d"
        fi
    fi
    if [[ -n ${PROFILE[$p/db]:-} ]]; then
        a=yes
        [[ ${SITE[$d/install_cms]:-no} == yes ]] || ask_yesno a "Создать базу данных?" yes
        if [[ $a == yes ]]; then
            items=() def=""
            have=no
            for e in ${SRV[db]//,/ }; do ! has_item "${PROFILE[$p/db]:-}" "$e" || have=yes; done
            for e in mariadb mysql postgresql; do
                has_item "${PROFILE[$p/db]:-}" "$e" && has_item "$READY_DB" "$e" || continue
                # MariaDB и MySQL вместе нельзя: вторую не предлагаем
                # На сервере уже есть подходящая - другие не предлагаем
                if [[ $have == yes ]] && ! has_item "${SRV[db]}" "$e"; then continue; fi
                if [[ $e == mysql ]] && has_item "${SRV[db]}" mariadb; then continue; fi
                if [[ $e == mysql && $(os_field ID) == debian ]]; then continue; fi
                if [[ $e == mariadb ]] && has_item "${SRV[db]}" mysql; then continue; fi
                items+=("$e|${LABEL[$e]}")
                if [[ -z $def ]] && has_item "${SRV[db]}" "$e"; then def=$e; fi
            done
            e=${items[0]%%|*}
            (( ${#items[@]} == 1 )) || choose e "Какая база?" "${def:-$e}" "${items[@]}"
            set_site "$d" db "$e"
            server_add_item db "$e"
        fi
    fi
    def=no
    [[ $d == *.*.* ]] || def=yes
    ask_yesno a "Обслуживать также www.$d?" "$def"; set_site "$d" www "$a"
    ask_yesno a "Настроить SSL (HTTPS)?" yes; set_site "$d" ssl "$a"
    ask_yesno a "Включить SFTP для загрузки файлов?" yes; set_site "$d" sftp "$a"
    DOMAIN=$d
}

act_first_run() {
    local more
    state_load
    head_ "Первая настройка"
    say "До подтверждения в конце ничего не записывается. Прервать: Ctrl+C."
    wizard_server
    ask_yesno more "Добавить сайт?" yes
    while [[ $more == yes ]]; do
        wizard_site
        ask_yesno more "Добавить ещё сайт?" no
    done
    if (( ${#SITES[@]} )); then wizard_backup; fi
    state_finish "первая настройка"
}

wizard_backup() {
    local a
    ask_yesno a "Делать копии сайтов каждую ночь и хранить последние 7?" "$([[ ${SRV[backup]} == none ]] && state_exists && echo no || echo yes)"
    if [[ $a == no ]]; then SRV[backup]=none; elif [[ ${SRV[backup]} == none ]]; then SRV[backup]=7; fi
}

pick_site() { # pick_site [ключ]: выбрать сайт, у которого ключ не none -> DOMAIN
    local d
    local -a items=()
    sorted_sites
    for d in "${SITE_LIST[@]}"; do [[ -n ${1:-} && ${SITE[$d/$1]} == none ]] || items+=("$d|$d"); done
    (( ${#items[@]} )) || { say "Подходящих сайтов нет."; return 1; }
    choose DOMAIN "Какой сайт?" "" "${items[@]}"
}

act_backup() {
    local a f dom
    local -a items=()
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    choose a "Резервные копии" "" "list|Список" "all|Создать копии всех сайтов" "one|Создать копию одного сайта" "check|Проверить копию"         "restore|Восстановить сайт из копии" "clone|Сделать копию сайта на другом домене" "auto|Ночные копии: включить или выключить" "back|Назад"
    case $a in
        list) backup_list ;;
        all) cmd_backup create all ;;
        one) if pick_site; then cmd_backup create "$DOMAIN"; fi ;;
        check|restore)
            backup_dir
            for f in "$REPLY"/*.tar.gz; do [[ ! -f $f ]] || items+=("$f|${f##*/}"); done
            (( ${#items[@]} )) || { say "Копий пока нет."; return 0; }
            choose f "Какая копия?" "" "${items[@]}"
            if [[ $a == check ]]; then cmd_backup check "$f"; else cmd_restore "$f"; fi ;;
        clone) if pick_site; then dom=$DOMAIN; ask_text f "Новый домен" "" check_new_domain; site_clone "$dom" "$f"; fi ;;
        auto) wizard_backup; state_finish "изменены ночные копии" ;;
        back) return 0 ;;
    esac
}

act_app() {
    local a
    state_load
    pick_site node || return 0
    choose a "$DOMAIN" "" "install|Установить зависимости и запустить" "restart|Перезапустить" "stop|Остановить" "status|Состояние" "logs|Журнал" "back|Назад"
    [[ $a == back ]] || cmd_app "$a" "$DOMAIN"
}

act_add_site() { state_load; wizard_site; state_finish "добавлен сайт $DOMAIN"; }
act_server()   { state_load; wizard_server; state_finish "изменены компоненты сервера"; }

act_edit_site() {
    local d a p
    local -a items=()
    state_load
    sorted_sites
    (( ${#SITE_LIST[@]} )) || { say "Сайтов пока нет."; return 0; }
    for d in "${SITE_LIST[@]}"; do items+=("$d|$d"); done
    choose d "Какой сайт?" "" "${items[@]}"
    head_ "$d"; render_site "$d"; echo
    p=${SITE[$d/profile]}
    items=()
    [[ ${PROFILE[$p/runtime]:-} != php ]] || items+=("php|Сменить версию PHP")
    if [[ ${SITE[$d/www]} == yes ]]; then items+=("www|Отключить www"); else items+=("www|Включить www"); fi
    if [[ ${SITE[$d/ssl]} == yes ]]; then items+=("ssl|Отключить SSL"); else items+=("ssl|Включить SSL"); fi
    if [[ ${SITE[$d/sftp]} == yes ]]; then items+=("sftp|Отключить SFTP"); else items+=("sftp|Включить SFTP"); fi
    if [[ ${SITE[$d/locked]} == yes ]]; then items+=("locked|Открыть сайт для всех"); else items+=("locked|Закрыть сайт паролем"); fi
    if [[ $SANDBOX == no ]]; then items+=("access|Показать пароли" "fix|Исправить права файлов"); fi
    if [[ ${SITE[$d/enabled]} == yes ]]; then items+=("enabled|Отключить сайт"); else items+=("enabled|Включить сайт"); fi
    items+=("remove|Убрать из настроек (файлы и базы останутся)")
    if [[ $SANDBOX == no ]]; then items+=("purge|Удалить полностью: файлы, базу, пользователя"); fi
    items+=("back|Назад")
    choose a "Что сделать?" "" "${items[@]}"
    TOUCHED[$d]=1
    case $a in
        back) return 0 ;;
        access|fix|purge) "site_$a" "$d"; return 0 ;;
        php) wizard_php "$p" "${SITE[$d/php]}"; SITE[$d/php]=$CHOICE ;;
        remove) unset "SITES[$d]" "TOUCHED[$d]" ;;
        *) if [[ $a == locked && ${SITE[$d/locked]} == yes ]]; then site_open_check "$d"; fi
           if [[ ${SITE[$d/$a]} == yes ]]; then SITE[$d/$a]=no; else SITE[$d/$a]=yes; fi ;;
    esac
    if [[ $a == remove ]]; then state_finish "удалён из настроек сайт $d"; else state_finish "изменён сайт $d"; fi
}

menu() {
    local a
    # Лучше отказать сразу, чем после всех вопросов
    [[ $DRY_RUN == yes ]] || require_ready
    state_exists || run_isolated act_first_run
    while :; do
        choose a "ws $WS_VERSION" "" "list|Сайты: список" "add|Сайты: добавить" "edit|Сайты: изменить или убрать" \
            "server|Компоненты сервера" "ssl|SSL: сертификаты и сроки" "backup|Резервные копии и клонирование" "app|Приложения Node.js" \
            "doctor|Диагностика: найти неполадки" "deploy|Применить настройки заново" "check|Проверка системы" "export|Показать все настройки" \
            "history|История изменений" "rollback|Отменить последнее изменение" "info|Сведения о сервере и ресурсы" "exit|Выход"
        case $a in
            list) run_isolated cmd_site list ;;
            add) run_isolated act_add_site ;;
            edit) run_isolated act_edit_site ;;
            server) run_isolated act_server ;;
            ssl) run_isolated cmd_ssl status ;;
            backup) run_isolated act_backup ;;
            app) run_isolated act_app ;;
            doctor) run_isolated cmd_doctor ;;
            deploy) run_isolated cmd_deploy ;;
            check) run_isolated cmd_check ;;
            export) run_isolated cmd_export ;;
            history) run_isolated cmd_history ;;
            rollback) run_isolated cmd_rollback ;;
            info) run_isolated cmd_info ;;
            exit) return 0 ;;
        esac
    done
}

# ===== src/main.sh =====

main() {
    local -a rest=()
    while (( $# )); do
        case $1 in
            --dry-run) DRY_RUN=yes; shift ;;
            --yes|-y) ASSUME_YES=yes; shift ;;
            --allow-eol) ALLOW_EOL=yes; shift ;;
            --root)
                need_arg "$@"
                mkdir -p -- "$2"
                PREFIX=$(cd -- "$2" && pwd)
                [[ $PREFIX != / ]] || die "--root: укажите отдельный каталог"
                SANDBOX=yes; set_paths; shift 2 ;;
            -h|--help) usage; return 0 ;;
            --version) say "ws $WS_VERSION"; return 0 ;;
            *) rest+=("$1"); shift ;;
        esac
    done
    set -- "${rest[@]}"
    set_traps

    # След прерванного запуска убираем до чтения настроек
    if [[ -d $TXN_DIR ]]; then
        if [[ $DRY_RUN == yes ]]; then warn "прошлый запуск был прерван, настройки могут быть неполными"
        else
            run_isolated take_lock
            (( LAST_RC == 0 )) || exit 1
        fi
    fi

    if [[ $SANDBOX == no && -e $LIB_DIR/pending && ${1:-} != deploy ]]; then
        warn "прошлое применение настроек не завершилось. Повторить: ws deploy, отменить: ws rollback"
    fi

    if (( $# == 0 )); then
        if ! interactive; then usage; exit 1; fi
        menu
        return 0
    fi
    local cmd=$1; shift
    case $cmd in
        site) cmd_site "$@" ;;
        server) cmd_server "$@" ;;
        apply) cmd_apply "$@" ;;
        ssl) cmd_ssl "$@" ;;
        app) cmd_app "$@" ;;
        backup) cmd_backup "$@" ;;
        restore) cmd_restore "$@" ;;
        db) cmd_password db "$@" ;;
        sftp) cmd_password sftp "$@" ;;
        profiles|check|info|doctor|deploy|export|history|rollback)
            (( $# == 0 )) || die "лишний параметр: $1"
            "cmd_$cmd" ;;
        help) usage ;;
        *) die "неизвестная команда: $cmd. Справка: ws --help" ;;
    esac
}

[[ -n ${WS_LIB_ONLY:-} ]] || main "$@"
