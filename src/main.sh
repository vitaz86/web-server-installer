# shellcheck shell=bash

main() {
    local -a rest=()
    while (( $# )); do
        case $1 in
            --dry-run) DRY_RUN=yes; shift ;;
            --yes|-y) ASSUME_YES=yes; shift ;;
            --allow-eol) ALLOW_EOL=yes; shift ;;
            --root)
                need_arg "$@"
                mkdir -p -- "$2"
                PREFIX=$(cd -- "$2" && pwd)
                [[ $PREFIX != / ]] || die "--root: укажите отдельный каталог"
                SANDBOX=yes; set_paths; shift 2 ;;
            -h|--help) usage; return 0 ;;
            --version) say "ws $WS_VERSION"; return 0 ;;
            *) rest+=("$1"); shift ;;
        esac
    done
    set -- "${rest[@]}"
    set_traps

    # След прерванного запуска убираем до чтения настроек
    if [[ -d $TXN_DIR ]]; then
        if [[ $DRY_RUN == yes ]]; then warn "прошлый запуск был прерван, настройки могут быть неполными"
        else
            run_isolated take_lock
            (( LAST_RC == 0 )) || exit 1
        fi
    fi

    if [[ $SANDBOX == no && -e $LIB_DIR/pending && ${1:-} != deploy ]] && ! lock_busy; then
        warn "прошлое применение настроек не завершилось. Повторить: ws deploy, отменить: ws rollback"
    fi

    if (( $# == 0 )); then
        if ! interactive; then usage; exit 1; fi
        menu
        return 0
    fi
    local cmd=$1; shift
    case $cmd in
        site) cmd_site "$@" ;;
        server) cmd_server "$@" ;;
        apply) cmd_apply "$@" ;;
        ssl) cmd_ssl "$@" ;;
        app) cmd_app "$@" ;;
        mail) cmd_mail "$@" ;;
        backup) cmd_backup "$@" ;;
        restore) cmd_restore "$@" ;;
        db) cmd_password db "$@" ;;
        sftp) cmd_password sftp "$@" ;;
        profiles|check|info|doctor|deploy|export|history|rollback)
            (( $# == 0 )) || die "лишний параметр: $1"
            "cmd_$cmd" ;;
        help) usage ;;
        *) die "неизвестная команда: $cmd. Справка: ws --help" ;;
    esac
}
