# shellcheck shell=bash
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

lock_busy() { [[ -r $LOCK_FILE ]] && ! ( flock -n 9 ) 9<"$LOCK_FILE"; } # другая копия ws работает прямо сейчас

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
