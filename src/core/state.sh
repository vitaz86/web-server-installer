# shellcheck shell=bash
# Состояние: что должно быть на сервере.
#
# Все команды работают одинаково: загрузить -> изменить в памяти -> проверить целиком ->
# показать разницу -> сохранить одной транзакцией. Файлы читаются как данные, не через source.

SRV_KEYS="web db php node email backup firewall fail2ban swap mail mail_spam"
SITE_KEYS="profile user php node port start db db_name www ssl sftp mail locked install_cms cms_title cms_user cms_email cms_lang enabled"

declare -A SRV=() SITE=() SITES=()
declare -A ORIG_SRV=() ORIG_SITE=() ORIG_SITES=()
declare -A TOUCHED=()    # сайты, изменённые этой командой
declare -A EXPLICIT=()   # ключи, заданные явно: домен/ключ
STATE_SUM=""

state_exists() { [[ -f $ETC_DIR/server.conf ]]; }

state_sum() {
    { cat "$ETC_DIR/server.conf" "$SITES_DIR"/*.conf 2>/dev/null || true; } | sha256sum
}

state_load() {
    local f
    SRV=() SITE=() SITES=() TOUCHED=() EXPLICIT=()
    if [[ -d $ETC_DIR && ! -r $ETC_DIR ]]; then die "нет доступа к $ETC_DIR, запустите через sudo"; fi
    STATE_SUM=$(state_sum)
    if state_exists; then config_parse "$ETC_DIR/server.conf" server; fi
    for f in "$SITES_DIR"/*.conf; do
        [[ -f $f ]] || continue
        config_parse "$f" site
        f=${f##*/}
        [[ -n ${SITES[${f%.conf}]:-} ]] || die "$SITES_DIR/$f: имя файла не совпадает с доменом внутри"
    done
    for f in "${!SITES[@]}"; do site_new_keys "$f"; done
    TOUCHED=() EXPLICIT=()
    copy_map SRV ORIG_SRV; copy_map SITE ORIG_SITE; copy_map SITES ORIG_SITES
    server_defaults
}

site_new_keys() { # параметры, которых не было в ранних версиях
    local d=$1
    local k
    SITE[$d/sftp]=${SITE[$d/sftp]:-no}
    SITE[$d/mail]=${SITE[$d/mail]:-none}
    for k in port start; do SITE[$d/$k]=${SITE[$d/$k]:-none}; done
    if [[ ${PROFILE[${SITE[$d/profile]:-}/runtime]:-} == node ]]; then
        [[ ${SITE[$d/start]} != none ]] || SITE[$d/start]=npm
        if [[ ${SITE[$d/port]} == none ]]; then free_port "$d"; SITE[$d/port]=$REPLY; fi
    fi
    for k in cms_title cms_user cms_email cms_lang; do SITE[$d/$k]=${SITE[$d/$k]:-none}; done
    if [[ -z ${SITE[$d/locked]:-} ]]; then
        # Незаконченный сайт на PHP закрыт: иначе веб-установщик CMS пройдёт посторонний
        SITE[$d/locked]=no
        # Если CMS ставит ws, установщик наружу не попадает
        if [[ ${PROFILE[${SITE[$d/profile]:-}/runtime]:-} == php && ${SITE[$d/install_cms]:-no} != yes ]]; then SITE[$d/locked]=yes; fi
    fi
}

free_port() { # первый порт, не занятый другими приложениями и программами -> REPLY
    local p
    for (( p = 3001; p < 4000; p++ )); do
        if name_taken "$1" port "$p"; then continue; fi
        if [[ $SANDBOX == no ]]; then
            port_holder "$p"
            [[ -z $REPLY ]] || continue
        fi
        REPLY=$p; return 0
    done
    die "нет свободного порта от 3001 до 3999"
}

copy_map() {
    local -n from=$1 to=$2
    local k
    to=()
    for k in "${!from[@]}"; do to[$k]=${from[$k]}; done
}

config_parse() { # config_parse ФАЙЛ server|site|any
    local file=$1 kind=$2 line n=0 section="" domain="" key value
    local -A seen=()
    [[ -f $file && -r $file ]] || die "не могу прочитать файл: $file"
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        (( n > 1 )) || line=${line#$'\xEF\xBB\xBF'}   # BOM из Блокнота Windows
        line=${line%$'\r'}
        trim "$line"; line=$REPLY
        [[ -n $line && $line != "#"* ]] || continue
        [[ $line != *[[:cntrl:]]* ]] || die "$file:$n: управляющие символы в строке"
        if [[ $line == "["* ]]; then
            if [[ $line == "[server]" && $kind != site ]]; then
                section=server
            elif [[ $line =~ ^\[site[[:space:]]+([^]]+)\]$ && $kind != server ]]; then
                section=site
                norm_domain "${BASH_REMATCH[1]}" || die "$file:$n: ошибка в имени сайта"
                domain=$REPLY
                SITES[$domain]=1 TOUCHED[$domain]=1
            else
                die "$file:$n: неизвестный раздел: $line"
            fi
            [[ -z ${seen[$section/$domain]:-} ]] || die "$file:$n: раздел повторяется: $line"
            seen[$section/$domain]=1
            continue
        fi
        [[ -n $section ]] || die "$file:$n: строка вне раздела [server] или [site ...]"
        [[ $line =~ ^([a-z][a-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]] || die "$file:$n: ожидается «ключ = значение»: $line"
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        [[ -n $value ]] || die "$file:$n: пустое значение: $key (для отсутствия укажите none)"
        if [[ $section == server ]]; then
            [[ " $SRV_KEYS " == *" $key "* ]] || die "$file:$n: неизвестный параметр сервера: $key"
            [[ -z ${seen[server//$key]:-} ]] || die "$file:$n: параметр повторяется: $key"
            seen[server//$key]=1
            SRV[$key]=$value
        else
            [[ " $SITE_KEYS " == *" $key "* ]] || die "$file:$n: неизвестный параметр сайта: $key"
            [[ -z ${seen[site/$domain/$key]:-} ]] || die "$file:$n: параметр повторяется: $key"
            seen[site/$domain/$key]=1
            SITE[$domain/$key]=$value EXPLICIT[$domain/$key]=1
        fi
    done < "$file"
}

server_defaults() {
    SRV[web]=${SRV[web]:-nginx}
    local k
    for k in db php node email backup firewall fail2ban swap mail mail_spam; do SRV[$k]=${SRV[$k]:-none}; done
}

sorted_sites() { # -> SITE_LIST
    SITE_LIST=()
    if (( ${#SITES[@]} > 0 )); then mapfile -t SITE_LIST < <(printf '%s\n' "${!SITES[@]}" | sort); fi
}

# --- приведение значений ---

server_normalize() {
    local k
    server_defaults
    SRV[web]=${SRV[web],,} SRV[firewall]=${SRV[firewall],,} SRV[fail2ban]=${SRV[fail2ban],,}
    if [[ ${SRV[swap],,} == @(auto|none) ]]; then SRV[swap]=${SRV[swap],,}; else SRV[swap]=${SRV[swap]^^}; fi
    for k in db php node; do norm_list "${SRV[$k],,}"; SRV[$k]=$REPLY; done
    if [[ ${SRV[mail],,} == none ]]; then SRV[mail]=none SRV[mail_spam]=none
    else
        norm_domain "${SRV[mail]}" || die "исправьте имя почтового сервера (mail)"
        SRV[mail]=$REPLY
        [[ ${SRV[mail_spam]} != none ]] || SRV[mail_spam]=yes
        norm_yesno "${SRV[mail_spam]}" || die "фильтр спама (mail_spam): только yes или no"
        SRV[mail_spam]=$REPLY
    fi
    norm_email "${SRV[email]}" || die "исправьте e-mail"
    SRV[email]=$REPLY
}

site_drop_implicit() { # при смене профиля забыть то, что пользователь не задавал сам
    local d=$1 k
    [[ -n ${ORIG_SITE[$d/profile]:-} && ${ORIG_SITE[$d/profile]} != "${SITE[$d/profile]:-}" ]] || return 0
    local p=${SITE[$d/profile]} rt
    rt=${PROFILE[$p/runtime]:-}
    for k in php node; do
        [[ -z ${EXPLICIT[$d/$k]:-} ]] || continue
        if [[ $rt != "$k" ]] || { [[ $k == php && ${SITE[$d/php]} != none ]] && ! profile_php_ok "$p" "${SITE[$d/php]}"; } \
            || [[ ${SITE[$d/$k]} == none ]]; then
            unset "SITE[$d/$k]"
        fi
    done
    if [[ -z ${EXPLICIT[$d/install_cms]:-} && ${PROFILE[$p/cli]:-} != yes ]]; then SITE[$d/install_cms]=no; fi
}

pick_php() { # версия PHP для профиля: из уже выбранных на сервере, иначе рекомендуемая -> REPLY
    local p=$1 rec v tested
    rec=${PROFILE[$p/php]:-}; tested=${PROFILE[$p/php_tested]:-}
    REPLY=${rec:-$PHP_DEFAULT}
    if has_item "${SRV[php]}" "$REPLY"; then return 0; fi
    for v in ${SRV[php]//,/ }; do
        [[ $v != none && -n $tested && -n ${PHP_EOL_DATE[$v]:-} ]] || continue
        if profile_php_ok "$p" "$v" && ver_ge "$tested" "$v" && ! is_eol "${PHP_EOL_DATE[$v]}"; then REPLY=$v; fi
    done
}

site_normalize() {
    local d=$1 k p rt
    p=${SITE[$d/profile]:-}
    [[ -n $p ]] || die "$d: не указан тип сайта (profile). Список: ws profiles"
    profile_exists "$p" || die "$d: неизвестный тип сайта: $p. Список: ws profiles"
    site_drop_implicit "$d"
    rt=${PROFILE[$p/runtime]:-}
    if [[ -z ${SITE[$d/php]:-} ]]; then
        REPLY=none
        if [[ $rt == php ]]; then pick_php "$p"; fi
        SITE[$d/php]=$REPLY
    fi
    if [[ -z ${SITE[$d/node]:-} ]]; then
        REPLY=none
        if [[ $rt == node ]]; then
            REPLY=$NODE_DEFAULT
            if [[ ${SRV[node]} != none ]]; then REPLY=${SRV[node]##*,}; fi
        fi
        SITE[$d/node]=$REPLY
    fi
    if [[ $rt != node ]]; then
        for k in port start; do
            if [[ -n ${EXPLICIT[$d/$k]:-} && ${SITE[$d/$k]} != none ]]; then die "$d: «${PROFILE[$p/label]:-}» не использует $k"; fi
            SITE[$d/$k]=none
        done
    fi
    SITE[$d/db]=${SITE[$d/db]:-none}
    if [[ -z ${SITE[$d/www]:-} ]]; then
        # Для поддоменов www обычно не нужен
        SITE[$d/www]=no
        if [[ $d != *.*.* ]]; then SITE[$d/www]=yes; fi
    fi
    SITE[$d/install_cms]=${SITE[$d/install_cms]:-no}
    norm_yesno "${SITE[$d/install_cms]}" || die "$d: install_cms: только yes или no"
    SITE[$d/install_cms]=$REPLY
    SITE[$d/ssl]=${SITE[$d/ssl]:-no}
    site_new_keys "$d"
    SITE[$d/enabled]=${SITE[$d/enabled]:-yes}
    SITE[$d/mail]=${SITE[$d/mail],,}
    if [[ ${SITE[$d/install_cms]} == yes ]]; then
        # Значения для установщика CMS
        [[ ${SITE[$d/cms_title]} != none ]] || SITE[$d/cms_title]=$d
        [[ ${SITE[$d/cms_user]} != none ]] || SITE[$d/cms_user]=siteadmin
        if [[ ${SITE[$d/cms_email]} == none ]]; then
            SITE[$d/cms_email]=${SRV[email]}
            [[ ${SRV[email]} != none ]] || SITE[$d/cms_email]=admin@$d
        fi
        [[ ${SITE[$d/cms_lang]} != none ]] || SITE[$d/cms_lang]=ru
    fi
    for k in www ssl sftp locked install_cms enabled; do
        norm_yesno "${SITE[$d/$k]}" || die "$d: $k: только yes или no"
        SITE[$d/$k]=$REPLY
    done
    if [[ -z ${SITE[$d/user]:-} ]]; then
        make_user_name "$d"
        if name_taken "$d" user "$REPLY" || name_taken "$d" db_name "$REPLY"; then make_user_name "$d" hash; fi
        SITE[$d/user]=$REPLY
    fi
    if [[ ${SITE[$d/db]} == none ]]; then
        # Имя базы без базы: заданное явно - ошибка, оставшееся от прежних настроек - убрать
        if [[ -n ${EXPLICIT[$d/db_name]:-} && ${SITE[$d/db_name]} != none ]]; then
            die "$d: указано имя базы, но не выбрана СУБД (db)"
        fi
        SITE[$d/db_name]=none
    elif [[ -z ${SITE[$d/db_name]:-} || ${SITE[$d/db_name]} == none ]]; then
        SITE[$d/db_name]=${SITE[$d/user]}
    fi
}

name_taken() { # name_taken ДОМЕН ключ значение: занято ли другим сайтом
    local s
    for s in "${!SITES[@]}"; do
        if [[ $s != "$1" && ${SITE[$s/$2]:-} == "$3" ]]; then return 0; fi
    done
    return 1
}

server_add_item() { # server_add_item ключ значение
    [[ $2 != none ]] || return 0
    has_item "${SRV[$1]}" "$2" && return 0
    norm_list "${SRV[$1]},$2"
    SRV[$1]=$REPLY
}

# --- проверка всего состояния ---

ERRORS=()
bad() { ERRORS+=("$1"); }

validate_all() {
    local d k v p rt s
    ERRORS=()
    has_item "$WEB_SERVERS,none" "${SRV[web]}" || bad "неизвестный веб-сервер: ${SRV[web]} (есть: $WEB_SERVERS)"
    for v in ${SRV[db]//,/ }; do
        has_item "$DB_ENGINES,none" "$v" || bad "неизвестная СУБД: $v (есть: $DB_ENGINES)"
    done
    if has_item "${SRV[db]}" mariadb && has_item "${SRV[db]}" mysql; then
        bad "MariaDB и MySQL нельзя поставить вместе: у них общие каталоги и порт"
    fi
    [[ ${SRV[firewall]} == none || ${SRV[firewall]} == ufw ]] || bad "файрвол (firewall): ufw или none"
    [[ ${SRV[fail2ban]} == @(none|ssh|all) ]] || bad "защита от подбора паролей (fail2ban): ssh, all или none"
    if [[ ${SRV[swap]} != @(none|auto) ]]; then
        if ! swap_size_mb "${SRV[swap]}" || (( REPLY < 256 || REPLY > 65536 )); then bad "подкачка (swap): auto, none или размер от 256M до 64G, например 2G"; fi
    fi
    [[ ${SRV[backup]} == none || ( ${SRV[backup]} =~ ^[1-9][0-9]{0,2}$ && ${SRV[backup]} -le 365 ) ]] || bad "ночные копии (backup): сколько хранить, от 1 до 365, или none"
    for v in ${SRV[php]//,/ }; do check_version PHP "$v" "${ORIG_SRV[php]:-none}"; done
    for v in ${SRV[node]//,/ }; do check_version Node.js "$v" "${ORIG_SRV[node]:-none}"; done

    if [[ ${SRV[mail]} != none ]]; then
        d=${SRV[mail]}
        [[ -n ${SITES[$d]:-} && ${SITE[$d/ssl]:-} == yes && ${SITE[$d/enabled]:-} == yes ]] \
            || bad "почтовому серверу нужен включённый сайт $d с SSL: от него берётся сертификат. Настроить всё сразу: ws mail setup $d. Выключить почту: ws server set --mail none"
        [[ ${SRV[web]} != none ]] || bad "почтовому серверу нужен веб-сервер: через него выпускается сертификат"
    fi

    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        p=${SITE[$d/profile]:-}
        if ! profile_exists "$p"; then bad "$d: неизвестный тип сайта: ${p:-не указан}"; continue; fi
        for k in $SITE_KEYS; do
            [[ -n ${SITE[$d/$k]:-} ]] || { bad "$d: не задан параметр $k"; continue 2; }
        done
        rt=${PROFILE[$p/runtime]:-}
        for k in php node; do
            v=${SITE[$d/$k]}
            if [[ $rt == "$k" ]]; then
                if [[ $v == none ]]; then bad "$d: для «${PROFILE[$p/label]:-}» нужно указать версию $k"
                elif ! has_item "${SRV[$k]}" "$v"; then bad "$d: сайт использует $k $v, но на сервере выбрано: ${SRV[$k]}"
                fi
            elif [[ $v != none ]]; then bad "$d: «${PROFILE[$p/label]:-}» не использует $k, укажите none"
            fi
        done
        if [[ $rt == php && ${SITE[$d/php]} =~ ^[0-9]+\.[0-9]+$ ]] && ! profile_php_ok "$p" "${SITE[$d/php]}"; then
            bad "$d: ${PROFILE[$p/label]:-} требует PHP от ${PROFILE[$p/php_min]:-}, выбрана ${SITE[$d/php]}"
        fi
        if [[ $rt == node ]]; then
            [[ ${SITE[$d/port]} =~ ^[1-9][0-9]{3,4}$ ]] && (( SITE[$d/port] >= 1024 && SITE[$d/port] <= 32767 )) \
                || bad "$d: порт приложения: от 1024 до 32767"
            v=${SITE[$d/start]}
            [[ $v =~ ^npm(:[A-Za-z0-9_:-]+)?$ || ( $v =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*\.(js|mjs|cjs|ts)$ && $v != *..* ) ]] \
                || bad "$d: запуск (start): npm, npm:команда или файл внутри public, например server.js"
        fi
        v=${SITE[$d/db]}
        if [[ $v != none ]]; then
            if ! has_item "$DB_ENGINES" "$v"; then bad "$d: неизвестная СУБД: $v"
            elif ! has_item "${PROFILE[$p/db]:-}" "$v"; then
                bad "$d: ${PROFILE[$p/label]:-} не работает с ${LABEL[$v]} (подходит: ${PROFILE[$p/db]:-база не нужна})"
            elif ! has_item "${SRV[db]}" "$v"; then bad "$d: сайт использует ${LABEL[$v]}, но на сервере выбрано: ${SRV[db]}"
            fi
            [[ ${SITE[$d/db_name]} =~ ^[a-z][a-z0-9_]{0,31}$ ]] \
                || bad "$d: имя базы: латинские строчные буквы, цифры и _, до 32 символов"
        fi
        if [[ ${SITE[$d/install_cms]} == yes ]]; then
            if [[ ${PROFILE[$p/cli]:-} != yes ]]; then bad "$d: автоматическая установка «${PROFILE[$p/label]:-}» не поддерживается"
            elif [[ $v == none && -n ${PROFILE[$p/db]:-} ]]; then bad "$d: для установки CMS нужна база данных (db)"
            fi
            [[ ${SITE[$d/cms_user]} =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{2,19}$ ]] || bad "$d: логин администратора: 3-20 латинских букв, цифр и знаков _.-"
            norm_email "${SITE[$d/cms_email]}" && [[ $REPLY != none ]] || bad "$d: нужен e-mail администратора"
            (( ${#SITE[$d/cms_title]} <= 100 )) || bad "$d: название сайта длиннее 100 символов"
            [[ ${SITE[$d/cms_lang]} == ru || ${SITE[$d/cms_lang]} == en ]] || bad "$d: язык CMS: ru или en"
        fi
        case ${SITE[$d/mail]} in
            none) ;;
            relay|local)
                [[ $rt == php ]] || bad "$d: отправка писем (mail) настраивается только для сайтов на PHP"
                [[ ${SITE[$d/mail]} != local || ${SRV[mail]} != none ]] || bad "$d: письма отправляются через почтовый сервер ws, а он выключен. Другой способ: ws mail relay $d --host ..." ;;
            *) bad "$d: отправка писем (mail): relay, local или none" ;;
        esac
        if [[ $p == roundcube && ${SRV[mail]} == none && ${SITE[$d/enabled]} == yes ]]; then bad "$d: веб-почта работает только с почтовым сервером: ws mail setup ИМЯ"; fi
        for k in www ssl sftp locked install_cms enabled; do
            [[ ${SITE[$d/$k]} == yes || ${SITE[$d/$k]} == no ]] || bad "$d: $k: только yes или no"
        done
        if [[ ! ${SITE[$d/user]} =~ ^ws_[a-z0-9_]{1,29}$ ]]; then bad "$d: недопустимое имя пользователя: ${SITE[$d/user]}"
        elif [[ -n ${ORIG_SITE[$d/user]:-} && ${ORIG_SITE[$d/user]} != "${SITE[$d/user]}" ]]; then
            bad "$d: пользователя существующего сайта менять нельзя"
        fi
        if [[ ${SRV[web]} == none && ${SITE[$d/enabled]} == yes ]]; then bad "$d: для сайта нужен веб-сервер"; fi
        for s in "${SITE_LIST[@]}"; do
            [[ $s > $d ]] || continue
            [[ ${SITE[$d/port]} == none || ${SITE[$s/port]:-} != "${SITE[$d/port]}" ]] || bad "$d и $s: одинаковый порт ${SITE[$d/port]}"
            [[ ${SITE[$s/user]:-} != "${SITE[$d/user]}" ]] || bad "$d и $s: одинаковый пользователь ${SITE[$d/user]}"
            if [[ $v != none && ${SITE[$s/db]:-} == "$v" && ${SITE[$s/db_name]:-} == "${SITE[$d/db_name]}" ]]; then
                bad "$d и $s: одна и та же база ${SITE[$d/db_name]}"
            fi
        done
    done
    (( ${#ERRORS[@]} > 0 )) || return 0
    for v in "${ERRORS[@]}"; do err "$v"; done
    die "настройки не сохранены"
}

check_version() { # check_version PHP|Node.js ВЕРСИЯ "прежние версии"
    local date
    [[ $2 != none ]] || return 0
    if [[ $1 == PHP ]]; then date=${PHP_EOL_DATE[$2]:-}; else date=${NODE_EOL_DATE[$2]:-}; fi
    if [[ -z $date ]]; then
        if [[ $1 == PHP ]]; then bad "неизвестная версия PHP: $2 (есть: $PHP_VERSIONS)"
        else bad "неизвестная версия Node.js: $2 (есть: $NODE_VERSIONS)"; fi
    elif is_eol "$date"; then
        # Уже используемая версия не должна блокировать остальные настройки
        if has_item "$3" "$2" || [[ $ALLOW_EOL == yes ]]; then warn "$1 $2 больше не получает исправлений безопасности (с $date)"
        else bad "$1 $2 больше не получает исправлений безопасности (с $date). Если нужна именно она: --allow-eol"; fi
    fi
}

site_warnings() {
    local d=$1 p t n v=${SITE[$1/php]}
    p=${SITE[$d/profile]}
    t=${PROFILE[$p/php_tested]:-}; n=${PROFILE[$p/note]:-}
    if [[ $v != none && -n $t ]] && ! ver_ge "$t" "$v"; then
        warn "$d: работа ${PROFILE[$p/label]:-} на PHP $v не подтверждена, проверено до $t"
    fi
    [[ -z $n ]] || warn "$d: $n"
    if [[ ${PROFILE[$p/runtime]:-} == php && ${SRV[web]} != apache && ${SRV[web]} != none ]]; then
        note "$d: ${LABEL[${SRV[web]}]} не читает .htaccess, правила для CMS задаёт ws"
    fi
}

# --- разница и сохранение ---

CHANGES=()
state_diff() { # -> CHANGES
    local k d a b s
    CHANGES=()
    for k in $SRV_KEYS; do
        a=${ORIG_SRV[$k]:-} b=${SRV[$k]}
        if [[ -z $a ]]; then [[ $b == none ]] || CHANGES+=("  + сервер: $k = $b")
        elif [[ $a != "$b" ]]; then CHANGES+=("  ~ сервер: $k: $a -> $b"); fi
    done
    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        if [[ -z ${ORIG_SITES[$d]:-} ]]; then
            s=""
            for k in $SITE_KEYS; do [[ ${SITE[$d/$k]} == none ]] || s+=" $k=${SITE[$d/$k]}"; done
            CHANGES+=("  + сайт $d:$s")
            continue
        fi
        for k in $SITE_KEYS; do
            a=${ORIG_SITE[$d/$k]:-} b=${SITE[$d/$k]}
            [[ $a == "$b" ]] || CHANGES+=("  ~ сайт $d: $k: ${a:-не задано} -> $b")
        done
    done
    for d in "${!ORIG_SITES[@]}"; do
        [[ -n ${SITES[$d]:-} ]] || CHANGES+=("  - сайт $d")
    done
}

render_server() {
    local k
    printf '[server]'
    for k in $SRV_KEYS; do printf '\n%s = %s' "$k" "${SRV[$k]}"; done
}
render_site() {
    local k
    printf '[site %s]' "$1"
    for k in $SITE_KEYS; do printf '\n%s = %s' "$k" "${SITE[$1/$k]}"; done
}

state_finish() { # state_finish "описание": проверить, показать, спросить, сохранить
    local msg=$1 d k
    server_normalize
    for d in "${!TOUCHED[@]}"; do
        [[ -n ${SITES[$d]:-} ]] || continue
        site_normalize "$d"
        # Нужные сайту компоненты добавляются на сервер сами, если они известны
        for k in php node db; do server_add_item "$k" "${SITE[$d/$k]}"; done
    done
    validate_all
    state_diff
    if (( ${#CHANGES[@]} == 0 )); then
        if [[ $SANDBOX == no && $DRY_RUN == no && -e $LIB_DIR/pending ]]; then
            say "Настройки те же, но прошлое применение не завершилось. Продолжаю."
            cmd_deploy
        else say "Изменений нет."; fi
        return 0
    fi
    head_ "Изменения"
    printf '%s\n' "${CHANGES[@]}"
    for d in "${!TOUCHED[@]}"; do [[ -z ${SITES[$d]:-} ]] || site_warnings "$d"; done
    if [[ $SANDBOX == no ]]; then
        [[ $DRY_RUN == yes ]] || require_ready
        deploy_check
        deploy_plan
    fi
    if [[ $DRY_RUN == yes ]]; then
        if [[ $SANDBOX == no ]]; then deploy_files_plan; fi
        say "Пробный запуск: ничего не записано."
        return 0
    fi
    if [[ $SANDBOX == yes ]]; then confirm "Сохранить?"; else confirm "Сохранить и применить?"; fi
    state_save "$msg"
    say "${C_GRN}Настройки сохранены.${C_OFF} Отменить: ws rollback"
    if [[ $SANDBOX == yes ]]; then note "Песочница: на сервере ничего не установлено."; else deploy; fi
}

state_save() {
    local d header="# Создано ws. Менять лучше командой ws."
    take_lock
    [[ $(state_sum) == "$STATE_SUM" ]] || die "настройки только что изменил другой процесс, повторите команду"
    txn_begin "$1"
    txn_write "$ETC_DIR/server.conf" 640 "$header"$'\n'"$(render_server)"
    for d in "${!SITES[@]}"; do txn_write "$SITES_DIR/$d.conf" 640 "$header"$'\n'"$(render_site "$d")"; done
    for d in "${!ORIG_SITES[@]}"; do [[ -n ${SITES[$d]:-} ]] || txn_remove "$SITES_DIR/$d.conf"; done
    txn_commit
}
