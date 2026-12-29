# shellcheck shell=bash
# Резервные копии, восстановление, клонирование, перенос чужого сайта под управление ws.
#
# Копия - один файл ДОМЕН-ДАТА.tar.gz: настройки сайта, пароли, база и каталоги public и private.
# Из неё сайт восстанавливается и на чистом сервере. Файлы распаковываются и база загружается
# от имени сайта, а не root: копия могла прийти с другого сервера.

BK_DOMAIN="" BK_WORK="" BK_STAGE="" BK_PART="" CHECK_DB="" CLONE_DIR="" FILL_TMP=""
declare -A BK=() BK_INFO=() BK_SECRET=()
FILL=""             # откуда наполнять сайт: archive | dir
FILL_FROM=""        # файл копии или каталог
FILL_OLD_ROOT="" FILL_NEW_ROOT="" FILL_OLD_DOMAIN="" FILL_DB=""
FILL_CLONE=no
FILL_UNDO=""        # сайт, содержимое которого сейчас меняется: при сбое вернуть прежнее

backup_dir() { REPLY=$PREFIX/var/backups/ws/sites; }

backup_space() { # backup_space КАТАЛОГ_НАЗНАЧЕНИЯ ЕЩЁ_МБ каталог...: хватит ли места
    local dst=$1 need=$2 free x; shift 2
    for x in "$@"; do [[ ! -d $x ]] || need=$((need + $(du -sm -- "$x" 2>/dev/null | cut -f1))); done
    free=$(df -Pm "$dst" | awk 'NR==2{print $4}')
    (( free > need + 200 )) || die "мало места: нужно около $((need + 200)) МБ, свободно $free МБ"
}

backup_tar() { # код 1 у tar означает «файл менялся при чтении»: для работающего сайта это нормально
    local rc=0
    tar -czf "$1" --numeric-owner --exclude=private/.npm -C "$2" site.conf info secrets db.sql -C "$3" public private || rc=$?
    (( rc <= 1 ))
}

backup_create() { # backup_create ДОМЕН "" | -auto | -before [КАТАЛОГ] -> REPLY=файл
    local d=$1 dir=${3:-} root=$PREFIX/var/www/$1 stage stamp file n=none size=0
    if [[ -z $dir ]]; then backup_dir; dir=$REPLY; fi
    [[ -d $root/public ]] || die "$d: нет каталога /var/www/$d/public, копировать нечего"
    mkdir -p "$dir"; chmod 700 "$dir"
    [[ ${SITE[$d/db]} == none ]] || size=$(db_size "$d")
    backup_space "$dir" "$((size * 2))" "$root/public" "$root/private"
    printf -v stamp '%(%Y%m%d-%H%M%S)T'
    file=$dir/$d-$stamp${2:-}.tar.gz
    stage=$(mktemp -d "$dir/.new.XXXXXX")
    BK_STAGE=$stage
    : > "$stage/db.sql"
    if [[ ${SITE[$d/db]} != none ]]; then
        n=$(db_count "$d")
        db_dump "$d" > "$stage/db.sql" || die "$d: копия базы не удалась"
        # Оборванная выгрузка не заканчивается этой строкой
        [[ $(tail -c 400 "$stage/db.sql") == *[Dd]"ump complete"* ]] || die "$d: копия базы неполная"
    fi
    printf '%s\n' "$(render_site "$d")" > "$stage/site.conf"
    printf 'version = %s\nroot = %s\ntables = %s\nengine = %s\n' "$WS_VERSION" "$root" "$n" "${SITE[$d/db]}" > "$stage/info"
    if [[ -f $ETC_DIR/secrets/$d ]]; then cat "$ETC_DIR/secrets/$d" > "$stage/secrets"; else : > "$stage/secrets"; fi
    BK_PART=$file.part
    ( umask 077; : > "$BK_PART" )
    run_cmd "копия $d" backup_tar "$file.part" "$stage" "$root"
    rm -rf -- "${stage:?}"; BK_STAGE=""
    run_cmd "проверка копии $d" gzip -t "$file.part"
    sha256sum < "$file.part" | cut -d' ' -f1 > "$file.sha256"
    mv -f -- "$file.part" "$file"; BK_PART=""
    log_event "копия $file"
    REPLY=$file
}

backup_rotate() { # backup_rotate ДОМЕН СКОЛЬКО: только автоматические копии
    local f
    local -a all=()
    backup_dir
    for f in "$REPLY/$1"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-auto.tar.gz; do [[ ! -f $f ]] || all+=("$f"); done
    while (( ${#all[@]} > $2 )); do
        rm -f -- "${all[0]:?}" "${all[0]:?}.sha256"
        all=("${all[@]:1}")
    done
}

backup_all() { # backup_all "" | -auto: сбой одного сайта не мешает остальным
    local d failed="" keep=${SRV[backup]}
    sorted_sites
    for d in "${SITE_LIST[@]}"; do
        run_isolated backup_create "$d" "$1"
        if (( LAST_RC )); then failed+=" $d"; continue; fi
        say "  $d: готово"
        [[ $1 != -auto || $keep == none ]] || backup_rotate "$d" "$keep"
    done
    if [[ ${SRV[mail]} != none ]]; then
        run_isolated mail_backup "$1"
        if (( LAST_RC )); then failed+=" почта"
        else
            say "  почта: готово"
            [[ $1 != -auto || $keep == none ]] || mail_backup_rotate "$keep"
        fi
    fi
    if [[ -n $failed ]]; then
        log_event "копии не созданы:$failed"
        die "копии не созданы:$failed"
    fi
}

backup_list() {
    local f any=no
    backup_dir
    for f in "$REPLY/${1:-}"*.tar.gz; do
        [[ -f $f && ( -z ${1:-} || ${f##*/} =~ ^${1//./\\.}-[0-9]{8}- ) ]] || continue
        any=yes
        printf '  %6s МБ  %s\n' "$(du -m -- "$f" | cut -f1)" "${f#"$PREFIX"}"
    done
    if [[ -z ${1:-} || $1 == mail ]]; then
        mail_backup_dir
        for f in "$REPLY"/mail-*.tar; do
            [[ -f $f ]] || continue
            any=yes
            printf '  %6s МБ  %s\n' "$(du -m -- "$f" | cut -f1)" "${f#"$PREFIX"}"
        done
    fi
    [[ $any == yes ]] || say "Копий пока нет. Создать: ws backup create all"
}

backup_open() { # прочитать описание копии -> BK_DOMAIN BK BK_INFO BK_SECRET BK_WORK
    local file=$1 got f k v out
    [[ -f $file ]] || die "нет файла $file"
    if [[ -f $file.sha256 ]]; then
        got=$(sha256sum < "$file")
        [[ ${got%% *} == "$(cat -- "$file.sha256")" ]] || die "копия повреждена: контрольная сумма не совпала"
    fi
    [[ ${file##*/} != mail-*.tar ]] || die "это копия почты. Восстановить: ws mail restore ФАЙЛ"
    run_cmd "проверка копии" gzip -t "$file"
    BK_WORK=$(mktemp -d)
    run_cmd "чтение копии" tar -xzf "$file" -C "$BK_WORK" --no-same-owner --occurrence=1 site.conf info secrets db.sql
    for f in site.conf info secrets db.sql; do
        [[ -f $BK_WORK/$f && ! -L $BK_WORK/$f ]] || die "это не копия сайта ws: нет $f"
    done
    # Разбор в отдельном процессе: текущие настройки не затрагиваются
    out=$(SITES=() SITE=(); config_parse "$BK_WORK/site.conf" site
        for f in "${!SITES[@]}"; do printf '%s\n' "$f"; for k in $SITE_KEYS; do printf '%s=%s\n' "$k" "${SITE[$f/$k]:-none}"; done; done) || exit 1
    BK=() BK_INFO=() BK_SECRET=()
    BK_DOMAIN=${out%%$'\n'*}
    while IFS= read -r f; do
        [[ $f == *=* ]] || die "это не копия одного сайта ws"
        BK[${f%%=*}]=${f#*=}
    done <<<"${out#*$'\n'}"
    while IFS= read -r f; do
        if [[ $f =~ ^([a-z]+)\ =\ (.*)$ ]]; then BK_INFO[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; fi
    done < "$BK_WORK/info"
    while IFS= read -r f; do
        # Значения попадут в запросы к базе и файлы: лишних знаков быть не должно
        if [[ $f =~ ^(db_password|cms_state|cms_password|cms_user|cms_scheme|cms_admin|cms_clone)\ =\ ([A-Za-z0-9@._+-]+)$ ]]; then BK_SECRET[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; fi
    done < "$BK_WORK/secrets"
    [[ ${BK_INFO[root]:-} =~ ^(/[A-Za-z0-9._-]+){2,}$ ]] || die "это не копия сайта ws: неизвестен исходный каталог"
}

backup_check() { # пробное восстановление базы во временную: копия, которую не проверяли, может не сработать
    local file=$1 e n t pass got
    backup_open "$file"
    e=${BK[db]}
    say "  архив цел: $BK_DOMAIN, ${BK[profile]}, ws ${BK_INFO[version]:-?}"
    if [[ $e == none ]]; then say "  базы в копии нет"; return 0; fi
    if ! has_item "${SRV[db]}" "$e"; then warn "на сервере нет ${LABEL[$e]}, загрузка базы не проверена"; return 0; fi
    t=ws_check_$(rand_hex 4) pass=$(rand_hex 16)
    SITE[$t/db]=$e SITE[$t/db_name]=$t SITE[$t/user]=$t
    CHECK_DB=$t
    db_temp_create "$t" "$pass"
    got=ok
    db_import "$t" "$pass" < "$BK_WORK/db.sql" >/dev/null || got=bad
    n=$(db_count "$t") || n=0
    db_temp_drop "$t"
    CHECK_DB=""
    [[ $got == ok ]] || die "база из копии не загружается"
    [[ $n == "${BK_INFO[tables]}" ]] || die "в копии ${BK_INFO[tables]} таблиц, загрузилось $n"
    say "  база загружается, таблиц: $n"
}

backup_cleanup() { # из on_exit
    local rc=0
    [[ -z $CHECK_DB ]] || db_temp_drop "$CHECK_DB" || rc=1
    [[ -z $FILL_UNDO ]] || fill_undo "$FILL_UNDO" || rc=1
    [[ -z $FILL_TMP ]] || rm -rf -- "${FILL_TMP:?}"
    [[ -z $BK_STAGE ]] || rm -rf -- "${BK_STAGE:?}"
    [[ -z $BK_PART ]] || rm -f -- "${BK_PART:?}"
    [[ -z $BK_WORK ]] || rm -rf -- "${BK_WORK:?}"
    [[ -z $CLONE_DIR ]] || rm -rf -- "${CLONE_DIR:?}"
    return "$rc"
}

# --- наполнение сайта ---

fill_unpack() { as_site tar -xzf - -C "$2" --no-same-owner public private < "$1"; }
fill_copy() { # каталог чужого сайта читает root, пишет пользователь сайта
    local -a rc
    tar -cf - -C "$1" . | as_site tar -xf - -C "$2" --no-same-owner
    rc=("${PIPESTATUS[@]}")
    (( rc[0] <= 1 && rc[1] == 0 ))   # 1: файл менялся при чтении, сайт ведь работает
}

fill_site() { # заменить файлы и базу сайта содержимым копии или каталога
    local d=$1 new sqlfile="" u unit="" n=0
    cms_vars "$d"
    [[ ${SITE[$d/db]} == none ]] || n=$(db_count "$d")
    if ! is_placeholder "$PUB" || [[ $n != 0 ]]; then
        backup_create "$d" -before
        say "Прежнее содержимое $d сохранено: ${REPLY#"$PREFIX"}"
        cms_vars "$d"
    fi
    head_ "Перенос данных на $d"
    new=$ROOT/tmp/ws-restore; FILL_TMP=$new
    rm -rf -- "${new:?}"
    run_cmd "подготовка места" as_site mkdir -p "$new/public" "$new/private"
    if [[ $FILL == archive ]]; then
        backup_space "$ROOT" "$(( $(du -m -- "$FILL_FROM" | cut -f1) * 2 ))"
        run_cmd "распаковка файлов" fill_unpack "$FILL_FROM" "$new"
        sqlfile=$BK_WORK/db.sql
    else
        backup_space "$ROOT" 0 "$FILL_FROM"
        run_cmd "копирование файлов" fill_copy "$FILL_FROM" "$new/public"
        if [[ -n $FILL_DB ]]; then
            sqlfile=$BK_WORK/db.sql
            db_dump_name "${SITE[$d/db]}" "$FILL_DB" > "$sqlfile" || die "не удалось выгрузить базу $FILL_DB"
        fi
    fi

    # Архив мог подложить вместо каталога ссылку на чужое место
    for u in public private; do [[ -d $new/$u && ! -L $new/$u ]] || die "в копии нет каталога $u"; done

    # С этого места сайт закрыт, чтобы не записал ничего посреди замены
    FILL_UNDO=$d
    chmod 700 "$PUB"
    if [[ ${SITE[$d/node]} != none ]]; then app_unit "$d"; unit=$REPLY; systemctl stop "$unit" >/dev/null 2>&1 || true; fi
    if [[ ${SITE[$d/db]} != none && -s ${sqlfile:-/dev/null} ]]; then
        [[ -n ${SECRET[db_password]:-} ]] || die "$d: пароль базы неизвестен. Задать новый: ws db password $d"
        db_dump "$d" > "$BK_WORK/before.part" || die "$d: не удалось сохранить прежнюю базу"
        mv -- "$BK_WORK/before.part" "$BK_WORK/before.sql"
        db_recreate "$d" >/dev/null || die "$d: не удалось подготовить базу"
        db_import "$d" "${SECRET[db_password]}" < "$sqlfile" >> "$LOG_DIR/deploy.log" || die "$d: база не загрузилась"
    fi
    for u in public private; do
        rm -rf -- "${ROOT:?}/.old-$u"
        mv -T -- "$ROOT/$u" "$ROOT/.old-$u"
        mv -T -- "$new/$u" "$ROOT/$u"
    done
    chmod 700 "$ROOT/private" "$PUB"
    # Настройки некоторых CMS защищены от записи
    run_cmd "права файлов $d" chmod_as_user "$U" "$PUB"
    fill_relink "$d"
    cms_vars "$d"
    site_modes "$d"
    FILL_UNDO=""
    rm -rf -- "${ROOT:?}/.old-public" "${ROOT:?}/.old-private" "${new:?}"
    secret_set "$d" fill ""
    if [[ -n $unit ]] && app_ready "$d"; then systemctl start "$unit" >/dev/null 2>&1 || true; fi
    say "Данные перенесены."
}

fill_hint() { printf 'Повторить: ws restore ФАЙЛ, а для переноса и клона сначала ws site purge %s' "$1"; }

fill_undo() { # вернуть прежние файлы и базу
    local d=$1 u root=$PREFIX/var/www/$1 rc=0
    FILL_UNDO=""
    warn "$d: перенос не завершён, возвращаю прежнее содержимое"
    for u in public private; do
        [[ -d $root/.old-$u ]] || continue
        rm -rf -- "${root:?}/${u:?}"
        mv -T -- "$root/.old-$u" "$root/$u" || rc=1
    done
    if [[ -f $BK_WORK/before.sql ]]; then
        secret_load "$d"
        if ! db_recreate "$d" >/dev/null || ! db_import "$d" "${SECRET[db_password]}" < "$BK_WORK/before.sql" >/dev/null; then
            err "$d: прежняя база не вернулась, она есть в копии: ws backup list $d"; rc=1
        fi
    fi
    chmod 750 "$root/public" || rc=1
    if [[ ${SITE[$d/node]} != none ]] && app_ready "$d"; then app_unit "$d"; systemctl start "$REPLY" >/dev/null 2>&1 || true; fi
    return "$rc"
}

# --- настройки CMS после переноса ---

# Где CMS хранит доступ к базе: файлы | вид записи | хост имя пользователь пароль префикс
declare -A CONF_MAP=(
    [joomla]='configuration.php|var|host db user password dbprefix'
    [wordpress]='wp-config.php|define|DB_HOST DB_NAME DB_USER DB_PASSWORD -'
    [opencart]='config.php admin/config.php|define|DB_HOSTNAME DB_DATABASE DB_USERNAME DB_PASSWORD DB_PREFIX'
    [modx]='core/config/config.inc.php|var|database_server dbase database_user database_password table_prefix'
    [drupal]='sites/default/settings.php|array|host database username password prefix'
    [prestashop]='app/config/parameters.php|array|database_host database_name database_user database_password database_prefix'
)

conf_read() { # conf_read ПРАВИЛА КАТАЛОГ -> CONF_HOST CONF_NAME CONF_USER CONF_PASS CONF_PREFIX; код 1, если настроек нет
    local files kind keys file k re v text
    local -a got=()
    CONF_HOST="" CONF_NAME="" CONF_USER="" CONF_PASS="" CONF_PREFIX=""
    [[ -n ${CONF_MAP[$1]:-} ]] || return 1
    IFS='|' read -r files kind keys <<<"${CONF_MAP[$1]}"
    file=$2/${files%% *}
    [[ -f $file ]] || return 1
    # Без строк-комментариев: в них бывают примеры
    text=$(grep -Ev '^[[:space:]]*(\*|//|#|/\*)' "$file") || return 1
    if [[ $1 == drupal ]]; then
        # Только описание основной базы: дальше в файле могут быть, например, пароли Redis
        v=$(sed -n "/\$databases\['default'\]\['default'\] *=/,/^[])];/p" <<<"$text")
        text=${v:-$text}
    fi
    for k in $keys; do
        case $kind in
            var) re="\\\$$k\\s*=\\s*" ;;
            define) re="define\\(\\s*['\"]$k['\"]\\s*,\\s*" ;;
            array) re="['\"]$k['\"]\\s*=>\\s*" ;;
        esac
        v=$(grep -oP -- "$re(['\"])\\K.*?(?=(?<!\\\\)\\1)" <<<"$text" | tail -1) || v=""
        got+=("$v")
    done
    CONF_HOST=${got[0]} CONF_NAME=${got[1]} CONF_USER=${got[2]} CONF_PASS=${got[3]} CONF_PREFIX=${got[4]}
    [[ -n $CONF_NAME ]]
}

conf_write() { # вписать новую базу; вызывать после cms_vars
    local rules=${PROFILE[$P/rules]} files kind keys
    IFS='|' read -r files kind keys <<<"${CONF_MAP[$rules]}"
    # Меняются только прежние значения: в файле бывают примеры и пароли других служб
    export O_HOST=$CONF_HOST O_NAME=$CONF_NAME O_USER=$CONF_USER O_PASS=$CONF_PASS
    export C_HOST=localhost C_NAME=${SITE[$D/db_name]} C_USER=$U C_PASS=${SECRET[db_password]}
    # shellcheck disable=SC2016
    run_cmd "доступ к базе в настройках $D" site_php -r '
        [$files, $kind, $keys] = array_slice($argv, 1);
        $keys = array_combine(["C_HOST", "C_NAME", "C_USER", "C_PASS"], array_slice(explode(" ", $keys), 0, 4));
        foreach (explode(" ", $files) as $f) {
            if (!is_file($f)) { echo "нет файла $f\n"; exit(1); }
            @chmod(dirname($f), 0750); @chmod($f, 0640);
            $s = file_get_contents($f);
            foreach ($keys as $env => $k) {
                $re = ["var" => "\\$$k\\s*=\\s*", "define" => "define\\(\\s*[\x27\"]{$k}[\x27\"]\\s*,\\s*", "array" => "[\x27\"]{$k}[\x27\"]\\s*=>\\s*"][$kind];
                $n = 0; $old = (string) getenv("O" . substr($env, 1));
                $s = preg_replace_callback("~($re)([\x27\"])((?:(?!\\2)[^\\\\]|\\\\.)*)\\2~", function ($m) use ($env, $old, &$n) {
                    if ($m[3] !== $old) return $m[0];
                    $n++;
                    return $m[1] . var_export((string) getenv($env), true);
                }, $s);
                if (!$n) { echo "$f: нет параметра $k\n"; exit(1); }
            }
            # У MODX имя базы есть ещё и в строке подключения
            $s = preg_replace_callback("~(\\\$database_dsn\\s*=\\s*.*?host=)[^;]*(;dbname=)[^;]*~", fn($m) => $m[1] . getenv("C_HOST") . $m[2] . getenv("C_NAME"), $s);
            if (file_put_contents($f, $s) === false) exit(1);
        }
    ' -- "$files" "$kind" "$keys"
    unset C_HOST C_NAME C_USER C_PASS O_HOST O_NAME O_USER O_PASS
}

replace_text() { # replace_text СТАРОЕ НОВОЕ файлы...: от имени пользователя сайта, буквально
    local a=$1 b=$2; shift 2
    sed_quote "$a" "$b"
    run_cmd "замена адресов и путей" as_site sed -i "s|$QA|$QB|g" "$@"
}
replace_dir() { # то же для каталога: /var/www/a не заденет /var/www/ab
    local a=$1 b=$2; shift 2
    sed_quote "$a" "$b"
    run_cmd "замена путей" as_site sed -i "s|$QA\\([/'\"]\\)|$QB\\1|g" "$@"
}
sed_quote() { # -> QA QB
    QA=$(printf '%s' "$1" | sed 's/[][\.*^$|]/\\&/g')
    QB=$(printf '%s' "$2" | sed 's/[\&|]/\\&/g')
}

files_with() { # текстовые файлы сайта, где встречается строка из stdin -> FOUND
    local tmp
    tmp=$(mktemp); chmod 644 "$tmp"
    as_site grep -rlZIF --exclude-dir={cache,logs,node_modules,vendor,.git} -f - -- "$PUB" "$ROOT/private" > "$tmp" || true
    mapfile -d '' -t FOUND < "$tmp"
    rm -f -- "$tmp"
}

fill_relink() { # пути, доступ к базе и адрес сайта
    local d=$1 rules old=${FILL_OLD_DOMAIN:-$1} oldpass=${BK_SECRET[db_password]:-} f
    cms_vars "$d"
    rules=${PROFILE[$P/rules]}
    # В копии лежит весь каталог сайта, при переносе чужого - только то, что станет public
    FILL_NEW_ROOT=$ROOT; [[ $FILL != dir ]] || FILL_NEW_ROOT=$PUB
    if [[ $FILL_OLD_ROOT != "$FILL_NEW_ROOT" ]]; then
        files_with <<<"$FILL_OLD_ROOT"
        (( ${#FOUND[@]} == 0 )) || replace_dir "$FILL_OLD_ROOT" "$FILL_NEW_ROOT" "${FOUND[@]}"
    fi
    if [[ ${SITE[$d/db]} != none && ${SITE[$d/node]} == none ]]; then
        if conf_read "$rules" "$PUB"; then conf_write
        elif [[ -z ${CONF_MAP[$rules]:-} ]]; then
            # Обычный PHP: файл с настройками находим по паролю, он случайный и больше нигде не встретится
            FOUND=()
            [[ ! $oldpass =~ ^[0-9a-f]{32}$ ]] || files_with <<<"$oldpass"
            if (( ${#FOUND[@]} )); then
                # Пароль - через файл с командами: в списке процессов его не видно
                f=$(mktemp)
                printf 's/%s/%s/g\ns/\\b%s\\b/%s/g\ns/\\b%s\\b/%s/g\n' "$oldpass" "${SECRET[db_password]}" "${BK[db_name]}" "${SITE[$d/db_name]}" "${BK[user]}" "$U" > "$f"
                run_cmd "доступ к списку замен" chown "$U" "$f"
                run_cmd "доступ к базе в настройках $d" as_site sed -i -f "$f" "${FOUND[@]}"
                rm -f -- "$f"
            elif [[ $oldpass != "${SECRET[db_password]}" || ${BK[db_name]:-} != "${SITE[$d/db_name]}" ]]; then
                warn "$d: не нашёл, где сайт хранит пароль базы. Впишите новый доступ сами: ws site access $d"
                [[ $FILL_CLONE == no ]] || warn "$d: пока он не вписан, клон может работать с базой $old!"
            fi
        fi
    fi
    f=cms_moved_$rules
    if declare -F "$f" >/dev/null && conf_read "$rules" "$PUB"; then "$f" "$old" "$d"
    elif [[ $old != "$d" ]]; then note "$d: проверьте, не записан ли в настройках сайта прежний адрес $old"; fi
}

# --- команды ---

fill_secrets() { # пароли и состояние CMS из копии
    local k
    local -a kv=(cms_state none cms_clone "")
    secret_load "$DOMAIN"
    if [[ $DOMAIN == "$BK_DOMAIN" && -n ${BK_SECRET[db_password]:-} && -z ${SECRET[db_password]:-} ]]; then kv+=(db_password "${BK_SECRET[db_password]}"); fi
    [[ ${BK_SECRET[cms_state]:-} == "done" ]] || unset 'BK_SECRET[cms_state]'   # оборванную установку не воскрешаем
    for k in cms_state cms_password cms_user cms_scheme cms_admin cms_clone; do
        [[ -z ${BK_SECRET[$k]:-} ]] || kv+=("$k" "${BK_SECRET[$k]}")
    done
    [[ $FILL_CLONE == no ]] || kv+=(cms_clone yes)
    secret_set "$DOMAIN" "${kv[@]}"
}

restore_new() { # сайта ещё нет: создать его по описанию из копии
    local k
    SITES[$DOMAIN]=1 TOUCHED[$DOMAIN]=1
    # MariaDB и MySQL вместе не живут: сайт переходит на ту, что есть на сервере
    case ${BK[db]} in
        mariadb) ! has_item "${SRV[db]}" mysql || BK[db]=mysql ;;
        mysql) ! has_item "${SRV[db]}" mariadb || BK[db]=mariadb ;;
    esac
    for k in profile php node start db ssl sftp cms_title cms_user cms_email cms_lang; do
        [[ ${BK[$k]:-none} == none ]] || SITE[$DOMAIN/$k]=${BK[$k]}
    done
    SITE[$DOMAIN/install_cms]=no
    if [[ ${BK[install_cms]} == yes && ${BK_SECRET[cms_state]:-} == "done" ]]; then SITE[$DOMAIN/install_cms]=yes; fi
    if [[ $DOMAIN == "$BK_DOMAIN" ]]; then
        for k in user db_name www locked; do SITE[$DOMAIN/$k]=${BK[$k]}; done
    else
        SITE[$DOMAIN/locked]=yes
        SITE[$DOMAIN/www]=no
    fi
    [[ ${BK[mail]:-none} == none ]] || note "Отправку писем для $DOMAIN настройте заново: ws mail relay $DOMAIN"
    if [[ $FILL_CLONE == yes ]]; then state_finish "копия $BK_DOMAIN на $DOMAIN"; else state_finish "восстановлен сайт $DOMAIN"; fi
}

restore_file() { # restore_file ФАЙЛ [НОВЫЙ_ДОМЕН]
    backup_open "$1"
    FILL=archive FILL_FROM=$1 FILL_OLD_ROOT=${BK_INFO[root]} FILL_OLD_DOMAIN=$BK_DOMAIN
    DOMAIN=${2:-$BK_DOMAIN}
    say "Копия: $BK_DOMAIN, ${PROFILE[${BK[profile]}/label]:-${BK[profile]}}, база: ${LABEL[${BK[db]}]:-${BK[db]}}"
    if [[ -z ${SITES[$DOMAIN]:-} ]]; then restore_new; return 0; fi

    [[ ${SITE[$DOMAIN/profile]} == "${BK[profile]}" ]] || die "$DOMAIN: на сервере ${SITE[$DOMAIN/profile]}, а в копии ${BK[profile]}"
    if [[ ${BK[db]} != "${SITE[$DOMAIN/db]}" ]]; then
        [[ ${BK[db]} != none && ${SITE[$DOMAIN/db]} != none && ${BK[db]} != postgresql && ${SITE[$DOMAIN/db]} != postgresql ]] \
            || die "$DOMAIN: база сайта - ${LABEL[${SITE[$DOMAIN/db]}]}, а в копии ${LABEL[${BK[db]}]}"
    fi
    [[ $DRY_RUN == no ]] || { say "Пробный запуск: ничего не записано."; return 0; }
    warn "Файлы и база $DOMAIN будут заменены. Нынешнее содержимое сначала сохраню"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите домен: "
        [[ $REPLY == "$DOMAIN" ]] || { say "Отменено, ничего не изменено."; return 0; }
    fi
    take_lock
    fill_site "$DOMAIN"
    fill_secrets
    # Планировщик и адреса зависят от того, что теперь лежит на сайте
    sorted_sites
    configs_deploy
    cms_https_sync "$DOMAIN"
}

cmd_restore() {
    local file=${1:-} as=""
    [[ -n $file ]] || die "использование: ws restore ФАЙЛ [--as ДОМЕН]. Список копий: ws backup list"
    shift
    if [[ ${1:-} == --as ]]; then need_arg "$@"; norm_domain "$2" || exit 1; as=$REPLY; shift 2; fi
    (( $# == 0 )) || die "лишний параметр: $1"
    [[ $file != */* && ! -e $file ]] && { backup_dir; file=$REPLY/$file; }
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    require_ready
    if [[ -n $as && -n ${SITES[$as]:-} ]]; then die "сайт $as уже есть. Восстановить в него можно только его собственную копию"; fi
    restore_file "$file" "$as"
}

cmd_backup() {
    local sub=${1:-list} target
    (( $# == 0 )) || shift
    state_load
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ ${WS_FSROOT:-} || $EUID == 0 ]] || die "нужны права root: запустите через sudo"
    case $sub in
        list) (( $# <= 1 )) || die "лишний параметр: $2"; backup_list "${1:-}"; return ;;
        create|check) ;;
        *) die "использование: ws backup create all|mail|ДОМЕН, ws backup list [ДОМЕН], ws backup check ФАЙЛ" ;;
    esac
    on_server
    target=${1:-}
    [[ -n $target ]] || die "укажите $([[ $sub == check ]] && echo 'файл копии' || echo 'домен или all')"
    if [[ $sub == check ]]; then
        (( $# == 1 )) || die "лишний параметр: $2"
        [[ $target == */* || -e $target ]] || { backup_dir; target=$REPLY/$target; }
        take_lock
        backup_check "$target"
        return
    fi
    # Ночная копия подождёт, если в это время идут другие изменения
    [[ ${2:-} != --auto ]] || WS_LOCK_WAIT=${WS_LOCK_WAIT:-3600}
    take_lock
    state_load   # пока ждали, настройки могли измениться
    if [[ $target == mail ]]; then
        (( $# == 1 )) || die "лишний параметр: $2"
        [[ ${SRV[mail]} != none ]] || die "почтового сервера нет. Установить: ws mail setup ИМЯ"
        mail_backup ""
        say "Копия: ${REPLY#"$PREFIX"}"
    elif [[ $target == all ]]; then
        [[ -z ${2:-} || $2 == --auto ]] || die "лишний параметр: $2"
        backup_all "${2:+-auto}"
    else
        (( $# == 1 )) || die "лишний параметр: $2"
        need_site "$target"
        backup_create "$DOMAIN" ""
        say "Копия: ${REPLY#"$PREFIX"}"
    fi
    if [[ -z ${2:-} ]]; then note "Копия лежит на этом же сервере и содержит пароли. Перенесите её в надёжное место"; fi
}

site_clone() { # ws site clone ОТКУДА КУДА
    local from=$1 to
    norm_domain "${2:-}" || exit 1
    to=$REPLY
    [[ -z ${SITES[$to]:-} ]] || die "сайт $to уже есть"
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    [[ $DRY_RUN == no ]] || die "у этой команды нет пробного запуска"
    require_ready
    take_lock
    backup_dir
    mkdir -p "$REPLY"; chmod 700 "$REPLY"
    CLONE_DIR=$(mktemp -d "$REPLY/.clone.XXXXXX")
    backup_create "$from" "" "$CLONE_DIR"
    FILL_CLONE=yes
    restore_file "$REPLY" "$to"
    note "Клон закрыт паролем и не выполняет задания по расписанию"
    note "Почта, оплата и другие внешние службы в нём настроены как на $from: не оформляйте в клоне настоящих заказов"
}

# --- перенос сайта, созданного не через ws ---

ADOPT_LINKS=()

vhost_find() { # включённые файлы Nginx и Apache, где описан домен -> VHOSTS
    local f re="${1//./\\.}"
    VHOSTS=()
    for f in "$PREFIX"/etc/nginx/sites-enabled/* "$PREFIX"/etc/nginx/conf.d/*.conf "$PREFIX"/etc/apache2/sites-enabled/*.conf; do
        [[ -f $f ]] || continue
        case ${f##*/} in ws-*|000-ws-*) continue ;; esac
        if grep -Eqi "^[^#]*(server_name|ServerName|ServerAlias)[[:space:]]([^#;]*[[:space:]])?(www\\.)?$re([[:space:];:]|\$)" "$f"; then VHOSTS+=("$f"); fi
    done
}

vhost_only() { # vhost_only ФАЙЛ ДОМЕН: нет ли в файле других сайтов
    local n
    while read -r n; do
        n=${n%%:*}
        [[ -z $n || $n == "$2" || $n == "www.$2" || $n == _ ]] || return 1
    done < <(grep -Ehi '^[^#]*(server_name|ServerName|ServerAlias)[[:space:]]' "$1" | sed -E 's/#.*//; s/.*(server_name|ServerName|ServerAlias)[[:space:]]+//I; s/;.*//' | tr -s '[:space:]' '\n')
}

adopt_unlink() { # внутри транзакции: при откате ссылка вернётся
    local f
    for f in "${ADOPT_LINKS[@]}"; do
        [[ -L $f ]] || continue
        txn_remove_link "$f"; WEB_FORCE=yes
    done
}

site_adopt() { # ws site adopt ДОМЕН --profile ТИП --from КАТАЛОГ [--from-db ИМЯ] [параметры сайта]
    local d f e rules engine=""
    local -a opts=()
    [[ -n ${1:-} ]] || die "использование: ws site adopt ДОМЕН --profile ТИП --from КАТАЛОГ [параметры сайта]"
    norm_domain "$1" || exit 1
    d=$REPLY DOMAIN=$REPLY; shift
    [[ -z ${SITES[$d]:-} ]] || die "сайт $d уже управляется ws"
    while (( $# )); do
        case $1 in
            --from) need_arg "$@"; FILL_FROM=$2; shift 2 ;;
            --from-db) need_arg "$@"; FILL_DB=$2; shift 2 ;;
            *) opts+=("$1"); shift ;;
        esac
    done
    [[ -n $FILL_FROM && -d $FILL_FROM ]] || die "укажите каталог с файлами сайта: --from /var/www/старый"
    FILL_FROM=$(cd -- "$FILL_FROM" && pwd -P)
    [[ $FILL_FROM =~ ^/[A-Za-z0-9._/-]+$ && $FILL_FROM != / ]] || die "--from: в пути допустимы латинские буквы, цифры и знаки . _ - /"
    [[ $FILL_FROM/ != "$PREFIX/var/www/$d/"* ]] || die "/var/www/$d нужен самому ws. Сначала переименуйте этот каталог, например в /var/www/$d.old, и поправьте путь в прежнем конфиге веб-сервера"
    SITES[$d]=1 TOUCHED[$d]=1
    parse_site_opts "$d" "${opts[@]}"
    [[ $SANDBOX == no ]] || die "в песочнице эта команда не работает"
    require_ready
    profile_exists "${SITE[$d/profile]:-}" || die "укажите тип сайта: --profile. Список: ws profiles"
    [[ ${SITE[$d/install_cms]:-no} == no ]] || die "сайт уже есть, CMS устанавливать не нужно"
    set_site "$d" install_cms no
    rules=${PROFILE[${SITE[$d/profile]}/rules]}

    if [[ -z $FILL_DB ]] && conf_read "$rules" "$FILL_FROM"; then
        case $CONF_HOST in localhost|127.0.0.1|localhost:*|127.0.0.1:*|"") ;; *) die "$d: база сайта на другом сервере ($CONF_HOST), перенесите её вручную" ;; esac
        FILL_DB=$CONF_NAME
    fi
    if [[ -n $FILL_DB ]]; then
        [[ $FILL_DB =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "недопустимое имя базы: $FILL_DB"
        for e in mariadb mysql postgresql; do   # MariaDB первой: она отзывается и на имя mysql
            if db_exists "$e" "$FILL_DB"; then engine=$e; break; fi
        done
        [[ -n $engine ]] || die "не нашёл на сервере базу $FILL_DB"
        [[ -z ${SITE[$d/db]:-} || ${SITE[$d/db]} == "$engine" ]] || die "база $FILL_DB находится в ${LABEL[$engine]}, укажите --db $engine"
        set_site "$d" db "$engine"
    elif [[ -n ${CONF_MAP[$rules]:-} ]]; then die "$d: в $FILL_FROM нет настроек ${PROFILE[${SITE[$d/profile]}/label]}. Проверьте --profile и --from"
    fi
    if [[ $rules == drupal && ! -d $FILL_FROM/vendor && -d $FILL_FROM/../vendor ]]; then
        die "$d: библиотеки Drupal лежат вне каталога сайта ($FILL_FROM/../vendor), такой сайт ws перенести не умеет"
    fi
    # Готовый сайт не нужно закрывать паролем
    set_site "$d" locked no

    vhost_find "$d"
    for f in "${VHOSTS[@]}"; do
        [[ -L $f ]] && vhost_only "$f" "$d" || die "$d описан в ${f#"$PREFIX"}. Этот файл отключить сам не могу: в нём есть другие сайты или это не ссылка. Уберите из него $d и повторите"
        ADOPT_LINKS+=("$f")
    done

    FILL=dir FILL_OLD_ROOT=$FILL_FROM FILL_OLD_DOMAIN=$d
    BK_WORK=$(mktemp -d)
    head_ "Перенос $d под управление ws"
    say "  файлы: копия из $FILL_FROM"
    [[ -z $FILL_DB ]] || say "  база:  копия $FILL_DB (${LABEL[$engine]})"
    for f in "${ADOPT_LINKS[@]}"; do say "  будет отключён прежний конфиг ${f#"$PREFIX"}"; done
    note "Прежние файлы и база останутся на месте. Изменения, сделанные на сайте во время копирования, в новую копию не попадут"
    state_finish "сайт $d перенесён под управление ws"
    [[ $DRY_RUN == no ]] || return 0
    note "Проверьте сайт. Прежние задания cron, пул PHP и резервные копии уберите сами, затем можно удалить $FILL_FROM"
}

# --- полное удаление ---

site_purge() {
    local d=$1 u=${SITE[$1/user]} web x copy
    on_server
    warn "Сайт $d будет удалён полностью: файлы, база, пользователь, пароли. Сначала сохраню копию"
    if [[ $ASSUME_YES == no ]]; then
        read_line "Для подтверждения введите домен: "
        [[ $REPLY == "$d" ]] || { say "Отменено, ничего не изменено."; return 0; }
        ASSUME_YES=yes
    fi
    take_lock
    backup_create "$d" -before; copy=$REPLY
    unset "SITES[$d]"
    state_finish "удалён сайт $d"
    # Каталоги и база - только после того, как веб-сервер и PHP перестали их использовать
    [[ ${SITE[$d/db]} == none ]] || db_drop "$d"
    [[ $u =~ ^ws_[a-z0-9_]+$ && $(user_home "$u") == "/var/www/$d" ]] || die "$d: пользователь $u не принадлежит этому сайту, файлы оставлены"
    rm -rf -- "${PREFIX}/var/www/${d:?}"
    for web in www-data caddy; do
        if [[ " $(id -nG "$web" 2>/dev/null) " == *" $u "* ]]; then run_cmd "отзыв доступа $web" gpasswd -d "$web" "$u"; fi
    done
    for x in {1..20}; do   # процессы PHP этого сайта завершаются не мгновенно
        ! userdel "$u" 2>/dev/null || break
        sleep 0.5
    done
    [[ -z $(user_home "$u") ]] || run_cmd "удаление пользователя $u" userdel "$u"
    if getent group "$u" >/dev/null; then run_cmd "удаление группы $u" groupdel "$u"; fi
    if [[ -d $PREFIX/etc/letsencrypt/live/ws-$d ]]; then run_cmd "удаление сертификата $d" certbot delete --non-interactive --cert-name "ws-$d"; fi
    rm -f -- "${ETC_DIR:?}/secrets/${d:?}" "${ETC_DIR:?}/env/${d:?}" "${ETC_DIR:?}/ssl/${d:?}.crt" "${ETC_DIR:?}/ssl/${d:?}.key" "${PREFIX}/etc/ws-mail/${d:?}.conf"
    say "Сайт $d удалён. Копия: ${copy#"$PREFIX"}"
}
