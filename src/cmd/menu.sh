# shellcheck shell=bash
# Меню и мастер первого запуска.

check_new_domain() {
    norm_domain "$1" || return 1
    [[ -z ${SITES[$REPLY]:-} ]] || { err "сайт $REPLY уже есть"; return 1; }
}

check_cms_user() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{2,19}$ ]] || { err "3-20 латинских букв, цифр и знаков _.-"; return 1; }; }
check_cms_email() { norm_email "$1" && [[ $REPLY != none ]] || { warn "нужен e-mail"; return 1; }; }

wizard_server() {
    local web=${SRV[web]} db pg fw f2b swap
    local -a items
    # Предлагаем только то, что эта версия умеет устанавливать
    if [[ $READY_WEB == *,* ]]; then
        choose web "Веб-сервер" "${SRV[web]}" "nginx|Nginx (подходит большинству)" \
            "apache|Apache (если нужны файлы .htaccess)" "caddy|Caddy (современный, без .htaccess)"
    else say "Веб-сервер: ${LABEL[$web]}"; fi
    db=none
    if has_item "${SRV[db]}" mariadb; then db=mariadb; elif has_item "${SRV[db]}" mysql; then db=mysql
    elif ! state_exists; then db=mariadb; fi
    if has_item "$READY_DB" mysql; then
        items=("mariadb|MariaDB (подходит всем CMS)")
        # В Debian пакета MySQL нет
        [[ $(os_field ID) == debian ]] || items+=("mysql|MySQL")
        choose db "База данных для CMS" "$db" "${items[@]}" "none|не нужна"
    else
        ask_yesno pg "Установить базу данных MariaDB?" "$([[ $db == none ]] && echo no || echo yes)"
        db=none
        if [[ $pg == yes ]]; then db=mariadb; fi
    fi
    pg=no
    if has_item "${SRV[db]}" postgresql; then pg=yes; fi
    if has_item "$READY_DB" postgresql; then ask_yesno pg "Нужен ещё и PostgreSQL?" "$pg"; fi
    SRV[web]=$web SRV[db]=$db
    if [[ $pg == yes ]]; then server_add_item db postgresql; fi
    ask_yesno fw "Включить файрвол ufw? Снаружи останутся SSH, 80 и 443" "$([[ ${SRV[firewall]} == none ]] && state_exists && echo no || echo yes)"
    if [[ $fw == yes ]]; then SRV[firewall]=ufw; else SRV[firewall]=none; fi
    f2b=${SRV[fail2ban]}
    if [[ $f2b == none ]] && ! state_exists; then f2b=ssh; fi
    choose f2b "Блокировать подбор паролей (fail2ban)?" "$f2b" "ssh|SSH и SFTP" "all|ещё и вход на сайты (не для Cloudflare)" "none|не нужно"
    SRV[fail2ban]=$f2b
    swap_other
    ask_yesno swap "Создать файл подкачки (swap)? Сейчас подкачки $REPLY МБ" "$([[ ${SRV[swap]} == none ]] && { state_exists || (( REPLY > 0 )); } && echo no || echo yes)"
    if [[ $swap == no ]]; then SRV[swap]=none; elif [[ ${SRV[swap]} == none ]]; then
        # Явная просьба при уже имеющейся подкачке: auto её бы не создал
        if (( $(swap_other; echo "$REPLY") > 0 )); then SRV[swap]=2G; else SRV[swap]=auto; fi
    fi
}

wizard_php() { # wizard_php ПРОФИЛЬ ТЕКУЩАЯ -> CHOICE
    local v mark
    local -a items=()
    for v in $PHP_VERSIONS; do
        profile_php_ok "$1" "$v" && has_item "$READY_PHP" "$v" || continue
        if is_eol "${PHP_EOL_DATE[$v]}" && [[ $ALLOW_EOL == no && $v != "$2" ]]; then continue; fi
        mark="PHP $v, исправления безопасности до ${PHP_EOL_DATE[$v]}"
        [[ $v != "${PROFILE[$1/php]:-}" ]] || mark+=" (рекомендуется)"
        items+=("$v|$mark")
    done
    choose CHOICE "Версия PHP" "$2" "${items[@]}"
}

wizard_site() { # добавить сайт в память, без сохранения
    local d p a def e have
    local -a items=()
    ask_text d "Домен (например, example.com)" "" check_new_domain
    for p in "${PROFILES[@]}"; do [[ -z ${PROFILE[$p/rules]:-} || $p == roundcube ]] || items+=("$p|${PROFILE[$p/label]:-}"); done
    choose p "Что будет на $d?" "" "${items[@]}"
    SITES[$d]=1 TOUCHED[$d]=1
    set_site "$d" profile "$p"
    case ${PROFILE[$p/runtime]:-} in
        php) pick_php "$p"; wizard_php "$p" "$REPLY"; set_site "$d" php "$CHOICE" ;;
        node)
            items=()
            for a in $NODE_VERSIONS; do is_eol "${NODE_EOL_DATE[$a]}" || items+=("$a|Node.js $a, поддержка до ${NODE_EOL_DATE[$a]}"); done
            choose a "Версия Node.js" "$NODE_DEFAULT" "${items[@]}"; set_site "$d" node "$a"
            note "Приложение должно слушать адрес HOST и порт PORT из переменных окружения"
            ask_text a "Что запускать: npm (npm start), npm:команда или файл" npm; set_site "$d" start "$a" ;;
    esac
    if [[ $READY_CMS_INSTALL == yes && ${PROFILE[$p/cli]:-} == yes ]]; then
        ask_yesno a "Установить саму CMS? (нет - только подготовить место)" no
        set_site "$d" install_cms "$a"
        if [[ $a == yes ]]; then
            ask_text a "Название сайта" "$d"; set_site "$d" cms_title "$a"
            ask_text a "Логин администратора" siteadmin check_cms_user; set_site "$d" cms_user "$a"
            def=""
            [[ ${SRV[email]} == none ]] || def=${SRV[email]}
            ask_text a "E-mail администратора" "$def" check_cms_email; set_site "$d" cms_email "$a"
            note "Пароль администратора ws создаст сам: ws site access $d"
        fi
    fi
    if [[ -n ${PROFILE[$p/db]:-} ]]; then
        a=yes
        [[ ${SITE[$d/install_cms]:-no} == yes ]] || ask_yesno a "Создать базу данных?" yes
        if [[ $a == yes ]]; then
            items=() def=""
            have=no
            for e in ${SRV[db]//,/ }; do ! has_item "${PROFILE[$p/db]:-}" "$e" || have=yes; done
            for e in mariadb mysql postgresql; do
                has_item "${PROFILE[$p/db]:-}" "$e" && has_item "$READY_DB" "$e" || continue
                # MariaDB и MySQL вместе нельзя: вторую не предлагаем
                # На сервере уже есть подходящая - другие не предлагаем
                if [[ $have == yes ]] && ! has_item "${SRV[db]}" "$e"; then continue; fi
                if [[ $e == mysql ]] && has_item "${SRV[db]}" mariadb; then continue; fi
                if [[ $e == mysql && $(os_field ID) == debian ]]; then continue; fi
                if [[ $e == mariadb ]] && has_item "${SRV[db]}" mysql; then continue; fi
                items+=("$e|${LABEL[$e]}")
                if [[ -z $def ]] && has_item "${SRV[db]}" "$e"; then def=$e; fi
            done
            e=${items[0]%%|*}
            (( ${#items[@]} == 1 )) || choose e "Какая база?" "${def:-$e}" "${items[@]}"
            set_site "$d" db "$e"
            server_add_item db "$e"
        fi
    fi
    def=no
    [[ $d == *.*.* ]] || def=yes
    ask_yesno a "Обслуживать также www.$d?" "$def"; set_site "$d" www "$a"
    ask_yesno a "Настроить SSL (HTTPS)?" yes; set_site "$d" ssl "$a"
    ask_yesno a "Включить SFTP для загрузки файлов?" yes; set_site "$d" sftp "$a"
    DOMAIN=$d
}

act_first_run() {
    local more
    state_load
    head_ "Первая настройка"
    say "До подтверждения в конце ничего не записывается. Прервать: Ctrl+C."
    wizard_server
    ask_yesno more "Добавить сайт?" yes
    while [[ $more == yes ]]; do
        wizard_site
        ask_yesno more "Добавить ещё сайт?" no
    done
    if (( ${#SITES[@]} )); then wizard_backup; fi
    ask_yesno more "Установить почтовый сервер с веб-почтой (ящики на своём домене)?" no
    [[ $more == no ]] || wizard_mail
    state_finish "первая настройка"
}

wizard_backup() {
    local a
    ask_yesno a "Делать копии сайтов каждую ночь и хранить последние 7?" "$([[ ${SRV[backup]} == none ]] && state_exists && echo no || echo yes)"
    if [[ $a == no ]]; then SRV[backup]=none; elif [[ ${SRV[backup]} == none ]]; then SRV[backup]=7; fi
}

pick_site() { # pick_site [ключ]: выбрать сайт, у которого ключ не none -> DOMAIN
    local d
    local -a items=()
    sorted_sites
    for d in "${SITE_LIST[@]}"; do [[ -n ${1:-} && ${SITE[$d/$1]} == none ]] || items+=("$d|$d"); done
    (( ${#items[@]} )) || { say "Подходящих сайтов нет."; return 1; }
    choose DOMAIN "Какой сайт?" "" "${items[@]}"
}

act_backup() {
    local a f dom
    local -a items=()
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    choose a "Резервные копии" "" "list|Список" "all|Создать копии всех сайтов" "one|Создать копию одного сайта" "check|Проверить копию"         "restore|Восстановить сайт из копии" "clone|Сделать копию сайта на другом домене" "auto|Ночные копии: включить или выключить" "back|Назад"
    case $a in
        list) backup_list ;;
        all) cmd_backup create all ;;
        one) if pick_site; then cmd_backup create "$DOMAIN"; fi ;;
        check|restore)
            backup_dir
            for f in "$REPLY"/*.tar.gz; do [[ ! -f $f ]] || items+=("$f|${f##*/}"); done
            (( ${#items[@]} )) || { say "Копий пока нет."; return 0; }
            choose f "Какая копия?" "" "${items[@]}"
            if [[ $a == check ]]; then cmd_backup check "$f"; else cmd_restore "$f"; fi ;;
        clone) if pick_site; then dom=$DOMAIN; ask_text f "Новый домен" "" check_new_domain; site_clone "$dom" "$f"; fi ;;
        auto) wizard_backup; state_finish "изменены ночные копии" ;;
        back) return 0 ;;
    esac
}

act_app() {
    local a
    state_load
    pick_site node || return 0
    choose a "$DOMAIN" "" "install|Установить зависимости и запустить" "restart|Перезапустить" "stop|Остановить" "status|Состояние" "logs|Журнал" "back|Назад"
    [[ $a == back ]] || cmd_app "$a" "$DOMAIN"
}

act_add_site() { state_load; wizard_site; state_finish "добавлен сайт $DOMAIN"; }
act_server()   { state_load; wizard_server; state_finish "изменены компоненты сервера"; }

act_edit_site() {
    local d a p
    local -a items=()
    state_load
    sorted_sites
    (( ${#SITE_LIST[@]} )) || { say "Сайтов пока нет."; return 0; }
    for d in "${SITE_LIST[@]}"; do items+=("$d|$d"); done
    choose d "Какой сайт?" "" "${items[@]}"
    head_ "$d"; render_site "$d"; echo
    p=${SITE[$d/profile]}
    items=()
    [[ ${PROFILE[$p/runtime]:-} != php ]] || items+=("php|Сменить версию PHP")
    if [[ ${SITE[$d/www]} == yes ]]; then items+=("www|Отключить www"); else items+=("www|Включить www"); fi
    if [[ ${SITE[$d/ssl]} == yes ]]; then items+=("ssl|Отключить SSL"); else items+=("ssl|Включить SSL"); fi
    if [[ ${SITE[$d/sftp]} == yes ]]; then items+=("sftp|Отключить SFTP"); else items+=("sftp|Включить SFTP"); fi
    if [[ ${SITE[$d/locked]} == yes ]]; then items+=("locked|Открыть сайт для всех"); else items+=("locked|Закрыть сайт паролем"); fi
    if [[ $SANDBOX == no ]]; then items+=("access|Показать пароли" "fix|Исправить права файлов"); fi
    if [[ ${SITE[$d/enabled]} == yes ]]; then items+=("enabled|Отключить сайт"); else items+=("enabled|Включить сайт"); fi
    items+=("remove|Убрать из настроек (файлы и базы останутся)")
    if [[ $SANDBOX == no ]]; then items+=("purge|Удалить полностью: файлы, базу, пользователя"); fi
    items+=("back|Назад")
    choose a "Что сделать?" "" "${items[@]}"
    TOUCHED[$d]=1
    case $a in
        back) return 0 ;;
        access|fix|purge) "site_$a" "$d"; return 0 ;;
        php) wizard_php "$p" "${SITE[$d/php]}"; SITE[$d/php]=$CHOICE ;;
        remove) unset "SITES[$d]" "TOUCHED[$d]" ;;
        *) if [[ $a == locked && ${SITE[$d/locked]} == yes ]]; then site_open_check "$d"; fi
           if [[ ${SITE[$d/$a]} == yes ]]; then SITE[$d/$a]=no; else SITE[$d/$a]=yes; fi ;;
    esac
    if [[ $a == remove ]]; then state_finish "удалён из настроек сайт $d"; else state_finish "изменён сайт $d"; fi
}

menu() {
    local a
    # Лучше отказать сразу, чем после всех вопросов
    [[ $DRY_RUN == yes ]] || require_ready
    state_exists || run_isolated act_first_run
    while :; do
        choose a "ws $WS_VERSION" "" "list|Сайты: список" "add|Сайты: добавить" "edit|Сайты: изменить или убрать" \
            "server|Компоненты сервера" "ssl|SSL: сертификаты и сроки" "backup|Резервные копии и клонирование" "app|Приложения Node.js" \
            "doctor|Диагностика: найти неполадки" "deploy|Применить настройки заново" "check|Проверка системы" "export|Показать все настройки" \
            "history|История изменений" "rollback|Отменить последнее изменение" "info|Сведения о сервере и ресурсы" "mail|Почта: сервер, ящики, письма с сайтов" "exit|Выход"
        case $a in
            list) run_isolated cmd_site list ;;
            add) run_isolated act_add_site ;;
            edit) run_isolated act_edit_site ;;
            server) run_isolated act_server ;;
            ssl) run_isolated cmd_ssl status ;;
            backup) run_isolated act_backup ;;
            app) run_isolated act_app ;;
            doctor) run_isolated cmd_doctor ;;
            deploy) run_isolated cmd_deploy ;;
            check) run_isolated cmd_check ;;
            export) run_isolated cmd_export ;;
            history) run_isolated cmd_history ;;
            rollback) run_isolated cmd_rollback ;;
            info) run_isolated cmd_info ;;
            mail) run_isolated act_mail ;;
            exit) return 0 ;;
        esac
    done
}
