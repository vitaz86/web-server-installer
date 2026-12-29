# shellcheck shell=bash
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
            case ${PROFILE[${SITE[$d/profile]}/rules]} in wordpress|opencart|drupal|roundcube) f=$dir/$d.access.log ;; *) continue ;; esac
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
    local url='/+(?:wp-login\.php(?!\?action=postpass)|\S*index\.php\?\S*route=(?:common|account)/login|(?:[a-z-]{2,7}/)?user/login|(?:index\.php)?\?_task=login)'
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
            say "  fail2ban: блокировка за подбор паролей SSH, SFTP, закрытых сайтов и входа в WordPress, OpenCart, Drupal и веб-почту"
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
