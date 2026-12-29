# shellcheck shell=bash
fake() { # поддельная система: fake ID ВЕРСИЯ
    mkdir -p "$T/sys/etc" "$T/sys/proc" "$T/sys/run/systemd/system"
    printf 'ID=%s\nVERSION_ID="%s"\nPRETTY_NAME="%s %s"\n' "$1" "$2" "$1" "$2" > "$T/sys/etc/os-release"
    printf 'MemTotal: 2048000 kB\nSwapTotal: 0 kB\n' > "$T/sys/proc/meminfo"
    mkdir -p "$T/bin"; printf '#!/bin/sh\n%s\n' "${SS:-}" > "$T/bin/ss"; printf '#!/bin/sh\n%s\n' "${DPKG:-exit 1}" > "$T/bin/dpkg-query"
    chmod +x "$T"/bin/*; export PATH=$T/bin:$PATH WS_SYSROOT=$T/sys
}
t_check_good() { fake ubuntu 26.04; ok check; has "Можно продолжать"; has "порт 80 свободен"; }
t_check_os() { fake ubuntu 22.04; no check; has "не поддерживается"; fake debian 13; ok check; }
t_check_panel() { fake debian 13; mkdir -p "$T/sys/usr/local/mgr5"; no check; has "ISPmanager"; }
t_check_systemd() { fake debian 13; rm -r "$T/sys/run"; no check; has "systemd не запущен"; }
t_check_ports() {
    SS='echo "LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:((\"apache2\",pid=1,fd=4))"' fake ubuntu 24.04
    ok check; has "порт 80 занят: apache2"
    ok --yes server set --web apache; ok check; has "занят выбранным"
}
t_check_db_conflict() {
    DPKG='echo mariadb-server installed; exit 1' fake ubuntu 24.04
    ok check; has "уже установлено: mariadb-server"
    ok --yes server set --db mysql; no check; has "только через выгрузку"
}
t_low_memory() { fake ubuntu 24.04; printf 'MemTotal: 500000 kB\nSwapTotal: 0 kB\n' > "$T/sys/proc/meminfo"; ok check; has "добавьте swap"; }
t_real_run_blocked() { # без песочницы на неподходящей системе запись запрещена
    fake ubuntu 22.04
    [[ ! -e /etc/ws ]] || fail "/etc/ws существует, тест небезопасен"
    OUT=$(bash "$WS" --yes site add a.ru --profile php 2>&1 </dev/null); RC=$?
    (( RC )) || fail "запись разрешена"; [[ ! -e /etc/ws ]] || fail "создан /etc/ws"
}
