# shellcheck shell=bash
# ws doctor: что не так с работающим сервером и какой командой это исправить. Ничего не меняет.

DOC_BAD=0 DOC_WARN=0
doc_ok()   { printf '  %sок%s   %s\n' "$C_GRN" "$C_OFF" "$1"; }
doc_fix()  { [[ -z ${1:-} ]] || printf '         исправить: %s\n' "$1"; }
doc_warn() { DOC_WARN=$((DOC_WARN + 1)); printf '  %s!%s    %s\n' "$C_YEL" "$C_OFF" "$1"; doc_fix "${2:-}"; }
doc_bad()  { DOC_BAD=$((DOC_BAD + 1)); printf '  %sсбой%s %s\n' "$C_RED" "$C_OFF" "$1"; doc_fix "${2:-}"; }

# Исправления PHP2Shell (CVE-2026-109618): номер выпуска в каждой ветке
declare -A PHP_FIXED=([8.2]=35 [8.3]=36 [8.4]=27 [8.5]=12)

doc_state() {
    local sum path now
    local -a changed=()
    [[ ! -e $LIB_DIR/pending ]] || doc_bad "прошлое применение настроек не завершилось" "ws deploy"
    [[ -f $LIB_DIR/manifest ]] || return 0
    while read -r sum path; do
        [[ -n $path ]] || continue
        if [[ ! -f $PREFIX$path ]]; then changed+=("$path (удалён)"); continue; fi
        now=$(sha256sum < "$PREFIX$path")
        [[ ${now%% *} == "$sum" ]] || changed+=("$path")
    done < "$LIB_DIR/manifest"
    if (( ${#changed[@]} )); then doc_warn "изменены вручную: ${changed[*]}" "посмотреть разницу и вернуть: ws deploy. Свои дополнения: /etc/ws/custom"
    else doc_ok "конфиги соответствуют настройкам"; fi
}

doc_service() { # doc_service СЛУЖБА НАЗВАНИЕ
    if svc_active "$1"; then doc_ok "$2 работает"; else doc_bad "$2 не работает" "systemctl restart $1, причина: journalctl -u $1 -n 50"; fi
}

doc_services() {
    local v
    local -a test=()
    if [[ ${SRV[web]} != none ]]; then
        doc_service "${WEB_SVC[${SRV[web]}]}" "${LABEL[${SRV[web]}]}"
        case ${SRV[web]} in
            nginx) test=(nginx -t) ;;
            apache) test=(apache2ctl configtest) ;;
            caddy) test=(caddy validate --config "$PREFIX/etc/caddy/Caddyfile" --adapter caddyfile) ;;
        esac
        "${test[@]}" >/dev/null 2>&1 </dev/null || doc_bad "${LABEL[${SRV[web]}]}: ошибка в конфигах, следующий запуск не удастся" "посмотреть: ${test[*]}"
    fi
    for v in ${SRV[db]//,/ }; do [[ $v == none ]] || doc_service "${DB_SVC[$v]}" "${LABEL[$v]}"; done
    for v in ${SRV[php]//,/ }; do
        # Без сайтов PHP-FPM намеренно остановлен
        if [[ $v != none ]] && any_site php "$v"; then doc_service "php$v-fpm" "PHP $v"; fi
    done
    if any_site ssl yes; then doc_service certbot.timer "автопродление сертификатов"; fi
    if [[ -f $PREFIX/etc/cron.d/ws || -f $PREFIX/etc/cron.d/ws-backup ]]; then doc_service cron "планировщик cron"; fi
}

doc_cert() { # что сервер отдаёт на самом деле
    local d=$1 pem
    ssl_select "$d"
    case $CERT_KIND in
        none) return 0 ;;
        self) doc_warn "$d: временный сертификат, браузеры показывают предупреждение" "ws ssl issue $d"; return 0 ;;
    esac
    pem=$(openssl s_client -connect 127.0.0.1:443 -servername "$d" </dev/null 2>/dev/null) || pem=""
    if ! openssl x509 -noout <<<"$pem" 2>/dev/null; then doc_bad "$d: порт 443 не отдаёт сертификат" "ws deploy"
    elif ! openssl x509 -noout -checkend 1209600 <<<"$pem" >/dev/null; then
        doc_bad "$d: сертификату осталось меньше двух недель, продление не работает" "certbot renew --dry-run покажет причину"
    fi
}

doc_site() {
    local d=$1 p=${SITE[$1/profile]} u=${SITE[$1/user]} dir=$PREFIX/var/www/$1/public code scheme=http port=80 auth="" x bad=$((DOC_BAD + DOC_WARN))
    if [[ ! -d $dir ]]; then doc_bad "$d: нет каталога /var/www/$d/public" "ws deploy"; return 0; fi
    secret_load "$d"
    [[ ${SECRET[fill]:-} != pending ]] || doc_bad "$d: данные на сайт не перенесены" "$(fill_hint "$d")"
    [[ ${SECRET[cms_state]:-} != installing ]] || doc_bad "$d: установка CMS оборвалась" "ws site reset $d"
    ssl_select "$d"
    if [[ $CERT_KIND != none ]]; then scheme=https port=443; fi
    [[ ${SITE[$d/locked]} == no ]] || auth="user = \"ws:${SECRET[http_password]:-}\""
    code=$(curl -sk --noproxy '*' -m 20 -K - -o /dev/null -w '%{http_code}' --resolve "$d:$port:127.0.0.1" "$scheme://$d/" <<<"$auth") || code=000
    case $code in
        000) doc_bad "$d: сайт не отвечает" "ws deploy" ;;
        5*) doc_bad "$d: сайт отвечает ошибкой $code" "причина в /var/www/$d/logs и ${WEB_LOGS[${SRV[web]}]}" ;;
        403) if [[ ${PROFILE[${SITE[$d/profile]}/rules]:-} != drupal ]]; then doc_warn "$d: главная страница отвечает кодом $code" "проверьте, загружены ли файлы в /var/www/$d/public"; fi ;;
        404) doc_warn "$d: главная страница отвечает кодом $code" "проверьте, загружены ли файлы в /var/www/$d/public" ;;
    esac
    doc_cert "$d"
    if [[ ${SITE[$d/locked]} == no ]]; then
        x=${PROFILE[$p/installer]:-}
        if [[ -n $x && -d $dir/$x ]]; then doc_bad "$d: остался каталог установщика, сайт могут переустановить посторонние" "rm -r /var/www/$d/public/$x"; fi
        x=${PROFILE[$p/config]:-}
        if [[ -n $x && ! -s $dir/$x ]]; then doc_warn "$d: открыт для всех, но ${PROFILE[$p/label]} ещё не установлен" "ws site close $d"; fi
        if command -v dig >/dev/null && [[ -d $LIB_DIR/acme/.well-known/acme-challenge ]] && ! ssl_name_ready "$d"; then
            doc_warn "$d: $REASON" "поправьте DNS у регистратора домена"
        fi
    fi
    x=$(find "$dir" ! -user "$u" -print -quit 2>/dev/null) || x=""
    [[ -z $x ]] || doc_warn "$d: у части файлов чужой владелец (${x#"$PREFIX"})" "ws site fix $d"
    # files/php Drupal сам открывает на запись, посторонним его закрывают каталоги выше
    x=$(find "$dir" -path '*/files/php' -prune -o ! -type l -perm -o+w -print -quit 2>/dev/null) || x=""
    [[ -z $x ]] || doc_warn "$d: файлы доступны на запись всем (${x#"$PREFIX"})" "ws site fix $d"
    if [[ ${SITE[$d/node]} != none ]]; then doc_app "$d"; fi
    (( bad != DOC_BAD + DOC_WARN )) || doc_ok "$d: отвечает, код $code"
}

doc_app() {
    local d=$1 u
    app_unit "$d"; u=$REPLY
    if ! app_ready "$d"; then doc_warn "$d: приложение ещё не загружено, нет файла $REPLY"
    elif ! svc_active "$u"; then doc_bad "$d: приложение не запущено" "ws app restart $d, причина: ws app logs $d"
    elif ! app_local "$d"; then doc_warn "$d: приложение слушает не только 127.0.0.1" "пусть оно берёт адрес из переменной HOST"; fi
}

doc_versions() {
    local v rel log soon
    soon=$(date -d "${WS_TODAY:-today} +90 days" +%F)
    for v in ${SRV[php]//,/ }; do
        [[ $v != none ]] || continue
        if is_eol "${PHP_EOL_DATE[$v]}"; then doc_bad "PHP $v больше не получает исправлений безопасности" "ws site set ДОМЕН --php НОВАЯ_ВЕРСИЯ"
        elif [[ $soon > ${PHP_EOL_DATE[$v]} ]]; then doc_warn "PHP $v: исправления закончатся ${PHP_EOL_DATE[$v]}"; fi
        [[ -n ${PHP_FIXED[$v]:-} ]] && command -v "php$v" >/dev/null || continue
        rel=$("php$v" -n -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION . " " . PHP_RELEASE_VERSION;' 2>/dev/null) || rel=""
        [[ $rel == "$v "* ]] && (( ${rel#* } < PHP_FIXED[$v] )) || continue
        # Дистрибутив мог перенести исправление в старый номер версии
        log=$(zcat -f "$SYSROOT/usr/share/doc/php$v-common"/changelog.Debian* 2>/dev/null) || log=""
        [[ $log == *CVE-2026-109618* ]] || doc_bad "PHP $v.${rel#* }: нет исправления критической уязвимости PHP2Shell (нужна $v.${PHP_FIXED[$v]})" "apt update && apt upgrade"
    done
    for v in ${SRV[node]//,/ }; do
        [[ $v != none ]] || continue
        if is_eol "${NODE_EOL_DATE[$v]}"; then doc_bad "Node.js $v больше не получает исправлений безопасности" "ws site set ДОМЕН --node НОВАЯ_ВЕРСИЯ"; fi
        node_current "$v"; rel=$REPLY
        # Node.js ставится не из пакетов: система его сама не обновит
        # shellcheck disable=SC2310
        if log=$(node_latest "$v" 2>/dev/null && printf %s "$NODE_VER") && [[ -n $rel && $log != "$rel" ]]; then doc_warn "Node.js $rel: вышла $log" "ws app update"; fi
    done
    return 0
}

doc_updates() {
    local out n
    if command -v apt-get >/dev/null; then
        out=$(LC_ALL=C apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null) || out=""
        n=$(grep -Ec '^Inst .*(-security|Debian-Security|sury|cloudsmith)' <<<"$out") || n=0
        if (( n )); then doc_warn "ждут установки обновления безопасности: $n" "apt update && apt upgrade"; else doc_ok "обновления безопасности установлены (по последнему apt update)"; fi
    fi
    pkgs_installed unattended-upgrades
    [[ $REPLY == *" unattended-upgrades "* ]] || doc_warn "обновления безопасности не ставятся сами" "apt install unattended-upgrades"
    [[ ! -e $SYSROOT/run/reboot-required && ! -e $SYSROOT/var/run/reboot-required ]] || doc_warn "для обновлений нужна перезагрузка" "reboot"
}

doc_resources() {
    local free pct k v rest avail=0 total=0
    read -r free pct < <(df -Pm "${PREFIX:-/}" | awk 'NR==2{sub(/%/,"",$5); print $4, $5}')
    if (( free < 500 )); then doc_bad "на диске осталось $free МБ: базы и сайты скоро остановятся" "что занимает место: du -xhd1 /var | sort -h"
    elif (( pct >= 90 )); then doc_warn "диск заполнен на $pct%, свободно $free МБ" "du -xhd1 /var | sort -h"
    else doc_ok "диск: свободно $free МБ"; fi
    pct=$(df -Pi "${PREFIX:-/}" | awk 'NR==2{sub(/%/,"",$5); print $5}') || pct=0
    if [[ $pct =~ ^[0-9]+$ ]] && (( pct >= 90 )); then doc_warn "заканчиваются индексные узлы диска ($pct%): слишком много мелких файлов" "ищите разросшийся кеш и сессии в /var/www"; fi
    if [[ -r $SYSROOT/proc/meminfo ]]; then
        while read -r k v rest; do case $k in MemTotal:) total=$((v / 1024)) ;; MemAvailable:) avail=$((v / 1024)) ;; esac; done < "$SYSROOT/proc/meminfo"
        if (( avail > 0 && avail * 100 / total < 7 )); then doc_warn "свободно памяти: $avail из $total МБ" "ps -eo rss,comm --sort=-rss | head"; fi
    fi
}

doc_backups() {
    local d f new age now
    [[ -n ${SITE_LIST[*]:-} ]] || return 0
    if [[ ${SRV[backup]} == none ]]; then doc_warn "ночные копии сайтов выключены" "ws server set --backup 7"; fi
    printf -v now '%(%s)T' -1
    backup_dir
    for d in "${SITE_LIST[@]}"; do
        [[ -d $PREFIX/var/www/$d/public ]] || continue
        new=""
        for f in "$REPLY/$d"-[0-9]*.tar.gz; do [[ ! -f $f ]] || new=$f; done
        if [[ -z $new ]]; then doc_warn "$d: нет ни одной копии" "ws backup create $d"; continue; fi
        age=$(( (now - $(stat -c %Y -- "$new")) / 86400 ))
        (( age <= 7 )) || doc_warn "$d: последней копии $age дн." "ws backup create $d"
    done
    [[ ${SRV[mail]} != none ]] || return 0
    mail_backup_dir
    if [[ -z $(find "$REPLY" -name 'mail-*.tar' -mtime -8 -print -quit 2>/dev/null) ]]; then doc_warn "почта: нет копии за последнюю неделю" "ws backup create mail"; fi
}

doc_exposed() { # базы не должны быть видны из интернета
    local v
    for v in ${SRV[db]//,/ }; do
        [[ $v != none ]] && svc_active "${DB_SVC[$v]}" || continue
        case $v in postgresql) v=$(pg <<<"SHOW listen_addresses;" 2>/dev/null) ;; *) v=$(sql <<<"SELECT @@bind_address;" 2>/dev/null) ;; esac || { doc_bad "база не отвечает на запросы"; continue; }
        case $v in ""|localhost|127.0.0.1|::1) ;; *) doc_warn "база данных принимает внешние подключения ($v)" "закройте порт в файрволе или верните bind-address = 127.0.0.1" ;; esac
    done
}

doc_firewall() {
    if ufw_active; then doc_ok "файрвол ufw включён"; return 0; fi
    if [[ ${SRV[firewall]} == ufw ]]; then doc_bad "файрвол ufw выключен" "ws deploy"; return 0; fi
    fw_other
    if [[ -n $REPLY ]]; then doc_ok "файрвол: $REPLY"
    else doc_warn "файрвол на сервере не включён" "ws server set --firewall ufw, если порты не закрыты у хостера"; fi
}

doc_guard() { # подкачка и защита от подбора паролей
    local total
    if [[ ${SRV[fail2ban]} != none ]]; then doc_service fail2ban "fail2ban"
    elif ! svc_active fail2ban; then doc_warn "подбор паролей SSH не блокируется" "ws server set --fail2ban ssh"; fi
    swap_have
    if (( REPLY > 0 )) && ! swap_on; then doc_bad "файл подкачки не включён" "ws deploy"; return 0; fi
    swap_other
    if (( REPLY > 0 )) || swap_on; then return 0; fi
    total=$(awk '$1 == "MemTotal:" { print int($2 / 1024) }' "$SYSROOT/proc/meminfo" 2>/dev/null) || total=0
    if (( ${total:-0} > 0 && total < 3900 )); then doc_warn "нет подкачки: при нехватке памяти ядро остановит базу или PHP" "ws server set --swap auto"; fi
}

doc_mail() {
    local d x port n
    [[ ${SRV[mail]} != none ]] || return 0
    head_ "Почта"
    doc_service "$MAIL_UNIT" "почтовый сервер"
    svc_active "$MAIL_UNIT" || return 0
    if ! mail_login; then doc_bad "почтовый сервер не принимает вход ws" "ws deploy"; return 0; fi
    for port in $MAIL_PORTS; do
        port_holder "$port"
        [[ $REPLY == stalwart ]] || doc_bad "порт почты $port не слушает почтовый сервер" "systemctl restart ws-mail, причина: journalctl -u ws-mail -n 50"
    done
    ssl_select "${SRV[mail]}"
    if [[ $CERT_KIND == le ]]; then
        x=$(openssl s_client -connect 127.0.0.1:993 -servername "${SRV[mail]}" </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null) || x=""
        [[ -n $x && $x == "$(openssl x509 -in "$PREFIX$CERT_CRT" -noout -fingerprint -sha256 2>/dev/null)" ]] \
            || doc_bad "почта отдаёт не тот сертификат, что сайт ${SRV[mail]}" "ws deploy, затем systemctl reload ws-mail"
    fi
    x=$(dns_ips "${SRV[mail]}" | grep -v : | head -1) || x=""
    if [[ -n $x ]]; then
        x=$(dig +short +time=3 +tries=2 -x "$x" 2>/dev/null | head -1) || x=""
        [[ ${x%.} == "${SRV[mail]}" ]] || doc_warn "обратная запись (PTR) адреса сервера: ${x:-нет}, а должна быть ${SRV[mail]}" "задаётся в панели хостера VPS"
    fi
    mail_load
    for d in $(sorted_keys MAIL_DOM); do
        if [[ $d == "${SRV[mail]}" ]] && ! printf '%s\n' "${!MAIL_BOX[@]}" | grep -q "@${d//./\\.}\$"; then continue; fi
        mail_dns "$d" quiet
        if (( DNS_BAD )); then doc_warn "$d: не хватает записей DNS для почты: $DNS_BAD" "ws mail dns $d"; else doc_ok "$d: записи DNS на месте"; fi
    done
    x=$(mail_rows QueuedMessage id) || x=""
    n=$(grep -c . <<<"$x") || n=0
    (( n < 50 )) || doc_warn "в очереди $n писем: они не уходят или их слишком много" "ws mail status, ws mail check"
    mail_current; d=$REPLY
    if mail_latest 2>/dev/null && [[ $REPLY != "$d" ]]; then doc_warn "Stalwart $d: вышла $REPLY" "ws mail update"; fi
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/profile]} == roundcube ]] || continue
        port=$(webmail_version "$PREFIX/var/www/$d/private/roundcube")
        x=$(curl -fsSL --proto '=https' -m 30 "https://api.github.com/repos/roundcube/roundcubemail/releases?per_page=50" 2>/dev/null \
            | grep -oE '"tag_name": *"1\.7\.[0-9]+"' | grep -oE '1\.7\.[0-9]+' | sort -V | tail -1) || x=""
        [[ -z $x || -z $port || $x == "$port" ]] || doc_warn "Roundcube $port: вышла $x, в новых версиях закрывают уязвимости" "ws mail update"
    done
}

cmd_doctor() {
    local d
    state_load
    state_exists || die "настроек ещё нет. Начните с: ws"
    on_server
    sorted_sites
    head_ "Настройки и службы"
    doc_state; doc_services; doc_exposed; doc_firewall; doc_guard
    head_ "Сайты"
    (( ${#SITE_LIST[@]} )) || say "  сайтов нет"
    for d in "${SITE_LIST[@]}"; do
        if [[ ${SITE[$d/enabled]} == yes ]]; then doc_site "$d"; else say "  -    $d: отключён"; fi
    done
    doc_mail
    head_ "Версии и обновления"
    doc_versions; doc_updates
    head_ "Ресурсы и копии"
    doc_resources; doc_backups
    echo
    if (( DOC_BAD )); then say "Неполадок: $DOC_BAD, предупреждений: $DOC_WARN"; exit 1; fi
    say "Неполадок нет, предупреждений: $DOC_WARN"
}
