# shellcheck shell=bash
# Пакеты.

# Что уже умеет устанавливать эта версия
READY_WEB="nginx,apache,caddy"
READY_DB="mariadb,mysql,postgresql"
READY_PHP="8.3,8.4,8.5"
READY_CMS_INSTALL=yes

PHP_EXT="mysql gd xml mbstring zip curl intl bcmath soap imagick"
declare -A OS_PHP=([ubuntu:24.04]=8.3 [ubuntu:26.04]=8.5 [debian:13]=8.4)
APT=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -y -o DPkg::Lock::Timeout=600
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

os_field() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$SYSROOT/etc/os-release" 2>/dev/null || true; }

need_sury() { # нужна ли версия PHP, которой нет в системе
    local v native
    native=${OS_PHP[$(os_field ID):$(os_field VERSION_ID)]:-}
    for v in ${SRV[php]//,/ }; do [[ $v == none || $v == "$native" ]] || return 0; done
    return 1
}

any_site() { # any_site ключ значение: есть ли такой включённый сайт
    local d
    for d in "${!SITES[@]}"; do
        if [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/$1]} == "$2" ]]; then return 0; fi
    done
    return 1
}

packages_missing() { # -> MISSING
    local v e p
    local -a need=(ca-certificates curl openssl)
    MISSING=()
    [[ ${SRV[web]} == none ]] || need+=("${WEB_SVC[${SRV[web]}]}")
    [[ ${SRV[web]} == none && ${SRV[php]} == none ]] || need+=(logrotate)
    ! has_item "${SRV[db]}" mariadb || need+=(mariadb-server)
    ! has_item "${SRV[db]}" mysql || need+=(mysql-server)
    ! has_item "${SRV[db]}" postgresql || need+=(postgresql)
    ! any_site ssl yes || need+=(certbot bind9-dnsutils iproute2)
    ! any_site install_cms yes || need+=(unzip)
    [[ ${SRV[php]} == none && ${SRV[backup]} == none ]] || need+=(cron)
    [[ ${SRV[firewall]} != ufw ]] || need+=(ufw)
    # Правила nftables действуют и вместе с ufw
    [[ ${SRV[fail2ban]} == none ]] || need+=(fail2ban nftables python3-systemd)
    [[ ${SRV[mail]} == none ]] || need+=(xz-utils python3 bind9-dnsutils iproute2)
    if any_site mail relay || any_site mail local; then need+=(msmtp); fi
    for v in "${!SITES[@]}"; do [[ ${SITE[$v/profile]} != roundcube || ${SITE[$v/php]} == none ]] || need+=("php${SITE[$v/php]}-sqlite3"); done
    for v in ${SRV[php]//,/ }; do
        [[ $v != none ]] || continue
        need+=("php$v-fpm" "php$v-cli")
        for e in $PHP_EXT $(! has_item "${SRV[db]}" postgresql || echo pgsql); do need+=("php$v-$e"); done
    done
    pkgs_installed "${need[@]}"
    for p in "${need[@]}"; do [[ "$REPLY ${MISSING[*]:-} " == *" $p "* ]] || MISSING+=("$p"); done
}

sury_configured() { grep -rqs 'packages\.sury\.org/php' "$PREFIX/etc/apt/sources.list" "$PREFIX/etc/apt/sources.list.d"; }

caddy_repo() { grep -rqs 'dl\.cloudsmith\.io/public/caddy/stable' "$PREFIX/etc/apt/sources.list" "$PREFIX/etc/apt/sources.list.d"; }
need_caddy_repo() { [[ ${SRV[web]} == caddy && " ${MISSING[*]} " == *" caddy "* ]] && ! caddy_repo; }

caddy_repo_add() { # в Ubuntu и Debian лежат старые версии Caddy
    local key=/usr/share/keyrings/ws-caddy.asc
    run_cmd "подготовка репозитория Caddy" "${APT[@]}" install ca-certificates curl
    mkdir -p "$PREFIX/usr/share/keyrings" "$PREFIX/etc/apt/sources.list.d"
    run_cmd "ключ репозитория Caddy" curl -fsSL --retry 3 --proto '=https' -o "$PREFIX$key" https://dl.cloudsmith.io/public/caddy/stable/gpg.key
    chmod 644 "$PREFIX$key"
    printf 'Types: deb\nURIs: https://dl.cloudsmith.io/public/caddy/stable/deb/debian\nSuites: any-version\nComponents: main\nSigned-By: %s\n' "$key" \
        > "$PREFIX/etc/apt/sources.list.d/ws-caddy.sources"
    chmod 644 "$PREFIX/etc/apt/sources.list.d/ws-caddy.sources"
    apt_update
}

apt_update() {
    local i
    # Список пакетов может быть занят автообновлением
    for i in 1 2 3; do
        if ( umask 022; "${APT[@]}" update ) >>"$LOG_DIR/deploy.log" 2>&1 </dev/null; then return 0; fi
        (( i == 3 )) || sleep "${WS_RETRY_WAIT:-10}"
    done
    die "не удалось обновить список пакетов, подробности: $LOG_DIR/deploy.log"
}

packages_deploy() {
    local tmp p
    packages_missing
    (( ${#MISSING[@]} )) || return 0
    head_ "Установка пакетов (может занять несколько минут)"
    mkdir -p "$LOG_DIR"
    apt_update
    if need_sury && ! sury_configured; then
        run_cmd "подготовка репозитория PHP" "${APT[@]}" install ca-certificates curl
        tmp=$(mktemp -d)
        run_cmd "ключ packages.sury.org" curl -fsSL --retry 3 -o "$tmp/keyring.deb" \
            https://packages.sury.org/debsuryorg-archive-keyring.deb
        run_cmd "установка ключа packages.sury.org" dpkg -i "$tmp/keyring.deb"
        rm -rf -- "$tmp"
        mkdir -p "$PREFIX/etc/apt/sources.list.d"
        printf 'Types: deb\nURIs: https://packages.sury.org/php/\nSuites: %s\nComponents: main\nSigned-By: /usr/share/keyrings/debsuryorg-archive-keyring.gpg\n' \
            "$(os_field VERSION_CODENAME)" > "$PREFIX/etc/apt/sources.list.d/ws-sury-php.sources"
        chmod 644 "$PREFIX/etc/apt/sources.list.d/ws-sury-php.sources"
        apt_update
    fi
    ! need_caddy_repo || caddy_repo_add
    # Пакет сразу запускает веб-сервер со штатной страницей, а порт ещё может держать прежний
    for p in "${MISSING[@]}"; do
        case $p in nginx|apache2|caddy) run_cmd "запрет автозапуска $p" systemctl mask "$p" ;; esac
    done
    run_cmd "установка пакетов" "${APT[@]}" install "${MISSING[@]}"
    say "Установлено: ${MISSING[*]}"
}
