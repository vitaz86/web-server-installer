# shellcheck shell=bash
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
