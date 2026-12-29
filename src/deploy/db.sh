# shellcheck shell=bash
# Базы данных. Запросы идут через stdin: пароли не видны в ps.

declare -A DB_SVC=([mariadb]=mariadb [mysql]=mysql [postgresql]=postgresql)

# MariaDB и MySQL вместе не ставятся, язык запросов у них здесь общий
sql() { if has_item "${SRV[db]}" mysql; then mysql --batch --skip-column-names; else mariadb --batch --skip-column-names; fi; }
pg() { ( cd / && exec runuser -u postgres -- psql -X -q -A -t -v ON_ERROR_STOP=1 -d "${1:-postgres}" ); } # pg [БАЗА]

# Какой PostgreSQL ставит система; у профиля может быть свой минимум (pg_min)
declare -A OS_PG=([ubuntu:24.04]=16 [ubuntu:26.04]=18 [debian:13]=17)

db_check() { # для deploy_check
    local d min have=${OS_PG[$(os_field ID):$(os_field VERSION_ID)]:-}
    for d in "${SITE_LIST[@]}"; do
        min=${PROFILE[${SITE[$d/profile]}/pg_min]:-}
        [[ ${SITE[$d/db]} == postgresql && -n $min && -n $have ]] || continue
        (( have >= min )) || bad "$d: ${PROFILE[${SITE[$d/profile]}/label]} требует PostgreSQL от $min, а в этой системе $have. Подойдёт MariaDB"
    done
    if has_item "${SRV[db]}" mysql && [[ $(os_field ID) == debian ]]; then
        bad "MySQL: в Debian нет такого пакета. Выберите MariaDB: она подходит всем CMS из списка"
    fi
}

db_deploy() {
    local d e
    for e in ${SRV[db]//,/ }; do
        [[ $e != none ]] || continue
        svc_active "${DB_SVC[$e]}" || run_cmd "запуск ${LABEL[$e]}" systemctl enable --now "${DB_SVC[$e]}"
        if [[ $e == postgresql ]]; then pg_ready; else sql_ready "$e"; fi
    done
    for d in "${SITE_LIST[@]}"; do
        case ${SITE[$d/db]} in none) ;; postgresql) pg_site "$d" ;; *) sql_site "$d" ;; esac
    done
}

db_owned() { # база есть и создана не для этого сайта - не отдаём
    local d=$1 name=${SITE[$1/db_name]}
    if [[ ${SECRET[db_name]:-} != "$name" && $name != "${SITE[$d/user]}" ]]; then
        die "$d: база $name уже есть и создана не для этого сайта. Выберите другое имя: --db-name"
    fi
}

db_new_password() { # db_new_password ДОМЕН ЕСТЬ_ЛИ_ПОЛЬЗОВАТЕЛЬ
    if [[ $2 == 0 ]]; then
        # Пароль сохраняется раньше, чем начинает действовать: при обрыве он не потеряется
        secret_set "$1" db_password "${SECRET[db_password]:-$(rand_hex 16)}"
    elif [[ -z ${SECRET[db_password]:-} ]]; then
        warn "$1: пароль базы неизвестен, оставляю прежний. Задать новый: ws db password $1"
    fi
}

db_remember() {
    local n=${SITE[$1/db_name]} u=${SITE[$1/user]}
    if [[ ${SECRET[db_name]:-}/${SECRET[db_user]:-} != "$n/$u" ]]; then secret_set "$1" db_name "$n" db_user "$u"; fi
}

# --- MariaDB и MySQL ---

sql_ready() {
    sql <<<"SELECT 1;" >/dev/null || die "нет доступа к ${LABEL[$1]} от имени root"
    case $(sql <<<"SELECT @@bind_address;") in
        127.0.0.1|localhost|::1) ;;
        *) warn "${LABEL[$1]} принимает подключения не только с этого сервера (bind-address)" ;;
    esac
}

sql_site() {
    local d=$1 name=${SITE[$1/db_name]} u=${SITE[$1/user]} db_there user_there esc
    db_there=$(sql <<<"SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$name';")
    user_there=$(sql <<<"SELECT COUNT(*) FROM mysql.user WHERE user='$u' AND host='localhost';")
    secret_load "$d"
    [[ $db_there == 0 ]] || db_owned "$d"
    db_new_password "$d" "$user_there"
    # В GRANT символ _ означает «любой символ»
    esc=${name//_/\\_}
    sql <<SQL || die "$d: не удалось создать базу"
CREATE DATABASE IF NOT EXISTS \`$name\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
$( [[ $user_there != 0 ]] || printf "CREATE USER '%s'@'localhost' IDENTIFIED BY '%s';" "$u" "${SECRET[db_password]}" )
GRANT ALL PRIVILEGES ON \`$esc\`.* TO '$u'@'localhost';
SQL
    db_remember "$d"
}

# --- PostgreSQL ---

pg_ready() {
    local i ok=no
    for (( i = 0; i < 50; i++ )); do   # служба postgresql отвечает раньше, чем запустится сам сервер
        if pg <<<"SELECT 1;" >/dev/null 2>&1; then ok=yes; break; fi
        sleep 0.2
    done
    [[ $ok == yes ]] || die "нет доступа к PostgreSQL от имени postgres"
    case $(pg <<<"SHOW listen_addresses;") in
        ""|localhost|127.0.0.1|::1) ;;
        *) warn "PostgreSQL принимает подключения не только с этого сервера (listen_addresses)" ;;
    esac
}

pg_create() { # pg_create БАЗА ВЛАДЕЛЕЦ
    # Начиная с PostgreSQL 15 создавать таблицы в схеме public может только владелец базы
    pg <<SQL
CREATE DATABASE "$1" OWNER "$2" ENCODING 'UTF8' LC_COLLATE 'C.UTF-8' LC_CTYPE 'C.UTF-8' TEMPLATE template0;
REVOKE ALL ON DATABASE "$1" FROM PUBLIC;
SQL
}

pg_site() {
    local d=$1 name=${SITE[$1/db_name]} u=${SITE[$1/user]} db_there user_there
    db_there=$(pg <<<"SELECT COUNT(*) FROM pg_database WHERE datname='$name';")
    user_there=$(pg <<<"SELECT COUNT(*) FROM pg_roles WHERE rolname='$u';")
    secret_load "$d"
    [[ $db_there == 0 ]] || db_owned "$d"
    db_new_password "$d" "$user_there"
    if [[ $user_there == 0 ]]; then
        pg <<<"CREATE ROLE \"$u\" LOGIN PASSWORD '${SECRET[db_password]}';" || die "$d: не удалось создать пользователя базы"
    fi
    if [[ $db_there == 0 ]]; then
        pg_create "$name" "$u" || die "$d: не удалось создать базу"
    else
        # Обрыв между двумя командами создания оставил бы базу открытой для других сайтов
        pg <<<"REVOKE ALL ON DATABASE \"$name\" FROM PUBLIC;" || die "$d: не удалось закрыть базу от других сайтов"
    fi
    db_remember "$d"
}

# --- общие действия с базой сайта ---

db_count() { # сколько в базе таблиц
    local n=${SITE[$1/db_name]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then
        pg "$n" <<<"SELECT COUNT(*) FROM pg_class c JOIN pg_namespace s ON s.oid=c.relnamespace WHERE c.relkind IN ('r','p') AND s.nspname NOT IN ('pg_catalog','information_schema') AND s.nspname NOT LIKE 'pg_toast%';"
    else sql <<<"SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$n';"; fi
}

db_recreate() { # пустая база вместо прежней
    local n=${SITE[$1/db_name]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then
        pg <<<"DROP DATABASE IF EXISTS \"$n\" WITH (FORCE);" && pg_create "$n" "${SITE[$1/user]}"
    else
        sql <<<"DROP DATABASE IF EXISTS \`$n\`; CREATE DATABASE \`$n\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
    fi
}

db_size() { # размер базы в мегабайтах
    local n=${SITE[$1/db_name]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then pg <<<"SELECT pg_database_size('$n') / 1048576;"
    else sql <<<"SELECT COALESCE(CEILING(SUM(data_length + index_length) / 1048576), 0) FROM information_schema.tables WHERE table_schema='$n';"; fi
}

db_dump() { db_dump_name "${SITE[$1/db]}" "${SITE[$1/db_name]}"; }
db_dump_name() { # db_dump_name СУБД БАЗА: содержимое базы в stdout
    case $1 in
        postgresql) ( cd / && exec runuser -u postgres -- pg_dump --no-owner --no-privileges "$2" ) ;;
        mysql) mysqldump --single-transaction --routines --comments --no-tablespaces "$2" ;;
        *) mariadb-dump --single-transaction --routines --comments "$2" ;;
    esac
}

db_exists() { # db_exists СУБД БАЗА: есть ли такая на сервере, даже если ws этой СУБД не управляет
    local n
    command -v "${1/postgresql/psql}" >/dev/null && svc_active "${DB_SVC[$1]}" || return 1
    case $1 in
        postgresql) n=$(pg <<<"SELECT COUNT(*) FROM pg_database WHERE datname='$2';") ;;
        *) n=$("$1" --batch --skip-column-names <<<"SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$2';") ;;
    esac
    [[ $n == 1 ]]
}

# Загрузить выгрузку из stdin: db_import ДОМЕН ПАРОЛЬ.
# Подключается пользователь базы этого сайта, и сам клиент работает не от root:
# в выгрузке могут быть команды оболочки (\!) и запросы к чужим базам.
db_import() {
    local d=$1 u=${SITE[$1/user]} n=${SITE[$1/db_name]} os=nobody conf rc=0 fix='/^(\/\*!|CREATE )/ s/DEFINER=`[^`]*`@`[^`]*`//g'
    [[ -z $(user_home "$u") ]] || os=$u
    if [[ ${SITE[$d/db]} == postgresql ]]; then
        ( cd / && PGPASSWORD=$2 exec runuser -u "$os" -- psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$u" -d "$n" -o /dev/null )
        return
    fi
    if [[ ${SITE[$d/db]} == mysql ]]; then fix+='; /^\/\*M!999999/d; /^INSERT /! s/utf8mb4_uca1400_ai_ci/utf8mb4_unicode_ci/g'
    else fix+='; /^INSERT /! s/utf8mb4_0900_ai_ci/utf8mb4_unicode_ci/g'; fi
    conf=$(mktemp)
    printf '[client]\nuser=%s\npassword=%s\nhost=localhost\ndefault-character-set=utf8mb4\n' "$u" "$2" > "$conf"
    # Владелец меняется после записи: в /tmp чужой файл на запись не откроет даже root
    chown "$os" "$conf"
    sed -E "$fix" | ( cd / && exec runuser -u "$os" -- "${SITE[$d/db]}" "--defaults-file=$conf" --batch "$n" ) || rc=1
    rm -f -- "$conf"
    return "$rc"
}

db_drop() { # удалить базу и пользователя сайта
    local n=${SITE[$1/db_name]} u=${SITE[$1/user]}
    if [[ ${SITE[$1/db]} == postgresql ]]; then pg <<<"DROP DATABASE IF EXISTS \"$n\" WITH (FORCE);" && pg <<<"DROP ROLE IF EXISTS \"$u\";"
    else sql <<<"DROP DATABASE IF EXISTS \`$n\`; DROP USER IF EXISTS '$u'@'localhost';"; fi
}

db_temp_create() { # db_temp_create ИМЯ ПАРОЛЬ: база для проверки копии
    if [[ ${SITE[$1/db]} == postgresql ]]; then pg <<<"CREATE ROLE \"$1\" LOGIN PASSWORD '$2';" && pg_create "$1" "$1"
    else sql <<<"CREATE DATABASE \`$1\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; CREATE USER '$1'@'localhost' IDENTIFIED BY '$2'; GRANT ALL PRIVILEGES ON \`${1//_/\\_}\`.* TO '$1'@'localhost';"; fi
}
db_temp_drop() { db_drop "$1" >/dev/null; }

db_password() { # новый пароль базы по явной команде
    local d=$1 pass
    pass=$(rand_hex 16)
    case ${SITE[$d/db]} in
        none) die "у сайта $d нет базы" ;;
        postgresql) pg <<<"ALTER ROLE \"${SITE[$d/user]}\" PASSWORD '$pass';" || die "пароль не изменён" ;;
        *) sql <<<"ALTER USER '${SITE[$d/user]}'@'localhost' IDENTIFIED BY '$pass';" || die "пароль не изменён" ;;
    esac
    secret_set "$d" db_password "$pass"
}
