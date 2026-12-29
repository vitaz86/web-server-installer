# shellcheck shell=bash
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
