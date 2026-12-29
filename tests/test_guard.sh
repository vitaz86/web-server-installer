# shellcheck shell=bash
# Подкачка, fail2ban, сведения о сервере.
t_g_swap() {
    server; sok --yes --dry-run server set --swap auto; [[ ! -e $F/var/lib/ws/swapfile ]] || fail "пробный запуск"
    sok --yes server set --swap auto; has "2048 МБ"; has "Файл подкачки включён"
    local f=$F/var/lib/ws/swapfile u=$F/etc/systemd/system/var-lib-ws-swapfile.swap
    [[ $(stat -c '%a %s' "$f") == "600 2147483648" ]] || fail "$(stat -c '%a %s' "$f")"; grep -qx 'What=/var/lib/ws/swapfile' "$u" || fail "служба"; [[ ! -e $F/etc/fstab ]] || fail "fstab"
    : > "$CALLS"; sok --yes deploy; ! grep -Eq '^(mkswap|swapoff|fallocate) ' "$CALLS" || fail "повтор: $(cat "$CALLS")"
    SWAP_BUSY=1 sok --yes server set --swap 1g; has "не хватит памяти"; [[ $(stat -c %s "$f") == 2147483648 ]] || fail "занятый файл изменён"
    sok --yes deploy; [[ $(stat -c %s "$f") == 1073741824 && $(grep -c swapfile "$F/proc/swaps") == 1 ]] || fail "размер не изменён"
    : > "$F/proc/swaps"; sno doctor; has "файл подкачки не включён"; sok --yes deploy; grep -q swapfile "$F/proc/swaps" || fail "не включён снова"
    sok --yes server set --swap none; [[ ! -e $f && ! -e $u ]] || fail "не удалён"
}
t_g_swap_refuse() {
    server; local f=$F/var/lib/ws/swapfile x
    CONTAINER=1 sok --yes server set --swap 1G; has "в контейнере"; [[ ! -e $f ]] || fail container
    FS=btrfs sok --yes deploy; has "только на ext4 и xfs"; [[ ! -e $f ]] || fail btrfs
    SWAP_FAIL=1 sok --yes deploy; has "сервер работает без неё"; has "Готово"; [[ ! -e $f && ! -e $F/etc/systemd/system/var-lib-ws-swapfile.swap ]] || fail "остатки"
    echo "/dev/sda2 partition 1048576 0 -2" >> "$F/proc/swaps"; sok --yes server set --swap auto; has "Подкачка уже есть (1024 МБ)"; [[ ! -e $f ]] || fail "лишний файл"
    for x in 100M 2T 0G 5 100G; do sno --yes server set --swap "$x"; has "от 256M до 64G"; done
}
t_g_fail2ban() {
    server; local j=$F/etc/fail2ban/jail.d/ws.conf l; sok --yes server set --fail2ban ssh; has "fail2ban работает"
    grep -qx fail2ban "$F/pkgs" && grep -qx nftables "$F/pkgs" || fail "пакеты"; grep -qx '\[sshd\]' "$j" || fail "нет sshd"; ! grep -q ws- "$j" || fail "лишнее"
    sadd w.ru wordpress --db mariadb; sadd j.ru joomla --db mariadb; sok --yes server set --fail2ban all; has Cloudflare
    grep -q '/var/log/nginx/w.ru.access.log' "$j" && ! grep -q 'j.ru.access' "$j" && grep -q '^          /var/log/nginx/w.ru.error.log' "$j" || fail "$(cat "$j")"
    : > "$CALLS"; sok --yes deploy; ! grep -q 'restart fail2ban' "$CALLS" || fail "лишний перезапуск"
    # Настоящие строки журналов Nginx: закрытый сайт и вход в WordPress
    for l in 1 2 3; do want 401 w.ru / -u ws:bad; done; want 401 w.ru / -u nobody:x; want 401 w.ru /
    l=$(python3 tests/f2b_match.py "$F/etc/fail2ban/filter.d/ws-auth.conf" "$F/var/log/nginx/w.ru.error.log"); [[ $l == $'127.0.0.1\n127.0.0.1\n127.0.0.1\n127.0.0.1' ]] || fail "закрытый сайт: $l $(cat "$F/var/log/nginx/w.ru.error.log")"
    sok --yes site open w.ru; ! grep -q 'w.ru.error' "$j" || fail "открытый сайт остался"; code w.ru /wp-login.php -X POST >/dev/null; code w.ru "/wp-login.php?action=postpass" -X POST >/dev/null; code w.ru /wp-login.php >/dev/null; code w.ru /ru/user/login -X POST >/dev/null; code w.ru "/admin/index.php?route=common/login" -X POST >/dev/null; code w.ru /page -X POST -A 'x "POST /wp-login.php' >/dev/null
    l=$(python3 tests/f2b_match.py "$F/etc/fail2ban/filter.d/ws-login.conf" "$F/var/log/nginx/w.ru.access.log"); [[ $l == $'127.0.0.1\n127.0.0.1\n127.0.0.1' ]] || fail "вход: $l"
    rm "$F/active.fail2ban"; sno doctor; has "fail2ban не работает"
    l=$(cat "$j"); F2B_FAIL=1 sok --yes server set --fail2ban ssh; has "возвращены прежние"; [[ $l == "$(cat "$j")" ]] || fail "не возвращено"
    sok --yes server set --fail2ban none; [[ ! -e $j && ! -e $F/etc/fail2ban/filter.d/ws-login.conf ]] || fail "не убрано"; sno --yes server set --fail2ban yes; has "ssh, all или none"
}
t_g_filters() { # форматы Apache и Caddy
    cat > "$T/a" <<'L'
[Tue Dec 29 10:00:00.123456 2026] [auth_basic:error] [pid 11:tid 12] [client 6.6.6.6:5555] AH01617: user ws: authentication failure for "/": Password Mismatch
[Tue Dec 29 10:00:00.123456 2026] [auth_basic:error] [pid 11:tid 12] [client 7.7.7.7:5555] AH01618: user [client 9.9.9.9] AH01617: not found: /
[Tue Dec 29 10:00:00.123456 2026] [authz_core:error] [pid 11:tid 12] [client 8.8.8.8:5555] AH01630: client denied by server configuration: /x
L
    cat > "$T/c" <<'L'
{"level":"info","ts":1798527600.5241024,"logger":"http.log.access.log0","msg":"handled request","request":{"remote_ip":"6.6.6.6","remote_port":"41342","client_ip":"6.6.6.6","proto":"HTTP/2.0","method":"POST","host":"w.ru","uri":"/wp-login.php","headers":{"User-Agent":["x"]}},"status":200}
{"level":"info","ts":1798527600.5241024,"logger":"http.log.access.log0","msg":"handled request","request":{"remote_ip":"7.7.7.7","remote_port":"41342","client_ip":"7.7.7.7","proto":"HTTP/2.0","method":"GET","host":"w.ru","uri":"/","headers":{"X":["\"request\":{\"remote_ip\":\"9.9.9.9\",\"method\":\"POST\",\"uri\":\"/wp-login.php"]}},"status":200}
L
    ( WS_LIB_ONLY=1; source "$WS"; declare -A SRV=([web]=apache); f2b_filter_auth > "$T/fa"; SRV[web]=caddy; f2b_filter_login > "$T/fc" ) || fail "фильтры"
    [[ $(python3 tests/f2b_match.py "$T/fa" "$T/a") == $'6.6.6.6\n7.7.7.7' ]] || fail "apache: $(python3 tests/f2b_match.py "$T/fa" "$T/a")"
    [[ $(python3 tests/f2b_match.py "$T/fc" "$T/c") == 6.6.6.6 ]] || fail "caddy: $(python3 tests/f2b_match.py "$T/fc" "$T/c") $(cat "$T/fc")"
}
t_g_info() {
    fake ubuntu 26.04; mkdir -p "$T/sys/boot"; : > "$T/sys/boot/vmlinuz-99.0.0-1-generic"; echo "90061.5 1" > "$T/sys/proc/uptime"; echo "0.10 0.20 900.00 1/2 3" > "$T/sys/proc/loadavg"
    printf 'model name\t: Test CPU\n' > "$T/sys/proc/cpuinfo"; echo "cpu 1 1 1 1 1 1 1 1 0 0" > "$T/sys/proc/stat"
    printf 'MemTotal: 2048000 kB\nMemAvailable: 100000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' > "$T/sys/proc/meminfo"
    printf '#!/bin/sh\necho "sda 53687091200 0 disk"\n' > "$T/bin/lsblk"; printf '#!/bin/sh\ncase "$1" in -PTm) echo H; echo "/dev/sda1 ext4 50000 45000 5000 90%% /";; *) echo H; echo "x 1 1 1 7%% /";; esac\n' > "$T/bin/df"; chmod +x "$T"/bin/*
    ok info; for x in "ubuntu 26.04" "Test CPU" "1 дн. 1 ч." "всего 1.9 ГБ, доступно 97 МБ (4%)" "50.0 ГБ, SSD" "ext4, всего 48.8 ГБ, свободно 4.8 ГБ, занято 90%, индексных узлов 7%" "нет подкачки" "заполнен на 90%" "более новое ядро 99.0.0-1-generic" "процессор перегружен" "почти вся память"; do has "$x"; done
    hasnt "строка"; [[ ! -e $T/root/etc ]] || fail "что-то записано"
}
t_g_info_bare() { mkdir -p "$T/s/proc"; WS_SYSROOT=$T/s ok info; has "На что обратить внимание"; hasnt непредвиденный; ok info; hasnt непредвиденный; }
