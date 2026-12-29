#!/usr/bin/env bash
# Установка Joomla 6.2.2 (Nginx + PHP-FPM + MariaDB) на чистый сервер Ubuntu 26.04.
#
#   sudo bash install-joomla.sh           всё подряд
#   sudo bash install-joomla.sh --step    с подтверждением каждого шага
#   sudo bash install-joomla.sh --no-joomla   только окружение, без самой Joomla
#
# Значения можно задать заранее переменными окружения:
#   DOMAIN, WWW (yes/no), ADMIN_EMAIL, ADMIN_USER, ADMIN_NAME, SITE_NAME,
#   ADMIN_PASSWORD, HTTPS (yes/no), INSTALL_JOOMLA (yes/no),
#   ALLOW_IP (кому открыть веб-установщик в режиме без Joomla)
set -Eeuo pipefail

JOOMLA_VERSION="6.2.2"
JOOMLA_SHA256="1866010a481cd5c089ab14c839849dcc345427343f0b372ad402a92a23ef6263"
JOOMLA_URL="https://github.com/joomla/joomla-cms/releases/download/${JOOMLA_VERSION}/Joomla_${JOOMLA_VERSION}-Stable-Full_Package.zip"
WEB_ROOT="/var/www/joomla"
STATE="/root/joomla-install.env"
CREDS="/root/joomla-credentials.txt"
STEP_MODE=no
INSTALL_JOOMLA=${INSTALL_JOOMLA:-}
for arg in "$@"; do
    case $arg in
        --step) STEP_MODE=yes ;;
        --no-joomla) INSTALL_JOOMLA=no ;;
        *) echo "Неизвестный параметр: $arg" >&2; exit 1 ;;
    esac
done

log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[ошибка] %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "сбой в строке $LINENO: $BASH_COMMAND"' ERR

rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
installed() { [[ -s "$WEB_ROOT/configuration.php" ]]; }

ask() { # ask ПЕРЕМЕННАЯ "вопрос" "значение по умолчанию"
    local var=$1 text=$2 def=${3:-} val=${!1:-}
    if [[ -z $val ]]; then
        if [[ -t 0 ]]; then
            read -rp "$text${def:+ [$def]}: " val
        fi
        val=${val:-$def}
    fi
    [[ -n $val ]] || die "не задано значение $var"
    printf -v "$var" '%s' "$val"
}

run_step() { # run_step "название" функция
    log "$1"
    if [[ $STEP_MODE == yes ]]; then
        local a
        read -rp "Выполнить этот шаг? [Y - да / n - пропустить / q - выйти] " a
        case ${a,,} in
            q) exit 0 ;;
            n) warn "Шаг пропущен"; return 0 ;;
        esac
    fi
    "$2"
}

collect_settings() {
    # При повторном запуске берём ранее введённые значения
    # Переменные окружения, заданные сейчас, важнее сохранённых
    local k
    local -A given=()
    for k in DOMAIN WWW SITE_NAME ADMIN_NAME ADMIN_USER ADMIN_EMAIL HTTPS; do
        [[ -n ${!k:-} ]] && given[$k]=${!k}
    done
    # shellcheck disable=SC1090
    [[ -f $STATE ]] && source "$STATE"
    for k in "${!given[@]}"; do printf -v "$k" '%s' "${given[$k]}"; done

    ask DOMAIN      "Домен сайта (например, example.com)"
    ask WWW         "Обслуживать также www.$DOMAIN? (yes/no)" yes
    ask INSTALL_JOOMLA "Устанавливать саму Joomla? (yes/no)" yes
    [[ $INSTALL_JOOMLA == yes || $INSTALL_JOOMLA == no ]] || die "INSTALL_JOOMLA: только yes или no"
    ask HTTPS       "Получить сертификат Let's Encrypt? (yes/no)" yes
    if [[ $INSTALL_JOOMLA == yes ]]; then
        ask SITE_NAME   "Название сайта" "Мой сайт"
        ask ADMIN_NAME  "Имя администратора" "Администратор"
        ask ADMIN_USER  "Логин администратора" "siteadmin"
    elif [[ -z ${ALLOW_IP:-} && -t 0 ]]; then
        read -rp "Ваш внешний IP для веб-установщика (Enter - закрыть его для всех): " ALLOW_IP
    fi
    [[ -z ${ALLOW_IP:-} || $ALLOW_IP =~ ^[0-9a-fA-F.:/]+$ ]] || die "недопустимый IP-адрес"
    if [[ $INSTALL_JOOMLA == yes || $HTTPS == yes ]]; then
        ask ADMIN_EMAIL "E-mail администратора"
    fi

    [[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || die "недопустимый домен (кириллический укажите в виде xn--...)"

    if [[ $INSTALL_JOOMLA == yes ]] && ! installed && [[ -z ${ADMIN_PASSWORD:-} && -t 0 ]]; then
        read -rsp "Пароль администратора (от 12 символов, Enter - сгенерировать): " ADMIN_PASSWORD
        echo
    fi
    ADMIN_PASSWORD=${ADMIN_PASSWORD:-$(rand_hex 12)}
    (( ${#ADMIN_PASSWORD} >= 12 )) || die "пароль администратора короче 12 символов"
    DB_PASSWORD=${DB_PASSWORD:-$(rand_hex 24)}

    ( umask 077
      for v in DOMAIN WWW SITE_NAME ADMIN_NAME ADMIN_USER ADMIN_EMAIL HTTPS DB_PASSWORD; do
          [[ -z ${!v:-} ]] || printf '%s=%q\n' "$v" "${!v}"
      done > "$STATE" )
}

step_packages() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y nginx mariadb-server unzip curl ca-certificates cron ufw \
        certbot python3-certbot-nginx \
        php-fpm php-cli php-mysql php-gd php-xml php-mbstring php-zip php-curl php-intl
    systemctl enable --now mariadb nginx cron
}

detect_php() {
    command -v php >/dev/null || die "PHP не установлен: выполните шаг с пакетами"
    PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
    php -r 'exit(version_compare(PHP_VERSION, "8.3.0", ">=") ? 0 : 1);' || die "нужен PHP 8.3+, найден $PHP_VER"
}

step_firewall() {
    local ports p
    ports=$( { sshd -T 2>/dev/null || true; } | awk '$1=="port"{print $2}')
    # Порт текущего SSH-подключения, если он отличается
    [[ -n ${SSH_CONNECTION:-} ]] && ports+=" $(awk '{print $4}' <<<"$SSH_CONNECTION")"
    for p in ${ports:-22}; do ufw allow "$p/tcp"; done
    ufw allow 80/tcp
    ufw allow 443/tcp
    ufw --force enable
}

step_database() {
    mariadb <<SQL
CREATE DATABASE IF NOT EXISTS joomla CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'joomla'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER 'joomla'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON joomla.* TO 'joomla'@'localhost';
SQL
}

step_files() {
    id joomla >/dev/null 2>&1 || adduser --system --group --home "$WEB_ROOT" joomla
    usermod -aG joomla www-data

    if [[ $INSTALL_JOOMLA == no ]]; then
        mkdir -p "$WEB_ROOT"
    elif [[ -f $WEB_ROOT/index.php ]]; then
        warn "Файлы Joomla уже есть в $WEB_ROOT, не перезаписываю"
    else
        local tmp
        tmp=$(mktemp -d)
        curl -fL --retry 3 -o "$tmp/joomla.zip" "$JOOMLA_URL"
        echo "$JOOMLA_SHA256  $tmp/joomla.zip" | sha256sum -c - || die "контрольная сумма архива не совпала"
        mkdir -p "$WEB_ROOT"
        unzip -q "$tmp/joomla.zip" -d "$WEB_ROOT"
        rm -rf "$tmp"
    fi

    chown -R joomla:joomla "$WEB_ROOT"
    find "$WEB_ROOT" -type d -exec chmod 750 {} +
    find "$WEB_ROOT" -type f -exec chmod 640 {} +
}

step_php() {
    detect_php
    cat > "/etc/php/$PHP_VER/fpm/pool.d/joomla.conf" <<'CONF'
[joomla]
user = joomla
group = joomla
listen = /run/php/joomla.sock
listen.owner = www-data
listen.group = www-data

pm = dynamic
pm.max_children = 15
pm.start_servers = 3
pm.min_spare_servers = 2
pm.max_spare_servers = 5
pm.max_requests = 500

php_admin_value[memory_limit] = 256M
php_admin_value[upload_max_filesize] = 32M
php_admin_value[post_max_size] = 32M
php_admin_value[max_execution_time] = 120
php_admin_value[max_input_vars] = 5000
CONF
    "php-fpm$PHP_VER" -t
    systemctl enable "php$PHP_VER-fpm"
    systemctl restart "php$PHP_VER-fpm"
}

step_joomla() {
    detect_php
    if installed; then
        warn "Joomla уже установлена, пропускаю"
        return 0
    fi
    [[ -f $WEB_ROOT/installation/joomla.php ]] || die "нет установщика: выполните шаг с файлами"

    # Пароли передаём через окружение, чтобы они не были видны в списке процессов
    # shellcheck disable=SC2016
    J_SITE="$SITE_NAME" J_NAME="$ADMIN_NAME" J_USER="$ADMIN_USER" J_MAIL="$ADMIN_EMAIL" \
    J_PASS="$ADMIN_PASSWORD" J_DBPASS="$DB_PASSWORD" J_ROOT="$WEB_ROOT" \
    runuser -u joomla -- php -r '
        $o = ["site-name"=>"J_SITE", "admin-user"=>"J_NAME", "admin-username"=>"J_USER",
              "admin-email"=>"J_MAIL", "admin-password"=>"J_PASS", "db-pass"=>"J_DBPASS"];
        $a = ["joomla.php", "install", "--no-interaction",
              "--db-type=mysqli", "--db-host=localhost", "--db-user=joomla", "--db-name=joomla"];
        foreach ($o as $k => $env) { $a[] = "--$k=" . getenv($env); }
        $_SERVER["argv"] = $argv = $a;
        $_SERVER["argc"] = $argc = count($a);
        chdir(getenv("J_ROOT"));
        require getenv("J_ROOT") . "/installation/joomla.php";
    '
    installed || die "установщик не создал configuration.php"

    ( umask 077
      cat > "$CREDS" <<TXT
Адрес админки: https://$DOMAIN/administrator
Логин:         $ADMIN_USER
Пароль:        $ADMIN_PASSWORD
База данных:   joomla (пользователь joomla)
Пароль БД:     $DB_PASSWORD
TXT
    )
    runuser -u joomla -- php "$WEB_ROOT/cli/joomla.php" config:set sef=true sef_rewrite=true
    chmod 640 "$WEB_ROOT/configuration.php"
}

step_nginx() {
    if [[ $INSTALL_JOOMLA == yes ]]; then
        installed || die "сначала установите Joomla, иначе веб-установщик будет доступен всем"
        [[ ! -d $WEB_ROOT/installation ]] || die "каталог installation не удалён"
    fi

    # Без Joomla: веб-установщик открыт только для ALLOW_IP (или закрыт совсем)
    local guard=""
    if [[ $INSTALL_JOOMLA == no ]]; then
        guard="location ^~ /installation/ {
        ${ALLOW_IP:+allow $ALLOW_IP;}
        deny all;
        location ~ \\.php\$ {
            include snippets/fastcgi-php.conf;
            fastcgi_pass unix:/run/php/joomla.sock;
        }
    }"
    fi

    local conf=/etc/nginx/sites-available/joomla names=$DOMAIN
    [[ $WWW == yes ]] && names+=" www.$DOMAIN"

    local listen6=""
    [[ -e /proc/net/if_inet6 ]] && listen6="listen [::]:80;"

    # Уже настроенный certbot конфиг не затираем
    if [[ -f $conf ]] && grep -q 'managed by Certbot' "$conf"; then
        warn "В конфиге Nginx уже есть настройки HTTPS, не перезаписываю"
    else
        cat > "$conf" <<CONF
server {
    listen 80;
    $listen6
    server_name $names;
    root $WEB_ROOT;
    index index.php;
    client_max_body_size 32M;
    server_tokens off;

    $guard
CONF
        cat >> "$conf" <<'CONF'

    add_header X-Content-Type-Options nosniff always;

    # Запрет скриптов в каталогах загрузок и временных файлов
    location ~* ^/(images|media|cache|tmp|logs|administrator/(cache|logs))/.*\.(php|phtml|phar)$ {
        deny all;
    }
    location ~ /\.(?!well-known) { deny all; }

    location / {
        try_files $uri $uri/ /index.php?$args;
    }
    location /api/ {
        try_files $uri $uri/ /api/index.php?$args;
    }
    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:/run/php/joomla.sock;
    }
    location ~* \.(jpg|jpeg|png|gif|webp|avif|svg|ico|css|js|woff2)$ {
        expires 30d;
    }
}
CONF
    fi

    ln -sfn "$conf" /etc/nginx/sites-enabled/joomla
    rm -f /etc/nginx/sites-enabled/default
    nginx -t
    systemctl restart nginx   # restart, чтобы www-data получил новую группу
}

step_https() {
    if [[ $HTTPS != yes ]]; then
        warn "HTTPS отключён: не входите в админку по обычному HTTP через интернет"
        return 0
    fi
    local args=(-d "$DOMAIN")
    [[ $WWW == yes ]] && args+=(-d "www.$DOMAIN")
    if certbot --nginx "${args[@]}" -m "$ADMIN_EMAIL" --agree-tos --no-eff-email \
               --redirect --non-interactive --keep-until-expiring; then
        if installed; then
            runuser -u joomla -- php "$WEB_ROOT/cli/joomla.php" config:set force_ssl=2
        fi
    else
        warn "Сертификат не получен. Проверьте, что DNS домена указывает на этот сервер, и запустите скрипт снова."
    fi
}

step_cron() {
    detect_php
    cat > /etc/cron.d/joomla <<CONF
*/5 * * * * joomla /usr/bin/php$PHP_VER $WEB_ROOT/cli/joomla.php scheduler:run --all >/dev/null 2>&1
CONF
    chmod 644 /etc/cron.d/joomla
}

step_backup() {
    cat > /usr/local/sbin/joomla-backup <<CONF
#!/usr/bin/env bash
set -euo pipefail
umask 077
dir=/var/backups/joomla
mkdir -p "\$dir"
d=\$(date +%F)
mariadb-dump --single-transaction joomla | gzip > "\$dir/db-\$d.sql.gz"
tar -czf "\$dir/files-\$d.tar.gz" -C "$WEB_ROOT" .
find "\$dir" -type f -mtime +14 -delete
CONF
    chmod 700 /usr/local/sbin/joomla-backup
    echo '30 3 * * * root /usr/local/sbin/joomla-backup' > /etc/cron.d/joomla-backup
    chmod 644 /etc/cron.d/joomla-backup
}

main() {
    [[ $EUID -eq 0 ]] || die "запустите через sudo"
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ $ID == ubuntu && $VERSION_ID == 26.04 ]] || warn "Скрипт рассчитан на Ubuntu 26.04, у вас $PRETTY_NAME"

    collect_settings

    run_step "1/9 Установка пакетов"          step_packages
    run_step "2/9 Файрвол"                    step_firewall
    run_step "3/9 База данных"                step_database
    run_step "4/9 Пользователь и каталог сайта" step_files
    run_step "5/9 PHP-FPM"                    step_php
    if [[ $INSTALL_JOOMLA == yes ]]; then
        run_step "6/9 Установка Joomla $JOOMLA_VERSION" step_joomla
    fi
    run_step "7/9 Nginx"                      step_nginx
    run_step "8/9 HTTPS"                      step_https
    if [[ $INSTALL_JOOMLA == yes ]]; then
        run_step "9/9 Планировщик"                step_cron
        run_step "Дополнительно: локальные резервные копии" step_backup
    elif ! installed; then
        ( umask 077
          printf 'База данных:  joomla\nПользователь: joomla\nПароль БД:    %s\nСервер БД:    localhost\n' "$DB_PASSWORD" > "$CREDS" )
        echo "Каталог для файлов сайта: $WEB_ROOT"
    fi

    log "Готово"
    [[ -f $CREDS ]] && echo "Доступы сохранены в $CREDS (посмотреть: sudo cat $CREDS)"
    [[ $INSTALL_JOOMLA == no ]] || warn "Копии в /var/backups/joomla лежат на этом же сервере: настройте выгрузку в другое место."
}

main "$@"
