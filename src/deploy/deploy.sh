# shellcheck shell=bash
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
    mail_check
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
    mail_plan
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
    mail_write
    relay_write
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
    gen_cleanup "$UNIT_DIR/$MAIL_UNIT"
    gen_cleanup "$MAIL_ETC/"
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
    mail_apply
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
    mail_deploy
    cms_deploy
    [[ $CMS_CHANGED == no ]] || configs_deploy   # задания планировщика
    f2b_deploy
    if [[ -n $CMS_FAILED ]]; then
        die "CMS не установлена:$CMS_FAILED. Остальное готово. Повторить: ws deploy. Отказаться от установки: ws site set ДОМЕН --no-install-cms"
    fi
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
