# shellcheck shell=bash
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
