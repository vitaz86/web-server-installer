# shellcheck shell=bash
# Справочник: версии, сроки поддержки, профили CMS.

WEB_SERVERS="nginx,apache,caddy"
DB_ENGINES="mariadb,mysql,postgresql"
declare -A LABEL=(
    [nginx]=Nginx [apache]=Apache [caddy]=Caddy
    [mariadb]=MariaDB [mysql]=MySQL [postgresql]=PostgreSQL [none]=нет
)

# Дата окончания исправлений безопасности (проверено 29.12.2026)
declare -A PHP_EOL_DATE=(
    [7.4]=2022-11-28 [8.0]=2023-11-26 [8.1]=2025-12-31 [8.2]=2026-12-31
    [8.3]=2027-12-31 [8.4]=2028-12-31 [8.5]=2029-12-31 [8.6]=2030-12-31
)
PHP_VERSIONS="7.4 8.0 8.1 8.2 8.3 8.4 8.5 8.6"
PHP_DEFAULT=8.4
declare -A NODE_EOL_DATE=([22]=2027-04-30 [24]=2028-04-30 [26]=2029-04-30)
NODE_VERSIONS="22 24 26"
NODE_DEFAULT=24

SUPPORTED_OS="ubuntu:24.04 ubuntu:26.04 debian:13"

is_eol() { [[ ${WS_TODAY:-$(date +%F)} > $1 ]]; } # is_eol ГГГГ-ММ-ДД

declare -a PROFILES=()
declare -A PROFILE=()
# profile ИМЯ ключ=значение...
#   label       название
#   runtime     php | node | static
#   php_min     ниже нельзя
#   php_tested  выше - предупреждение
#   php         рекомендуемая версия
#   db          допустимые СУБД
#   cli         yes, если CMS можно установить из консоли
#   rules       правила веб-сервера: функция nginx_rules_<имя> и web_rules; без них сайт нельзя применить
#   config      файл, который появляется после установки CMS
#   admin       путь к странице входа
#   installer   каталог веб-установщика, его нужно удалить перед открытием сайта
#   setup       имя функций установки, если оно отличается от rules
#   memory      memory_limit в мегабайтах, обычно 256
#   pg_min      минимальная версия PostgreSQL
#   note        предупреждение при выборе
profile() {
    local id=$1 kv; shift
    PROFILES+=("$id")
    for kv in "$@"; do PROFILE[$id/${kv%%=*}]=${kv#*=}; done
}

# Правила Apache и Caddy (у Nginx свои функции nginx_rules_*). web_rules ИМЯ ключ=значение...
#   front   откуда|куда через пробел: адреса без файла; «куда» на «=» получает адрес параметром,
#           $1 в «куда» - часть адреса из скобок
#   deny    запрещённые адреса, регулярные выражения через пробел, без учёта регистра
#   allow   исключение из запретов
declare -A RULE=()
web_rules() { local id=$1 kv; shift; for kv in "$@"; do RULE[$id/${kv%%=*}]=${kv#*=}; done; }
# Исполняемые файлы кроме .php сервер отдал бы текстом
COMMON_DENY='\.(sql|sql\.gz|sql\.zip|bak|old|orig|save|swp|log)$ \.(phtml|phar|pht)(/|$)'

profile_exists() { [[ -n ${PROFILE[$1/label]:-} ]]; }

profile_php_ok() { # profile_php_ok ПРОФИЛЬ ВЕРСИЯ
    local min=${PROFILE[$1/php_min]:-}
    [[ -z $min ]] || ver_ge "$2" "$min"
}
