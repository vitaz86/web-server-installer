# shellcheck shell=bash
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
    [[ ${SRV[mail]} == none ]] || web+=", почта ${MAIL_PORTS// /, }"
    p="${SSH_PORTS[*]}"
    head_ "Файрвол"
    say "  будет включён ufw, снаружи останутся порты: SSH ${p// /, }$web"
    for proto in t u; do
        while read -r p name; do
            [[ -n $p ]] || continue
            if [[ $proto == t ]]; then
                [[ " ${SSH_PORTS[*]} " != *" $p "* ]] || continue
                [[ ${SRV[web]} == none || ( $p != 80 && $p != 443 ) ]] || continue
                [[ ${SRV[mail]} == none || " $MAIL_PORTS " != *" $p "* ]] || continue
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
    fw_mail_ports
    [[ ${SRV[web]} != none ]] || return 0
    run_cmd "порт 80 в файрволе" ufw allow 80/tcp
    run_cmd "порт 443 в файрволе" ufw allow 443/tcp
}

fw_mail_ports() {
    local p added
    if [[ ${SRV[mail]} != none ]]; then
        for p in $MAIL_PORTS; do run_cmd "порт почты $p в файрволе" ufw allow "$p/tcp" comment ws-mail; done
        return 0
    fi
    # Закрываются только порты, которые открыл ws
    added=$(LC_ALL=C ufw show added 2>/dev/null) || added=""
    for p in $MAIL_PORTS; do
        if grep -Eq "^ufw allow $p/tcp comment 'ws-mail'" <<<"$added"; then run_cmd "порт почты $p в файрволе" ufw delete allow "$p/tcp"; fi
    done
}
