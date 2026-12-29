# shellcheck shell=bash
# Команды.

usage() {
    cat <<TXT
ws $WS_VERSION - настройка веб-сервера без панели управления

  ws                          меню (при первом запуске - мастер)
  ws site list                список сайтов
  ws site show ДОМЕН          параметры сайта
  ws site add ДОМЕН --profile ТИП [параметры]
  ws site set ДОМЕН [параметры]
  ws site enable|disable ДОМЕН
  ws site remove ДОМЕН        убрать сайт из настроек, файлы и базы не удаляются
  ws site access ДОМЕН        пароли: база, SFTP, вход на закрытый сайт
  ws site open|close ДОМЕН    открыть сайт для всех или закрыть паролем
  ws site fix ДОМЕН           исправить владельца и права файлов после загрузки
  ws site reset ДОМЕН         сделать копию и очистить сайт, CMS на который ставил ws
  ws site clone ОТКУДА КУДА   копия сайта на другом домене, закрытая паролем
  ws site adopt ДОМЕН --profile ТИП --from КАТАЛОГ [--from-db БАЗА]
                              перенести под управление ws сайт, созданный вручную
  ws site purge ДОМЕН         сделать копию и удалить сайт полностью: файлы, базу, пользователя
  ws backup create all|mail|ДОМЕН  копия сайтов (файлы, база, настройки) или почты
  ws backup list [ДОМЕН]
  ws backup check ФАЙЛ        цела ли копия и загружается ли её база
  ws restore ФАЙЛ [--as ДОМЕН]  вернуть сайт из копии, в том числе на новом сервере
  ws doctor                   найти неполадки и показать, чем их исправить
  ws deploy                   привести сервер к сохранённым настройкам
  ws app install ДОМЕН        приложение Node.js: зависимости, сборка и запуск
  ws app restart|stop|status|logs ДОМЕН
  ws app update               свежие выпуски Node.js, приложения перезапускаются
  ws ssl status               сертификаты и сроки
  ws ssl issue ДОМЕН [--skip-dns-check]
  ws mail                     почта: сервер, ящики, DNS, письма с сайтов (справка: ws mail help)
  ws db password ДОМЕН        новый пароль базы
  ws sftp password ДОМЕН      новый пароль SFTP
  ws server show              компоненты сервера
  ws server set [--web nginx|apache|caddy] [--db СПИСОК] [--php СПИСОК] [--node СПИСОК] [--email E]
                [--backup ЧИСЛО|none]   ночные копии всех сайтов, сколько хранить
                [--firewall ufw|none]   файрвол: открыты только SSH, 80 и 443
                [--fail2ban ssh|all|none]   блокировать подбор паролей: SSH или ещё и вход на сайты
                [--swap auto|2G|none]   файл подкачки
                [--mail none]   остановить почтовый сервер (включить: ws mail setup)
                [--mail-spam yes|no]    фильтр спама
  ws profiles                 типы сайтов и требования
  ws info                     сведения о сервере: ОС, процессор, память, диски, сеть, программы
  ws check                    проверка системы, ничего не меняет
  ws export                   все настройки одним файлом
  ws apply ФАЙЛ               применить настройки из файла
  ws history                  история изменений
  ws rollback                 отменить последнее изменение (повторно - вернуть)

Параметры сайта:
  --php 8.4   --node 24   --db mariadb|mysql|postgresql|none   --db-name ИМЯ
  для Node.js: --start npm|npm:КОМАНДА|server.js   --port 3001
  --www | --no-www   --ssl | --no-ssl   --sftp | --no-sftp
  --install-cms | --no-install-cms
  для установки CMS: --cms-title "Название"   --cms-user ЛОГИН   --cms-email E   --cms-lang ru|en

Общие:
  --dry-run     показать изменения и ничего не записывать
  --yes         не спрашивать подтверждение
  --allow-eol   разрешить версии без исправлений безопасности
  --root DIR    песочница: все файлы ws создаются внутри DIR
TXT
}

need_arg() { [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "после $1 нужно значение"; }

need_site() { # -> DOMAIN
    [[ -n ${1:-} ]] || die "укажите домен"
    norm_domain "$1" || exit 1
    DOMAIN=$REPLY
    [[ -n ${SITES[$DOMAIN]:-} ]] || die "сайта $DOMAIN нет. Список: ws site list"
}

set_site() { SITE[$1/$2]=$3; EXPLICIT[$1/$2]=1; }

parse_site_opts() { # parse_site_opts ДОМЕН параметры...
    local d=$1; shift
    while (( $# )); do
        case $1 in
            --profile|--php|--node|--port|--db|--db-name)
                need_arg "$@"
                local key=${1#--}
                set_site "$d" "${key//-/_}" "${2,,}"; shift 2 ;;
            --start) need_arg "$@"; set_site "$d" start "$2"; shift 2 ;;
            --cms-title|--cms-email|--cms-user|--cms-lang)
                need_arg "$@"
                [[ $2 != *[[:cntrl:]]* ]] || die "$1: управляющие символы"
                trim "$2"; [[ -n $REPLY ]] || die "$1: пустое значение"
                local key=${1#--}
                set_site "$d" "${key//-/_}" "$REPLY"; shift 2 ;;
            --www|--ssl|--sftp|--install-cms)
                local key=${1#--}
                set_site "$d" "${key//-/_}" yes; shift ;;
            --no-www|--no-ssl|--no-sftp|--no-install-cms)
                local key=${1#--no-}
                set_site "$d" "${key//-/_}" no; shift ;;
            *) die "неизвестный параметр: $1" ;;
        esac
    done
}

cmd_site() {
    local sub=${1:-list}; (( $# == 0 )) || shift
    state_load
    case $sub in
        list) (( $# == 0 )) || die "лишний параметр: $1"; site_list; return ;;
        add)
            [[ -n ${1:-} ]] || die "укажите домен"
            norm_domain "$1" || exit 1
            DOMAIN=$REPLY; shift
            [[ -z ${SITES[$DOMAIN]:-} ]] || die "сайт $DOMAIN уже есть. Изменить: ws site set $DOMAIN ..."
            SITES[$DOMAIN]=1 TOUCHED[$DOMAIN]=1
            parse_site_opts "$DOMAIN" "$@"
            state_finish "добавлен сайт $DOMAIN" ;;
        set)
            need_site "${1:-}"; shift
            (( $# )) || die "укажите, что изменить"
            TOUCHED[$DOMAIN]=1
            parse_site_opts "$DOMAIN" "$@"
            state_finish "изменён сайт $DOMAIN" ;;
        adopt) site_adopt "$@" ;;
        clone)
            need_site "${1:-}"
            (( $# == 2 )) || die "использование: ws site clone ОТКУДА КУДА"
            site_clone "$DOMAIN" "$2" ;;
        show|enable|disable|remove|open|close|fix|access|reset|purge)
            need_site "${1:-}"
            (( $# == 1 )) || die "лишний параметр: $2"
            case $sub in
                show) render_site "$DOMAIN"; echo ;;
                open) site_open_check "$DOMAIN"; SITE[$DOMAIN/locked]=no; TOUCHED[$DOMAIN]=1; state_finish "сайт $DOMAIN открыт" ;;
                close) SITE[$DOMAIN/locked]=yes; TOUCHED[$DOMAIN]=1; state_finish "сайт $DOMAIN закрыт паролем" ;;
                reset) site_reset "$DOMAIN" ;;
                purge) site_purge "$DOMAIN" ;;
                fix) site_fix "$DOMAIN" ;;
                access) site_access "$DOMAIN" ;;
                enable) SITE[$DOMAIN/enabled]=yes; state_finish "включён сайт $DOMAIN" ;;
                disable) SITE[$DOMAIN/enabled]=no; state_finish "отключён сайт $DOMAIN" ;;
                remove) unset "SITES[$DOMAIN]"; state_finish "удалён из настроек сайт $DOMAIN" ;;
            esac ;;
        *) die "неизвестная команда: ws site $sub" ;;
    esac
}

on_server() { # команда работает только с настоящим сервером
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ $DRY_RUN == no ]] || die "у этой команды нет пробного запуска"
    require_ready
}

site_open_check() { # не открыть случайно незаконченную установку
    local d=$1 p=${SITE[$1/profile]} dir=$PREFIX/var/www/$1/public inst conf
    inst=${PROFILE[$p/installer]:-} conf=${PROFILE[$p/config]:-}
    [[ $SANDBOX == no && -d $dir ]] || return 0
    if [[ -n $inst && -d $dir/$inst ]]; then
        die "$d: сначала удалите каталог установщика public/$inst, иначе сайт смогут переустановить посторонние"
    fi
    if [[ -n $conf && ! -s $dir/$conf ]]; then
        warn "$d: ${PROFILE[$p/label]:-} ещё не установлен (нет $conf). Открытую установку может закончить посторонний"
        if [[ $DRY_RUN == no ]]; then confirm "Всё равно открыть?"; fi
    fi
}

chmod_as_user() { # от имени пользователя сайта: подменённая ссылка не заденет чужие файлы
    cd /
    runuser -u "$1" -- find "$2" -type d -exec chmod 750 {} +
    runuser -u "$1" -- find "$2" -type f -exec chmod 640 {} +
}

site_modes() { # после cms_vars
    local f="cms_modes_${PROFILE[$P/rules]:-}"
    run_cmd "права файлов $1" chmod_as_user "$U" "$PUB"
    if declare -F "$f" >/dev/null && [[ -s $PUB/${PROFILE[$P/config]:-.} ]]; then run_cmd "права настроек $1" "$f"; fi
}

site_fix() {
    local d=$1 u=${SITE[$1/user]} dir=$PREFIX/var/www/$1/public inst
    on_server
    [[ -d $dir ]] || die "нет каталога $dir. Сначала: ws deploy"
    run_cmd "владелец файлов $d" chown -hR "$u:$u" "$dir"
    cms_vars "$d"
    site_modes "$d"
    say "Права исправлены: $d"
    inst=${PROFILE[${SITE[$d/profile]}/installer]:-}
    [[ -z $inst || ! -d $dir/$inst ]] || warn "после установки CMS удалите каталог public/$inst"
}

site_reset() {
    on_server
    warn "Все файлы и база сайта $1 будут удалены после создания копии в /var/backups/ws/sites"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите домен: "
        [[ $REPLY == "$1" ]] || { say "Отменено, ничего не изменено."; return 0; }
    fi
    take_lock
    cms_reset "$1"
    if [[ ${SITE[$1/install_cms]} == yes ]]; then note "Установить CMS заново: ws deploy"; fi
}

site_access() {
    local d=$1 scheme=http
    on_server
    secret_load "$d"
    ssl_select "$d"
    [[ $CERT_KIND != le ]] || scheme=https
    say "Сайт:   $scheme://$d/"
    say "Файлы:  /var/www/$d/public"
    if [[ ${SITE[$d/locked]} == yes ]]; then
        say "Вход на закрытый сайт: ws / ${SECRET[http_password]:-ещё не создан}"
    fi
    if [[ -n ${SECRET[cms_password]:-} && ${SECRET[cms_state]:-} == done ]]; then
        if [[ ${SITE[$d/profile]} == roundcube ]]; then say "Веб-почта: вход адресом и паролем ящика. Ящики: ws mail box list"
        else
            cms_admin "$d"
            say "Админка: $scheme://$d/$REPLY"
            say "        ${SECRET[cms_user]} / ${SECRET[cms_password]} (если не меняли после установки)"
        fi
    fi
    if [[ ${SITE[$d/db]} != none ]]; then
        say "База:   ${SITE[$d/db_name]}, сервер localhost"
        say "        ${SITE[$d/user]} / ${SECRET[db_password]:-пароль неизвестен}"
    fi
    if [[ ${SITE[$d/sftp]} == yes ]]; then
        say "SFTP:   ${SITE[$d/user]} / ${SECRET[sftp_password]:-ещё не создан}, порт SSH, каталог public"
    fi
}

cmd_deploy() {
    state_load
    state_exists || die "настроек ещё нет. Начните с: ws"
    [[ $SANDBOX == no ]] || die "в песочнице ничего не устанавливается"
    [[ $DRY_RUN == yes ]] || require_ready
    validate_all
    deploy_check
    deploy_plan
    if [[ $DRY_RUN == yes ]]; then deploy_files_plan; return 0; fi
    confirm "Применить настройки?"
    deploy
}

cmd_ssl() {
    local sub=${1:-status}; (( $# == 0 )) || shift
    state_load
    case $sub in
        status) on_server; sorted_sites; ssl_status ;;
        issue)
            need_site "${1:-}"; shift
            if [[ ${1:-} == --skip-dns-check ]]; then SKIP_DNS=yes; shift; fi
            (( $# == 0 )) || die "лишний параметр: $1"
            [[ ${SITE[$DOMAIN/ssl]} == yes ]] || die "SSL выключен. Включить: ws site set $DOMAIN --ssl"
            on_server
            deploy_check
            deploy_plan
            confirm "Запросить сертификат для $DOMAIN?"
            deploy
            ssl_select "$DOMAIN"
            [[ $CERT_KIND == le ]] || die "$DOMAIN: сертификат не получен" ;;
        *) die "неизвестная команда: ws ssl $sub" ;;
    esac
}

cmd_password() { # cmd_password db|sftp password ДОМЕН
    local kind=$1
    [[ ${2:-} == password && $# -le 3 ]] || die "использование: ws $kind password ДОМЕН"
    state_load
    need_site "${3:-}"
    on_server
    [[ $kind != sftp || ${SITE[$DOMAIN/sftp]} == yes ]] || die "SFTP выключен. Включить: ws site set $DOMAIN --sftp"
    if [[ $kind == db ]]; then warn "сайт перестанет открываться, пока новый пароль не вписан в настройки CMS"; fi
    confirm "Сменить пароль?"
    take_lock
    if [[ $kind == db ]]; then db_password "$DOMAIN"; else sftp_password "$DOMAIN" new; fi
    say "Пароль сменён. Посмотреть: ws site access $DOMAIN"
}

site_list() {
    local d s
    sorted_sites
    if (( ${#SITE_LIST[@]} == 0 )); then say "Сайтов пока нет."; return 0; fi
    for d in "${SITE_LIST[@]}"; do
        s="${PROFILE[${SITE[$d/profile]:-}/label]:-}"
        [[ ${SITE[$d/php]:-none} == none ]] || s+=", PHP ${SITE[$d/php]}"
        [[ ${SITE[$d/node]:-none} == none ]] || s+=", Node.js ${SITE[$d/node]}"
        [[ ${SITE[$d/db]:-none} == none ]] || s+=", ${LABEL[${SITE[$d/db]}]:-${SITE[$d/db]}}"
        [[ ${SITE[$d/ssl]:-no} == no ]] || s+=", SSL"
        [[ ${SITE[$d/locked]:-no} == no ]] || s+=" (закрыт паролем)"
        [[ ${SITE[$d/enabled]:-yes} == yes ]] || s+=" (отключён)"
        printf '  %-30s %s\n' "$d" "$s"
    done
}

cmd_server() {
    local sub=${1:-show} key; (( $# == 0 )) || shift
    state_load
    case $sub in
        show) (( $# == 0 )) || die "лишний параметр: $1"; render_server; echo ;;
        set)
            (( $# )) || die "укажите, что изменить"
            while (( $# )); do
                case $1 in
                    --web|--db|--php|--node|--email|--backup|--firewall|--fail2ban|--swap|--mail|--mail-spam) need_arg "$@"; key=${1#--}; SRV[${key//-/_}]=$2; [[ $1 != --mail || $2 != none ]] || mail_stop; shift 2 ;;
                    *) die "неизвестный параметр: $1" ;;
                esac
            done
            state_finish "изменены компоненты сервера" ;;
        *) die "неизвестная команда: ws server $sub" ;;
    esac
}

cmd_profiles() {
    local p req db
    for p in "${PROFILES[@]}"; do
        req="" db=${PROFILE[$p/db]:-}
        case ${PROFILE[$p/runtime]:-} in
            php) req="PHP"; [[ -z ${PROFILE[$p/php_min]:-} ]] || req+=" от ${PROFILE[$p/php_min]:-}"; req+=", обычно ${PROFILE[$p/php]:-}" ;;
            node) req="Node.js" ;;
            static) req="без PHP" ;;
        esac
        printf '  %-12s %s: %s; база: %s\n' "$p" "${PROFILE[$p/label]:-}" "$req" "${db:-не нужна}"
    done
}

cmd_check() {
    state_load
    head_ "Проверка системы"
    run_checks
    if (( CHECK_FATAL )); then say "Сервер не подходит, препятствий: $CHECK_FATAL"; exit 1; fi
    say "Можно продолжать. Предупреждений: $CHECK_WARN"
}

cmd_export() {
    local d
    state_load
    render_server; echo
    sorted_sites
    for d in "${SITE_LIST[@]}"; do echo; render_site "$d"; echo; done
}

cmd_apply() {
    (( $# == 1 )) || die "использование: ws apply ФАЙЛ"
    local d missing=""
    state_load
    config_parse "$1" any
    sorted_sites
    for d in "${SITE_LIST[@]}"; do [[ -n ${TOUCHED[$d]:-} ]] || missing+=" $d"; done
    [[ -z $missing ]] || warn "нет в файле, остаются без изменений:$missing"
    state_finish "применён файл ${1##*/}"
}

cmd_history() {
    local i
    history_ids
    if (( ${#HISTORY[@]} == 0 )); then say "Изменений ещё не было."; return 0; fi
    for (( i = ${#HISTORY[@]} - 1; i >= 0; i-- )); do
        printf '  %s  %s\n' "${HISTORY[i]}" "$(head -1 "$HISTORY_DIR/${HISTORY[i]}/message")"
    done
}

cmd_rollback() {
    local id dir kind n path msg
    history_ids
    (( ${#HISTORY[@]} > 0 )) || die "отменять нечего"
    id=${HISTORY[-1]} dir=$HISTORY_DIR/${HISTORY[-1]}
    msg=$(head -1 "$dir/message")
    say "Последнее изменение: $msg ($id)"
    while read -r kind n path; do
        if [[ $kind == new ]]; then say "  - убрать $path"; else say "  ~ вернуть $path"; fi
    done < "$dir/journal"
    if [[ $DRY_RUN == yes ]]; then say "Пробный запуск: ничего не записано."; return 0; fi
    require_ready
    [[ $SANDBOX == yes ]] || note "Файлы сайтов, базы и установленные пакеты останутся на месте"
    confirm "Отменить?"
    take_lock
    history_ids
    [[ ${HISTORY[-1]} == "$id" ]] || die "настройки только что изменил другой процесс, повторите команду"
    txn_begin "отмена: $msg"
    while read -r kind n path; do
        case $kind in
            new) txn_remove "$path" ;;
            old) txn_write "$path" "$(stat -c %a -- "$dir/$n")" "$(cat -- "$dir/$n")" ;;
        esac
    done < "$dir/journal"
    state_load
    validate_all
    [[ $SANDBOX == yes ]] || deploy_check
    txn_commit
    say "${C_GRN}Изменение отменено.${C_OFF}"
    if [[ $SANDBOX == no ]]; then deploy; fi
}
