# shellcheck shell=bash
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
