# shellcheck shell=bash
# ws mail: домены, ящики, псевдонимы, DNS, отправка писем.

mail_usage() {
    cat <<'TXT'
Почтовый сервер
  ws mail check [ИМЯ]           можно ли отправлять почту с этого сервера, ничего не меняет
  ws mail setup ИМЯ [--no-webmail] [--no-spam]
                                установить: Stalwart и веб-почта Roundcube. ИМЯ - например, mail.example.com
  ws mail status                состояние, очередь писем
  ws mail update                свежие выпуски Stalwart и Roundcube
  ws mail restore ФАЙЛ          вернуть всю почту из копии (копия: ws backup create mail)

Домены и ящики
  ws mail domain list
  ws mail domain add|remove ДОМЕН
  ws mail dns ДОМЕН             какие записи DNS нужны и какие уже видны
  ws mail box list [ДОМЕН]
  ws mail box add АДРЕС [--quota 2G] [--name "Имя"] [--random]
  ws mail box password АДРЕС [--random]
  ws mail box quota АДРЕС 5G|none
  ws mail box remove АДРЕС      удалить ящик вместе с письмами
  ws mail alias list
  ws mail alias add АДРЕС КУДА [КУДА...]    второй адрес ящика или пересылка на другие адреса
  ws mail alias remove АДРЕС

Доставка
  ws mail out --host SMTP --port 587 --user ЛОГИН    вся почта сервера уходит через внешний SMTP
  ws mail out direct            отправлять самому, без посредника

Письма с сайтов (функция mail() в PHP), почтовый сервер для этого не обязателен
  ws mail relay ДОМЕН --host SMTP --port 465 --user ЛОГИН [--from АДРЕС] [--limit ПИСЕМ_В_ЧАС]
  ws mail relay ДОМЕН --local [--from АДРЕС] [--limit N]    через ящик на этом сервере
  ws mail relay ДОМЕН --off
  ws mail test ДОМЕН КОМУ       отправить пробное письмо от имени сайта

Пароли запрашиваются; без терминала читается одна строка из stdin.
TXT
}

norm_addr() { # адрес почты -> REPLY, ADDR_NAME, ADDR_DOMAIN
    local a=${1,,}
    [[ $a =~ ^([a-z0-9]([a-z0-9._+-]{0,62}[a-z0-9])?)@([^@]+)$ && $a != *..* ]] || { err "недопустимый адрес: $1"; return 1; }
    ADDR_NAME=${BASH_REMATCH[1]}
    norm_domain "${BASH_REMATCH[3]}" || return 1
    ADDR_DOMAIN=$REPLY REPLY=$ADDR_NAME@$REPLY
}

mail_ready() { # сервер установлен и отвечает
    on_server
    [[ ${SRV[mail]} != none ]] || die "почтового сервера нет. Установить: ws mail setup ИМЯ"
    svc_active "$MAIL_UNIT" || die "почтовый сервер не запущен. Исправить: ws deploy, причина: journalctl -u ws-mail -n 50"
    mail_login || die "почтовый сервер не принимает вход ws. Исправить: ws deploy"
}

declare -A MAIL_DOM=() MAIL_DOM_NAME=() MAIL_BOX=() MAIL_QUOTA=() MAIL_USED=() MAIL_ALIAS=() MAIL_LIST=() MAIL_TO=()
mail_load() { # всё, что есть на сервере
    local rows id a q u x
    MAIL_DOM=() MAIL_DOM_NAME=() MAIL_BOX=() MAIL_QUOTA=() MAIL_USED=() MAIL_ALIAS=() MAIL_LIST=() MAIL_TO=()
    rows=$(mail_rows Domain id name) || die "почтовый сервер не отдал список доменов"
    while IFS=$'\t' read -r id a; do [[ -z $id ]] || MAIL_DOM[$a]=$id MAIL_DOM_NAME[$id]=$a; done <<<"$rows"
    rows=$(mail_rows Account id emailAddress quotas.maxDiskQuota usedDiskQuota aliases) || die "почтовый сервер не отдал список ящиков"
    while IFS=$'\t' read -r id a q u x; do
        # Служебный вход ws - не ящик
        [[ -n $id && $a != "$MAIL_USER" ]] || continue
        MAIL_BOX[$a]=$id MAIL_QUOTA[$a]=$q MAIL_USED[$a]=$u
        for x in ${x//,/ }; do [[ $x == - ]] || MAIL_ALIAS[${x%@*}@${MAIL_DOM_NAME[${x##*@}]:-?}]=$a; done
    done <<<"$rows"
    rows=$(mail_rows MailingList id emailAddress recipients) || die "почтовый сервер не отдал список пересылок"
    while IFS=$'\t' read -r id a x; do [[ -z $id ]] || MAIL_LIST[$a]=$id MAIL_TO[$a]=$x; done <<<"$rows"
}

sorted_keys() { local -n map=$1; (( ${#map[@]} == 0 )) || printf '%s\n' "${!map[@]}" | sort; }

mail_need_domain() { [[ -n ${MAIL_DOM[$1]:-} ]] || die "домена $1 на почтовом сервере нет. Добавить: ws mail domain add $1"; }
mail_need_box() { [[ -n ${MAIL_BOX[$1]:-} ]] || die "ящика $1 нет. Список: ws mail box list"; }
mail_free_addr() { # не занят ли адрес
    [[ -z ${MAIL_BOX[$1]:-} ]] || die "ящик $1 уже есть"
    [[ -z ${MAIL_ALIAS[$1]:-} ]] || die "$1 - уже псевдоним ящика ${MAIL_ALIAS[$1]}"
    [[ -z ${MAIL_LIST[$1]:-} ]] || die "$1 - уже пересылка на ${MAIL_TO[$1]//,/, }"
}

mail_size() { # 2G, 500M -> REPLY в байтах
    [[ ${1^^} =~ ^([1-9][0-9]{0,5})([MG])B?$ ]] || { err "размер: например 500M или 5G"; return 1; }
    REPLY=$(( BASH_REMATCH[1] * 1048576 ))
    [[ ${BASH_REMATCH[2]} == M ]] || REPLY=$((REPLY * 1024))
}
mail_human() { # байты -> REPLY
    if [[ ! $1 =~ ^[0-9]+$ ]]; then REPLY="без ограничения"
    elif (( $1 >= 1073741824 && $1 % 1073741824 == 0 )); then REPLY="$(( $1 / 1073741824 )) ГБ"
    else REPLY="$(( ($1 + 1048575) / 1048576 )) МБ"; fi
}

mail_password() { # mail_password yes|no(случайный) -> MAIL_NEW, MAIL_SHOW=yes, если его надо показать
    local again
    MAIL_NEW="" MAIL_SHOW=no
    if [[ $1 == no ]]; then
        ask_secret MAIL_NEW "Пароль ящика (Enter - создать случайный)"
        if [[ -n $MAIL_NEW ]] && interactive; then
            ask_secret again "Ещё раз"
            [[ $again == "$MAIL_NEW" ]] || die "пароли не совпали, ничего не изменено"
        fi
    fi
    if [[ -z $MAIL_NEW ]]; then MAIL_NEW=$(rand_hex 10) MAIL_SHOW=yes; fi
    (( ${#MAIL_NEW} >= 10 )) || die "пароль короче 10 символов"
}

mail_type_name() { # подтверждение удаления
    [[ $ASSUME_YES == no ]] || return 0
    read_line "Для подтверждения введите $1: "
    [[ $REPLY == "$1" ]] || { say "Отменено, ничего не изменено."; exit 0; }
}

# --- домены ---

cmd_mail_domain() {
    local sub=${1:-list} d a x text="" n
    if [[ $sub == list ]]; then
        (( $# <= 1 )) || die "лишний параметр: $2"
        mail_ready; mail_load
        for d in $(sorted_keys MAIL_DOM); do
            n=0; for a in "${!MAIL_BOX[@]}"; do [[ $a != *@"$d" ]] || n=$((n + 1)); done
            if [[ $d == "${SRV[mail]}" && $n == 0 ]]; then continue; fi
            printf '  %-30s ящиков: %s\n' "$d" "$n"; text=yes
        done
        [[ -n $text ]] || say "Почтовых доменов пока нет. Добавить: ws mail domain add example.com"
        return 0
    fi
    [[ $sub == add || $sub == remove ]] && (( $# == 2 )) || die "использование: ws mail domain list|add|remove ДОМЕН"
    norm_domain "$2" || exit 1
    d=$REPLY
    mail_ready; take_lock; mail_load
    if [[ $sub == add ]]; then
        [[ -z ${MAIL_DOM[$d]:-} ]] || die "домен $d уже есть. Записи DNS: ws mail dns $d"
        mail_do "домен $d" "{\"@type\":\"create\",\"object\":\"Domain\",\"value\":{\"d\":{\"name\":\"$d\",\"certificateManagement\":{\"@type\":\"Manual\"},\"dkimManagement\":{\"@type\":\"Automatic\",\"rotateAfter\":315360000000},\"dnsManagement\":{\"@type\":\"Manual\"}}}}"
        log_event "почтовый домен $d добавлен"
        say "Домен $d добавлен. Первый ящик: ws mail box add info@$d"
        mail_load
        mail_dns "$d"
        return 0
    fi
    mail_need_domain "$d"
    [[ $d != "${SRV[mail]}" ]] || die "$d - имя самого почтового сервера, удалить его нельзя"
    for a in "${!MAIL_BOX[@]}"; do [[ $a != *@"$d" ]] || die "в домене есть ящик $a. Сначала удалите ящики: ws mail box remove $a"; done
    for a in "${!MAIL_ALIAS[@]}"; do [[ $a != *@"$d" ]] || die "адрес $a - псевдоним ящика ${MAIL_ALIAS[$a]}. Сначала: ws mail alias remove $a"; done
    warn "Письма для $d перестанут приниматься, пересылки и ключи DKIM удалятся"
    mail_type_name "$d"
    for a in "${!MAIL_LIST[@]}"; do [[ $a != *@"$d" ]] || run_cmd "удаление пересылки $a" mail_cli delete MailingList --ids "${MAIL_LIST[$a]}"; done
    x=$(mail_rows DkimSignature id domainId) || die "почтовый сервер не отдал ключи DKIM"
    while IFS=$'\t' read -r a n; do
        [[ -z $a || $n != "${MAIL_DOM[$d]}" ]] || run_cmd "удаление ключа DKIM" mail_cli delete DkimSignature --ids "$a"
    done <<<"$x"
    run_cmd "удаление домена $d" mail_cli delete Domain --ids "${MAIL_DOM[$d]}"
    log_event "почтовый домен $d удалён"
    say "Домен $d удалён. Уберите его записи MX и DKIM из DNS."
}

# --- DNS ---

mail_dkim() { # строки «имя значение» ключей домена
    local i out="" got
    for (( i = 0; i < 20; i++ )); do   # ключи создаются в фоне
        if out=$(mail_cli get Domain "$1" --json 2>/dev/null); then
            got=$(python3 -c '
import json, re, sys
zone = re.sub(r"\(\s*(.*?)\s*\)", lambda m: m[1], json.load(sys.stdin).get("dnsZoneFile") or "", flags=re.S)
for m in re.finditer(r"(?m)^(\S+\._domainkey\.\S+?)\.? IN TXT ((?:\"[^\"]*\"\s*)+)", zone):
    print(m[1], "".join(re.findall(r"\"([^\"]*)\"", m[2])))
' <<<"$out") || got=""
            if [[ $(grep -c . <<<"$got") -ge 2 ]]; then printf '%s\n' "$got"; return 0; fi
        fi
        sleep "${WS_DKIM_WAIT:-1}"
    done
    [[ -z ${got:-} ]] || printf '%s\n' "$got"
}

dig_txt() { dig +short +time=3 +tries=2 "$1" TXT 2>/dev/null | sed 's/" "//g; s/^"//; s/"$//' || true; }

DNS_BAD=0
dns_line() { # dns_line ок|нет|другое ТИП ИМЯ ЗНАЧЕНИЕ
    local c=$C_GRN
    [[ $1 == ок ]] || { c=$C_YEL; DNS_BAD=$((DNS_BAD + 1)); }
    printf '  %s%-6s%s %-4s %s\n              %s\n' "$c" "$1" "$C_OFF" "$2" "$3" "$4"
}

mail_dns() { # mail_dns ДОМЕН [quiet]: quiet - только посчитать в DNS_BAD, чего не хватает
    if [[ ${2:-} == quiet ]]; then mail_dns_lines "$1" >/dev/null; return 0; fi
    head_ "Записи DNS для $1"
    mail_dns_lines "$1"
    if (( DNS_BAD )); then
        note "Добавьте их у того, кто обслуживает DNS домена, и повторите: ws mail dns $1. Изменения видны не сразу, иногда через несколько часов"
        note "Если у домена уже есть запись SPF, её нужно дополнить: двух SPF быть не должно"
    fi
    [[ -z $(secret_load mail; printf %s "${SECRET[out_host]:-}") ]] \
        || warn "письма уходят через внешний SMTP: добавьте в SPF то, что просит его инструкция, например include:..."
    note "DMARC начинается с p=none (только наблюдать). Когда письма стабильно доходят, смените на p=quarantine"
}

mail_dns_lines() {
    local d=$1 h=${SRV[mail]} got want n v s keys
    DNS_BAD=0
    got=$(dns_ips "$h" | paste -sd' ') || got=""
    if [[ -n $got ]]; then dns_line ок A "$h" "$got"; else dns_line нет A "$h" "адрес этого сервера"; fi
    got=$(dig +short +time=3 +tries=2 "$d" MX 2>/dev/null) || got=""
    s=нет
    if grep -Eqi "^[0-9]+ ${h//./\\.}\\.?\$" <<<"$got"; then s=ок; elif [[ -n $got ]]; then s=другое; fi
    dns_line "$s" MX "$d" "10 $h."
    got=$(dig_txt "$d" | grep -i '^v=spf1') || got=""
    s=нет want="v=spf1 mx ~all"
    if [[ " $got " == *" mx "* || $got == *" +mx "* || $got == *"a:$h"* ]]; then s=ок want=$got; elif [[ -n $got ]]; then s=другое; fi
    dns_line "$s" TXT "$d" "$want"
    keys=$(mail_dkim "${MAIL_DOM[$d]}")
    [[ -n $keys ]] || { warn "ключи DKIM ещё создаются, повторите через минуту: ws mail dns $d"; DNS_BAD=$((DNS_BAD + 1)); }
    while read -r n v; do
        [[ -n $n ]] || continue
        got=$(dig_txt "$n") s=нет
        if [[ -n ${got//[[:space:]]/} && ${got//[[:space:]]/} == *"${v##*p=}"* ]]; then s=ок; elif [[ -n $got ]]; then s=другое; fi
        dns_line "$s" TXT "$n" "$v"
    done <<<"$keys"
    got=$(dig_txt "_dmarc.$d" | grep -i '^v=DMARC1') || got=""
    if [[ -n $got ]]; then dns_line ок TXT "_dmarc.$d" "$got"; else dns_line нет TXT "_dmarc.$d" "v=DMARC1; p=none; rua=mailto:postmaster@$d"; fi
}

# --- ящики ---

mail_box_value() { # mail_box_value ПАРОЛЬ: часть записи с паролем -> REPLY
    json_str "$1"
    REPLY="\"credentials\":{\"0\":{\"@type\":\"Password\",\"secret\":$REPLY}}"
}

mail_aliases_json() { # псевдонимы ящика целиком: Stalwart заменяет их список -> REPLY
    local a n=0 out=""
    for a in $(sorted_keys MAIL_ALIAS); do
        [[ ${MAIL_ALIAS[$a]} == "$1" ]] || continue
        out+="${out:+,}\"$n\":{\"name\":\"${a%@*}\",\"domainId\":\"${MAIL_DOM[${a##*@}]}\"}"; n=$((n + 1))
    done
    REPLY="\"aliases\":{$out}"
}

mail_box_create() { # mail_box_create АДРЕС ПАРОЛЬ [КВОТА_БАЙТ] [ИМЯ]; после mail_load
    local a=$1 v x first=yes
    mail_box_value "$2"; v="\"@type\":\"User\",\"name\":\"${a%@*}\",\"domainId\":\"${MAIL_DOM[${a##*@}]}\",$REPLY"
    [[ -z ${3:-} ]] || v+=",\"quotas\":{\"maxDiskQuota\":$3}"
    if [[ -n ${4:-} ]]; then json_str "$4"; v+=",\"description\":$REPLY"; fi
    # Адреса postmaster и abuse обязательны для почтового домена: получает первый ящик
    for x in "${!MAIL_BOX[@]}"; do [[ $x != *@"${a##*@}" ]] || first=no; done
    if [[ $first == yes ]]; then
        for x in postmaster abuse; do
            x+=@${a##*@}
            [[ $x == "$a" || -n ${MAIL_ALIAS[$x]:-}${MAIL_LIST[$x]:-} ]] || MAIL_ALIAS[$x]=$a
        done
        mail_aliases_json "$a"; v+=",$REPLY"
    fi
    mail_do "ящик $a" "{\"@type\":\"create\",\"object\":\"Account\",\"value\":{\"n\":{$v}}}"
}

mail_update_box() { mail_do "$1" "{\"@type\":\"update\",\"object\":\"Account\",\"id\":\"${MAIL_BOX[$2]}\",\"value\":{$3}}"; }

mail_how_to() {
    note "Вход - полный адрес. IMAP: ${SRV[mail]}, порт 993, SSL. SMTP: ${SRV[mail]}, порт 465, SSL"
    if any_site profile roundcube; then note "Веб-почта: https://${SRV[mail]}/ (там же ящик меняет свой пароль)"; fi
}

cmd_mail_box() {
    local sub=${1:-list} a q="" name="" random=no x any=no
    (( $# == 0 )) || shift
    if [[ $sub == list ]]; then
        (( $# <= 1 )) || die "лишний параметр: $2"
        x=""; if [[ -n ${1:-} ]]; then norm_domain "$1" || exit 1; x=$REPLY; fi
        mail_ready; mail_load
        for a in $(sorted_keys MAIL_BOX); do
            [[ -z $x || $a == *@"$x" ]] || continue
            any=yes
            mail_human "${MAIL_USED[$a]}"; q=$REPLY
            mail_human "${MAIL_QUOTA[$a]}"
            printf '  %-34s занято %s, предел: %s\n' "$a" "$q" "$REPLY"
        done
        [[ $any == yes ]] || say "Ящиков пока нет. Добавить: ws mail box add info@example.com"
        return 0
    fi
    [[ " add password quota remove " == *" $sub "* && -n ${1:-} ]] || die "использование: ws mail box list|add|password|quota|remove АДРЕС"
    norm_addr "$1" || exit 1
    a=$REPLY; shift
    if [[ $sub == quota ]]; then
        (( $# == 1 )) || die "использование: ws mail box quota АДРЕС 5G|none"
        q=none; if [[ $1 != none ]]; then mail_size "$1" || exit 1; q=$REPLY; fi
        shift
    fi
    while (( $# )); do
        case $sub/$1 in
            add/--quota) need_arg "$@"; mail_size "$2" || exit 1; q=$REPLY; shift 2 ;;
            add/--name) need_arg "$@"; [[ $2 != *[[:cntrl:]]* ]] || die "--name: управляющие символы"; name=$2; shift 2 ;;
            add/--random|password/--random) random=yes; shift ;;
            *) die "неизвестный параметр: $1" ;;
        esac
    done
    mail_ready; mail_load
    if [[ $sub == add ]]; then mail_need_domain "${a##*@}"; mail_free_addr "$a"; else mail_need_box "$a"; fi
    case $sub in
        add)
            mail_password "$random"; take_lock
            mail_box_create "$a" "$MAIL_NEW" "$q" "$name"
            say "Ящик $a создан."
            [[ $MAIL_SHOW == no ]] || say "Пароль: $MAIL_NEW (сохраните, больше он показан не будет)"
            mail_how_to ;;
        password)
            mail_password "$random"; take_lock
            mail_box_value "$MAIL_NEW"; mail_update_box "пароль $a" "$a" "$REPLY"
            say "Пароль $a сменён."
            [[ $MAIL_SHOW == no ]] || say "Пароль: $MAIL_NEW (сохраните, больше он показан не будет)"
            for x in "${!SITES[@]}"; do
                if [[ ${SITE[$x/mail]} == local && $(secret_load "$x"; printf %s "${SECRET[mail_user]:-}") == "$a" ]]; then warn "через этот ящик отправляет письма сайт $x. Обновить его: ws mail relay $x --local --from $a"; fi
            done ;;
        quota)
            take_lock
            if [[ $q == none ]]; then mail_update_box "предел $a" "$a" '"quotas":{}'; else mail_update_box "предел $a" "$a" "\"quotas\":{\"maxDiskQuota\":$q}"; fi
            mail_human "$q"; say "$a: предел - $REPLY" ;;
        remove)
            for x in "${!SITES[@]}"; do
                if [[ ${SITE[$x/mail]} == local && $(secret_load "$x"; printf %s "${SECRET[mail_user]:-}") == "$a" ]]; then die "через этот ящик отправляет письма сайт $x. Сначала: ws mail relay $x --off"; fi
            done
            mail_human "${MAIL_USED[$a]}"
            warn "Ящик $a ($REPLY) будет удалён вместе с письмами и псевдонимами. Сначала сохраню копию всей почты"
            mail_type_name "$a"
            take_lock
            mail_backup -before; say "Копия почты: ${REPLY#"$PREFIX"}"
            run_cmd "удаление ящика $a" mail_cli delete Account --ids "${MAIL_BOX[$a]}"
            say "Ящик $a удалён." ;;
    esac
    [[ $sub == quota ]] || log_event "почта: $sub $a"
}

cmd_mail_alias() {
    local sub=${1:-list} a x box="" to="" any=no
    (( $# == 0 )) || shift
    if [[ $sub == list ]]; then
        (( $# == 0 )) || die "лишний параметр: $1"
        mail_ready; mail_load
        for a in $(sorted_keys MAIL_ALIAS); do any=yes; printf '  %-34s -> %s\n' "$a" "${MAIL_ALIAS[$a]}"; done
        for a in $(sorted_keys MAIL_LIST); do any=yes; printf '  %-34s -> %s\n' "$a" "${MAIL_TO[$a]//,/, }"; done
        [[ $any == yes ]] || say "Псевдонимов и пересылок нет."
        return 0
    fi
    [[ ( $sub == add && $# -ge 2 ) || ( $sub == remove && $# -eq 1 ) ]] || die "использование: ws mail alias add АДРЕС КУДА [КУДА...], ws mail alias remove АДРЕС, ws mail alias list"
    norm_addr "$1" || exit 1
    a=$REPLY; shift
    local -a targets=()
    for x in "$@"; do norm_addr "$x" || exit 1; [[ $REPLY != "$a" ]] || die "адрес не может вести сам на себя"; targets+=("$REPLY"); done
    mail_ready; mail_load; take_lock
    if [[ $sub == remove ]]; then
        if [[ -n ${MAIL_ALIAS[$a]:-} ]]; then
            box=${MAIL_ALIAS[$a]}; unset "MAIL_ALIAS[$a]"
            mail_aliases_json "$box"; mail_update_box "псевдонимы $box" "$box" "$REPLY"
        elif [[ -n ${MAIL_LIST[$a]:-} ]]; then run_cmd "удаление пересылки $a" mail_cli delete MailingList --ids "${MAIL_LIST[$a]}"
        else die "псевдонима $a нет. Список: ws mail alias list"; fi
        say "$a больше не принимает письма."
    else
        mail_need_domain "${a##*@}"; mail_free_addr "$a"
        if (( ${#targets[@]} == 1 )) && [[ -n ${MAIL_BOX[${targets[0]}]:-} ]]; then
            box=${targets[0]} MAIL_ALIAS[$a]=${targets[0]}
            mail_aliases_json "$box"; mail_update_box "псевдонимы $box" "$box" "$REPLY"
            say "$a - второй адрес ящика $box."
        else
            for x in "${targets[@]}"; do
                if [[ -n ${MAIL_DOM[${x##*@}]:-} && -z ${MAIL_BOX[$x]:-}${MAIL_ALIAS[$x]:-}${MAIL_LIST[$x]:-} ]]; then die "адреса $x на этом сервере нет"; fi
                to+="${to:+,}\"$x\":true"
            done
            mail_do "пересылка $a" "{\"@type\":\"create\",\"object\":\"MailingList\",\"value\":{\"n\":{\"name\":\"${a%@*}\",\"domainId\":\"${MAIL_DOM[${a##*@}]}\",\"recipients\":{$to}}}}"
            say "Письма для $a пересылаются: ${targets[*]}"
        fi
    fi
    log_event "почта: псевдоним $sub $a"
}

# --- сервер ---

cmd_mail_setup() {
    local h web=yes spam=yes
    norm_domain "${1:-}" || die "использование: ws mail setup mail.example.com [--no-webmail] [--no-spam]"
    h=$REPLY; shift
    while (( $# )); do
        case $1 in
            --no-webmail) web=no ;;
            --no-spam) spam=no ;;
            *) die "неизвестный параметр: $1" ;;
        esac
        shift
    done
    mail_setup "$h" "$web" "$spam"
    state_finish "почтовый сервер $h"
    [[ $SANDBOX == yes || $DRY_RUN == yes ]] || mail_next
}

mail_setup() { # изменить настройки в памяти
    local h=$1
    if [[ -z ${SITES[$h]:-} ]]; then
        [[ $h == *.*.* ]] || die "нужно отдельное имя, например mail.$h: сам домен $h может понадобиться сайту"
        SITES[$h]=1 TOUCHED[$h]=1
        set_site "$h" ssl yes; set_site "$h" www no; set_site "$h" sftp no
        if [[ $2 == yes ]]; then set_site "$h" profile roundcube; set_site "$h" install_cms yes
        else set_site "$h" profile static; fi
    else
        [[ ${SITE[$h/profile]} != roundcube ]] || SITE[$h/enabled]=yes
        [[ ${SITE[$h/ssl]} == yes ]] || die "у сайта $h выключен SSL. Включить: ws site set $h --ssl"
        [[ $2 == no || ${SITE[$h/profile]} == roundcube ]] || warn "$h - уже сайт «${PROFILE[${SITE[$h/profile]}/label]}», веб-почту вместо него не ставлю"
    fi
    SRV[mail]=$h SRV[mail_spam]=$3
}

mail_stop() { # веб-почта без почтового сервера не работает; ws mail setup включит её снова
    local d
    SRV[mail]=none
    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/profile]} != roundcube || ${SITE[$d/enabled]} == no ]] || { SITE[$d/enabled]=no; note "Веб-почта $d тоже отключится"; }
    done
}

mail_next() {
    head_ "Что дальше"
    say "  1. ws mail domain add example.com      домен, ws покажет записи DNS"
    say "  2. ws mail box add info@example.com    ящик"
    say "  3. ws mail check                       примут ли письма другие серверы"
}

cmd_mail_status() {
    local n rows id from next
    mail_ready; mail_load
    mail_current
    say "Сервер:  ${SRV[mail]}, Stalwart $REPLY, работает"
    say "Спам:    фильтр $([[ ${SRV[mail_spam]} == no ]] && echo выключен || echo включён)"
    say "Ящиков:  ${#MAIL_BOX[@]}, псевдонимов и пересылок: $(( ${#MAIL_ALIAS[@]} + ${#MAIL_LIST[@]} ))"
    secret_load mail
    say "Письма уходят: $([[ -n ${SECRET[out_host]:-} ]] && echo "через ${SECRET[out_host]}:${SECRET[out_port]}" || echo "напрямую")"
    rows=$(mail_rows QueuedMessage id returnPath nextRetry) || rows=""
    n=$(grep -c . <<<"$rows") || n=0
    say "Очередь: $n"
    while IFS=$'\t' read -r id from next; do [[ -z $id ]] || printf '  от %s, следующая попытка %s\n' "$from" "$next"; done < <(head -10 <<<"$rows")
    note "Журнал: journalctl -u ws-mail"
}

ip_reverse() { # 1.2.3.4 -> 4.3.2.1
    local a b c d
    IFS=. read -r a b c d <<<"$1"; REPLY=$d.$c.$b.$a
}

mail_port25() { # открыт ли выход на порт 25: многие хостеры его закрывают
    local h
    for h in gmail-smtp-in.l.google.com mx.yandex.ru; do
        if timeout 10 bash -c "exec 3<>/dev/tcp/$h/25 && IFS= read -r -t 8 x <&3 && [[ \$x == 220* ]]" 2>/dev/null; then return 0; fi
    done
    return 1
}

cmd_mail_check() { # что мешает доставке; ничего не меняет
    local h=${1:-${SRV[mail]}} ip ptr z got mem n=0
    (( $# <= 1 )) || die "лишний параметр: $2"
    [[ $h != none ]] || die "укажите будущее имя сервера: ws mail check mail.example.com"
    norm_domain "$h" || exit 1; h=$REPLY
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    head_ "Проверка почты: $h"
    if command -v dig >/dev/null; then
        ip=$(dns_ips "$h" | grep -v : | head -1) || ip=""
        if [[ -z $ip ]]; then
            doc_bad "у $h нет записи A" "добавьте её в DNS: адрес этого сервера"
            ip=$(ip -o -4 addr show scope global 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4; exit}') || ip=""
        else doc_ok "$h ведёт на $ip"; fi
        if [[ -n $ip ]]; then
            ptr=$(dig +short +time=3 +tries=2 -x "$ip" 2>/dev/null | head -1) || ptr=""
            ptr=${ptr%.}
            if [[ ${ptr,,} == "$h" ]]; then doc_ok "обратная запись (PTR) верна"
            else doc_bad "обратная запись (PTR) адреса $ip: ${ptr:-нет}, а должна быть $h. Gmail и другие отклонят письма" "задаётся в панели хостера VPS, а не у регистратора домена"; fi
            ip_reverse "$ip"
            for z in zen.spamhaus.org bl.spamcop.net b.barracudacentral.org psbl.surriel.com; do
                got=$(dig +short +time=3 +tries=1 "$REPLY.$z" A 2>/dev/null) || got=""
                if [[ $got == 127.* && $got != 127.255.* ]]; then doc_bad "адрес $ip в чёрном списке $z" "попросите исключить его на сайте списка или смените адрес у хостера"; n=1; fi
            done
            (( n )) || doc_ok "в проверенных чёрных списках адреса нет"
        fi
    else doc_warn "записи DNS не проверены: нет программы dig" "apt install bind9-dnsutils"; fi
    if mail_port25; then doc_ok "исходящий порт 25 открыт"
    elif [[ -n $(secret_load mail; printf %s "${SECRET[out_host]:-}") ]]; then doc_ok "исходящий порт 25 закрыт, но письма уходят через внешний SMTP"
    else doc_bad "исходящий порт 25 закрыт: письма на другие серверы не уйдут" "попросите хостера открыть его или отправляйте через внешний SMTP: ws mail out --host ..."; fi
    if [[ ${SRV[mail]} == none ]]; then
        for z in $MAIL_PORTS; do
            port_holder "$z"
            [[ -z $REPLY ]] || doc_bad "порт $z занят: $REPLY" "прежний почтовый сервер нужно остановить"
        done
        mem=$(awk '$1=="MemTotal:"{print int($2/1024)}' "$SYSROOT/proc/meminfo" 2>/dev/null) || mem=0
        (( ${mem:-0} == 0 || mem >= 1400 )) || doc_warn "памяти $mem МБ: для почты вместе с сайтами лучше от 2 ГБ"
    fi
    echo
    if (( DOC_BAD )); then say "Препятствий: $DOC_BAD"; exit 1; fi
    say "Препятствий нет."
}

smtp_opts() { # общие параметры внешнего SMTP -> O_HOST O_PORT O_USER O_FROM O_LIMIT O_MODE
    O_HOST="" O_PORT=587 O_USER="" O_FROM="" O_LIMIT="" O_MODE=relay
    while (( $# )); do
        case $1 in
            --host) need_arg "$@"; norm_domain "$2" || exit 1; O_HOST=$REPLY; shift 2 ;;
            --port) need_arg "$@"; O_PORT=$2; shift 2 ;;
            --user) need_arg "$@"; [[ $2 != *[[:cntrl:]\"]* ]] || die "--user: недопустимые символы"; O_USER=$2; shift 2 ;;
            --from) need_arg "$@"; norm_addr "$2" || exit 1; O_FROM=$REPLY; shift 2 ;;
            --limit) need_arg "$@"; [[ $2 =~ ^[1-9][0-9]{0,4}$ ]] || die "--limit: число писем в час"; O_LIMIT=$2; shift 2 ;;
            --local) O_MODE=local; shift ;;
            --off) O_MODE=none; shift ;;
            *) die "неизвестный параметр: $1" ;;
        esac
    done
    [[ $O_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( O_PORT < 65536 )) || die "--port: обычно 465, 587 или 2525"
}

cmd_mail_out() {
    local pass
    if [[ ${1:-} == direct ]]; then
        (( $# == 1 )) || die "лишний параметр: $2"
        mail_ready; take_lock
        secret_set mail out_host "" out_port "" out_user "" out_password ""
        mail_deploy
        say "Письма отправляются напрямую. Проверить: ws mail check"
        return 0
    fi
    smtp_opts "$@"
    [[ -n $O_HOST && -n $O_USER && $O_MODE == relay && -z $O_FROM$O_LIMIT ]] || die "использование: ws mail out --host SMTP --port 587 --user ЛОГИН, ws mail out direct"
    mail_ready
    ask_secret pass "Пароль для $O_HOST"
    [[ -n $pass ]] || die "пароль пустой, ничего не изменено"
    take_lock
    secret_set mail out_host "$O_HOST" out_port "$O_PORT" out_user "$O_USER" out_password "$pass"
    mail_deploy
    say "Письма уходят через $O_HOST:$O_PORT."
    note "Добавьте в SPF каждого домена то, что просит инструкция $O_HOST"
}

cmd_mail_relay() {
    local d pass old
    need_site "${1:-}"; d=$DOMAIN; shift
    (( $# )) || die "использование: ws mail relay $d --host SMTP --port 465 --user ЛОГИН, --local или --off"
    smtp_opts "$@"
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ $DRY_RUN == no ]] || die "у этой команды нет пробного запуска"
    old=${SITE[$d/mail]}
    TOUCHED[$d]=1
    if [[ $O_MODE == none ]]; then
        SITE[$d/mail]=none
        state_finish "сайт $d не отправляет письма"
        [[ ! -f $ETC_DIR/secrets/$d ]] || secret_set "$d" mail_host "" mail_user "" mail_password ""
        return 0
    fi
    [[ ${PROFILE[${SITE[$d/profile]}/runtime]} == php ]] || die "$d: команда настраивает функцию mail() в PHP. Приложение отправляет письма само: впишите SMTP в его настройки"
    O_LIMIT=${O_LIMIT:-100}
    if [[ $O_MODE == relay ]]; then
        [[ -n $O_HOST && -n $O_USER ]] || die "укажите --host и --user"
        if [[ -z $O_FROM ]]; then
            [[ $O_USER == *@* ]] || die "логин не похож на адрес почты, укажите адрес отправителя: --from noreply@$d"
            norm_addr "$O_USER" || exit 1; O_FROM=$REPLY
        fi
        require_ready
        ask_secret pass "Пароль для $O_USER"
        [[ -n $pass ]] || die "пароль пустой, ничего не изменено"
        take_lock
        secret_set "$d" mail_host "$O_HOST" mail_port "$O_PORT" mail_user "$O_USER" mail_password "$pass" mail_from "$O_FROM" mail_limit "$O_LIMIT"
    else
        [[ -z $O_HOST$O_USER ]] || die "--local: письма идут через этот сервер, --host и --user не нужны"
        O_FROM=${O_FROM:-noreply@$d}
        mail_ready; mail_load; take_lock
        mail_need_domain "${O_FROM##*@}"
        pass=$(rand_hex 16)
        if [[ -n ${MAIL_BOX[$O_FROM]:-} ]]; then
            confirm "Ящик $O_FROM уже есть. Сменить его пароль и отдать его сайту?"
            mail_box_value "$pass"; mail_update_box "пароль $O_FROM" "$O_FROM" "$REPLY"
        else
            mail_free_addr "$O_FROM"
            mail_box_create "$O_FROM" "$pass" 104857600 "$d"
        fi
        secret_set "$d" mail_host 127.0.0.1 mail_port 465 mail_user "$O_FROM" mail_password "$pass" mail_from "$O_FROM" mail_limit "$O_LIMIT"
    fi
    SITE[$d/mail]=$O_MODE
    if [[ $old == "$O_MODE" ]]; then
        # Сами настройки ws не изменились, изменился только доступ
        sorted_sites
        deploy_check
        packages_deploy
        configs_deploy
    else state_finish "сайт $d отправляет письма через $([[ $O_MODE == local ]] && echo 'этот сервер' || echo "$O_HOST")"; fi
    say "Отправитель писем: $O_FROM, не больше $O_LIMIT в час. Проверить: ws mail test $d АДРЕС"
}

cmd_mail_test() {
    local d to out
    need_site "${1:-}"; d=$DOMAIN
    (( $# == 2 )) || die "использование: ws mail test ДОМЕН КОМУ"
    norm_addr "$2" || exit 1; to=$REPLY
    on_server
    [[ ${SITE[$d/mail]} != none ]] || die "$d: отправка писем не настроена: ws mail relay $d --host ..."
    cms_vars "$d"
    relay_cmd "$d"
    local -a cmd; read -ra cmd <<<"$REPLY"
    if out=$(printf 'To: %s\nSubject: ws test %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=utf-8\n\nПробное письмо сайта %s.\n' "$to" "$d" "$d" \
        | as_site "$PREFIX${cmd[0]}" "${cmd[@]:1}" 2>&1); then
        say "Письмо принято сервером ${SECRET[mail_host]}. Если его нет во входящих, проверьте спам и записи DNS."
    else
        [[ -n $out ]] || out=$(tail -n 1 "$ROOT/logs/mail.log" 2>/dev/null) || out=""
        die "$d: письмо не отправлено: ${out:-причина неизвестна}"
    fi
}

cmd_mail() {
    local sub=${1:-help}
    (( $# == 0 )) || shift
    if [[ $sub == help ]]; then mail_usage; return 0; fi
    state_load
    case $sub in
        setup|domain|box|alias|check|out|relay|test) "cmd_mail_$sub" "$@" ;;
        status) (( $# == 0 )) || die "лишний параметр: $1"; cmd_mail_status ;;
        dns)
            (( $# == 1 )) || die "использование: ws mail dns ДОМЕН"
            norm_domain "$1" || exit 1; DOMAIN=$REPLY
            mail_ready; mail_load; mail_need_domain "$DOMAIN"; mail_dns "$DOMAIN" ;;
        update)
            (( $# == 0 )) || die "лишний параметр: $1"
            mail_ready; take_lock; sorted_sites; mail_update; webmail_update ;;
        restore)
            (( $# == 1 )) || die "использование: ws mail restore ФАЙЛ. Список: ws backup list mail"
            on_server; sorted_sites
            if [[ $1 != */* && ! -e $1 ]]; then mail_backup_dir; mail_restore "$REPLY/$1"; else mail_restore "$1"; fi ;;
        *) die "неизвестная команда: ws mail $sub. Справка: ws mail help" ;;
    esac
}

# --- мастер и меню ---

check_mail_host() {
    norm_domain "$1" || return 1
    [[ $REPLY == *.*.* || -n ${SITES[$REPLY]:-} ]] || { err "нужно отдельное имя, например mail.$REPLY"; return 1; }
}

wizard_mail() { # изменить настройки в памяти
    local h web spam
    note "Нужен чистый IP-адрес, открытый порт 25 и обратная запись PTR у хостера. Проверить заранее: ws mail check ИМЯ"
    ask_text h "Имя почтового сервера (например, mail.example.com)" "" check_mail_host
    ask_yesno web "Установить веб-почту Roundcube на https://$h?" yes
    ask_yesno spam "Включить фильтр спама?" yes
    mail_setup "$h" "$web" "$spam"
}

act_mail() {
    local a x y
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    local -a items=("relay|Письма с сайта: через внешний SMTP" "off|Письма с сайта: выключить" "test|Письма с сайта: отправить пробное")
    if [[ ${SRV[mail]} == none ]]; then items=("setup|Установить почтовый сервер" "check|Проверить, подходит ли сервер для почты" "${items[@]}")
    else items=("status|Состояние и очередь" "boxes|Ящики: список" "box|Ящики: добавить" "password|Ящики: сменить пароль" "unbox|Ящики: удалить" "aliases|Псевдонимы и пересылки: список" "alias|Псевдонимы и пересылки: добавить" "domains|Домены: список" "domain|Домены: добавить" "dns|Записи DNS домена" "check|Проверить доставку" "out|Отправлять всю почту через внешний SMTP" "direct|Отправлять почту напрямую" "local|Письма с сайта: через этот почтовый сервер" "${items[@]}" "spam|Фильтр спама: включить или выключить" "update|Обновить Stalwart и Roundcube" "stop|Выключить почтовый сервер"); fi
    choose a "Почта" "" "${items[@]}" "back|Назад"
    case $a in
        back) return 0 ;;
        setup) wizard_mail; state_finish "почтовый сервер ${SRV[mail]}"; mail_next ;;
        check)
            x=${SRV[mail]}
            [[ $x != none ]] || ask_text x "Имя почтового сервера (например, mail.example.com)" "" check_mail_host
            cmd_mail_check "$x" ;;
        status) cmd_mail_status ;;
        boxes) cmd_mail_box list ;;
        box) ask_text x "Адрес нового ящика" "" norm_addr; cmd_mail_box add "$x" ;;
        password) ask_text x "Адрес ящика" "" norm_addr; cmd_mail_box password "$x" ;;
        unbox) ask_text x "Адрес ящика" "" norm_addr; cmd_mail_box remove "$x" ;;
        aliases) cmd_mail_alias list ;;
        alias) ask_text x "Новый адрес" "" norm_addr; ask_text y "Куда доставлять письма" "" norm_addr; cmd_mail_alias add "$x" "$y" ;;
        domains) cmd_mail_domain list ;;
        domain) ask_text x "Домен (например, example.com)" "" norm_domain; cmd_mail_domain add "$x" ;;
        dns) ask_text x "Домен" "" norm_domain; cmd_mail dns "$x" ;;
        out) ask_text x "Адрес SMTP-сервера" "" norm_domain; ask_text y "Порт" 587; ask_text a "Логин" ""; cmd_mail_out --host "$x" --port "$y" --user "$a" ;;
        direct) cmd_mail_out direct ;;
        relay)
            pick_site php || return 0
            ask_text x "Адрес SMTP-сервера" "" norm_domain; ask_text y "Порт" 465; ask_text a "Логин (обычно адрес ящика)" "" norm_addr
            cmd_mail_relay "$DOMAIN" --host "$x" --port "$y" --user "$a" ;;
        local) pick_site php || return 0; cmd_mail_relay "$DOMAIN" --local ;;
        off) pick_site mail || return 0; cmd_mail_relay "$DOMAIN" --off ;;
        test) pick_site mail || return 0; ask_text x "Кому" "" norm_addr; cmd_mail_test "$DOMAIN" "$x" ;;
        spam)
            ask_yesno x "Фильтр спама включён?" "${SRV[mail_spam]}"
            SRV[mail_spam]=$x; state_finish "фильтр спама" ;;
        update) cmd_mail update ;;
        stop) mail_stop; state_finish "почтовый сервер выключен" ;;
    esac
}
