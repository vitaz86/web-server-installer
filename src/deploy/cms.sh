# shellcheck shell=bash
# Установка CMS.
#
# Ставим только на пустое место: в public лежит лишь заготовка ws, в базе нет таблиц.
# Поэтому при сбое можно всё убрать и начать заново, не рискуя чужими данными.
# Пока идёт установка, public закрыт для веб-сервера (права 700).
#
# <правила> - поле setup профиля, а если его нет, rules.
# Файл CMS описывает: cms_files_<правила> (положить файлы) и cms_setup_<правила> (установить),
# cms_https_<правила> (перевести на https). Они выполняются внутри run_cmd, где set -e не действует,
# поэтому шаги соединены через &&.

CMS_BUSY=""      # сайт, установка которого сейчас идёт: при сбое его надо очистить
CMS_TMP=""
CMS_CHANGED=no

cms_vars() { # общие переменные для функций CMS
    D=$1 P=${SITE[$1/profile]} U=${SITE[$1/user]} V=${SITE[$1/php]}
    ROOT=$PREFIX/var/www/$1 PUB=$PREFIX/var/www/$1/public
    RULES=${PROFILE[$P/setup]:-${PROFILE[$P/rules]:-}}
    ssl_select "$1"
    SCHEME=http; [[ $CERT_KIND != le ]] || SCHEME=https
    secret_load "$1"
}

cms_admin() { # путь к странице входа -> REPLY
    REPLY=${SECRET[cms_admin]:-${PROFILE[${SITE[$1/profile]}/admin]:-}}
    [[ -z $REPLY || $REPLY == */* ]] || REPLY+=/
}

cms_https() { # перевести на https; у родственных CMS функция общая
    if declare -F "cms_https_$RULES" >/dev/null; then "cms_https_$RULES"; else "cms_https_${PROFILE[$P/rules]}"; fi
}

# От имени пользователя сайта. Пароли передаются через окружение: в списке процессов их не видно
as_site() { ( cd "$PUB" && TMPDIR=$ROOT/tmp exec runuser -u "$U" -- env "HOME=$ROOT/tmp" "$@" ); } # HOME runuser подменяет сам
site_php() { as_site "php$V" "$@"; }

# php с параметрами из окружения: site_php_args СКРИПТ аргумент... ; @ИМЯ заменяется значением переменной
site_php_args() {
    # shellcheck disable=SC2016
    site_php -r '
        $a = array_slice($argv, 1);
        foreach ($a as $k => $v) {
            $a[$k] = preg_replace_callback("/@([A-Z_]+)$/", fn($m) => (string) getenv($m[1]), $v);
        }
        $_SERVER["argv"] = $argv = $a;
        $_SERVER["argc"] = $argc = count($a);
        $_SERVER["SCRIPT_FILENAME"] = $_SERVER["SCRIPT_NAME"] = $_SERVER["PHP_SELF"] = $a[0];
        require $a[0];
    ' -- "$@"
}

xml_text() { # замены взяты в кавычки: в bash 5.2 голый & означал бы найденный текст
    local t=${1//&/"&amp;"}
    t=${t//</"&lt;"}; t=${t//>/"&gt;"}; REPLY=${t//\"/"&quot;"}
}
sql_quote() { REPLY=${1//\\/\\\\}; REPLY="'${REPLY//\'/\'\'}'"; }

is_placeholder() { # в каталоге только заготовка ws
    local dir=$1
    [[ $(find "$dir" -mindepth 1 -printf x | head -c 2) == x && -f $dir/index.html ]] && grep -q 'подготовлен. Загрузите файлы' "$dir/index.html"
}

cms_check() { # для deploy_check: можно ли ставить
    local d=$1 dir=$PREFIX/var/www/$1/public
    [[ ${SITE[$d/install_cms]} == yes && ${SITE[$d/enabled]} == yes ]] || return 0
    secret_load "$d"
    case ${SECRET[cms_state]:-none} in
        done)
            [[ ${ORIG_SITE[$d/profile]:-${SITE[$d/profile]}} == "${SITE[$d/profile]}" ]] \
                || bad "$d: на сайте уже стоит другая CMS. Сначала очистите его: ws site reset $d"
            return 0 ;;
        installing) bad "$d: прошлая установка CMS оборвалась на середине. Очистить и начать заново: ws site reset $d"; return 0 ;;
    esac
    if [[ -d $dir ]] && ! is_placeholder "$dir"; then
        bad "$d: в public уже есть файлы, CMS поверх них не ставлю. Уберите файлы или укажите --no-install-cms"
    fi
}

# --- загрузка ---

# Последний выпуск с GitHub: github_release РЕПОЗИТОРИЙ ШАБЛОН_ВЕРСИИ ШАБЛОН_ФАЙЛА -> REL_VER REL_URL REL_SHA
github_release() {
    local json=$CMS_TMP/releases.json
    run_cmd "список версий $1" curl -fsSL --retry 3 -m 60 -o "$json" "https://api.github.com/repos/$1/releases?per_page=50"
    # shellcheck disable=SC2016
    read -r REL_VER REL_URL REL_SHA < <("php$V" -r '
        $best = null;
        foreach (json_decode(file_get_contents($argv[1]), true) ?: [] as $r) {
            $ver = ltrim($r["tag_name"], "v");
            if ($r["draft"] || $r["prerelease"] || !preg_match("/^$argv[2]$/", $ver)) continue;
            foreach ($r["assets"] as $a) {
                if (!preg_match("/^$argv[3]$/", $a["name"]) || !preg_match("/^sha256:([0-9a-f]{64})$/", $a["digest"] ?? "", $m)) continue;
                if (!$best || version_compare($ver, $best[0], ">")) $best = [$ver, $a["browser_download_url"], $m[1]];
            }
        }
        echo implode(" ", $best ?? []), "\n";
    ' -- "$json" "$2" "$3") || true
    [[ -n ${REL_SHA:-} && $REL_URL == https://github.com/"$1"/* ]] || die "$1: не нашёл выпуск с контрольной суммой"
}

fetch() { # fetch АДРЕС ФАЙЛ [SHA256 или MD5: некоторые CMS публикуют только его]
    local got
    run_cmd "загрузка ${1##*/}" curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' -m 900 -o "$2" "$1"
    if [[ -n ${3:-} ]]; then
        if (( ${#3} == 32 )); then got=$(md5sum < "$2"); else got=$(sha256sum < "$2"); fi
        [[ ${got%% *} == "$3" ]] || die "контрольная сумма ${1##*/} не совпала, файл не использую"
    fi
    chmod 644 "$2"
}

unpack() { # unpack АРХИВ ФАЙЛ-ПРИЗНАК [КАТАЛОГ]: распаковать и перенести в public каталог, где лежит признак;
    # остальное содержимое архива - в КАТАЛОГ, если признак лежал в подкаталоге web
    local dir=$ROOT/tmp/ws-unpack src="" x
    rm -rf -- "$dir"
    run_cmd "распаковка" as_site unzip -q "$1" -d "$dir"
    for x in "$dir" "$dir"/* "$dir"/*/*; do
        if [[ -f $x/$2 ]]; then src=$x; break; fi
    done
    [[ -n $src ]] || die "в архиве нет $2: формат изменился, установка невозможна"
    # Не cp каталог/. : он перенёс бы и права каталога, открыв public посреди установки
    run_cmd "перенос файлов" as_site find "$src" -mindepth 1 -maxdepth 1 -exec mv -t "$PUB" -- {} +
    if [[ -n ${3:-} && ${src##*/} == web ]]; then
        run_cmd "каталог программы" as_site mkdir -p "$3"
        run_cmd "перенос файлов" as_site find "${src%/*}" -mindepth 1 -maxdepth 1 ! -name web -exec mv -t "$3" -- {} +
    fi
    rm -rf -- "$dir"
}

# --- установка ---

cms_clean() { # вернуть заготовку и пустую базу; вызывать, только если содержимое поставил ws
    local d=$1
    CMS_BUSY=""
    cms_vars "$d"
    rm -rf -- "${PUB:?}" "${ROOT:?}/private/storage" "${ROOT:?}/private/drupal" "${ROOT:?}/private/roundcube" "${ROOT:?}/private/webmail" "${ROOT:?}/tmp/ws-unpack" "${ROOT:?}/tmp/ws-outer"
    make_public "$d"
    [[ ${SITE[$d/db]} == none ]] || db_recreate "$d" || return 1
    secret_set "$d" cms_state none cms_admin ""
}

cms_abort() { # из on_exit
    [[ -z $CMS_TMP ]] || rm -rf -- "$CMS_TMP"
    [[ -n $CMS_BUSY ]] || return 0
    warn "$CMS_BUSY: установка CMS не удалась, возвращаю пустой каталог и базу"
    cms_clean "$CMS_BUSY"
}

cms_install() {
    local d=$1 n
    cms_vars "$d"
    [[ ${SECRET[cms_state]:-none} != done ]] || return 0
    head_ "Установка ${PROFILE[$P/label]} на $d"
    is_placeholder "$PUB" || die "$d: в public уже есть файлы, CMS поверх них не ставлю"
    if [[ ${SITE[$d/db]} != none ]]; then
        n=$(db_count "$d")
        [[ $n == 0 ]] || die "$d: в базе ${SITE[$d/db_name]} уже есть таблицы, CMS поверх них не ставлю"
        [[ -n ${SECRET[db_password]:-} ]] || die "$d: пароль базы неизвестен. Задать новый: ws db password $d"
    fi

    CMS_TMP=$(mktemp -d); chmod 755 "$CMS_TMP"
    # Пароль: OpenCart принимает не больше 20 символов, Joomla - не меньше 12
    secret_set "$d" cms_state installing cms_user "${SITE[$d/cms_user]}" cms_password "${SECRET[cms_password]:-$(rand_hex 9)}"
    CMS_BUSY=$d
    chmod 700 "$PUB"
    rm -f -- "$PUB/index.html"
    "cms_files_$RULES"
    export C_TITLE=${SITE[$d/cms_title]} C_USER=${SITE[$d/cms_user]} C_EMAIL=${SITE[$d/cms_email]} \
        C_PASS=${SECRET[cms_password]} C_DBPASS=${SECRET[db_password]:-}
    "cms_setup_$RULES"
    unset C_TITLE C_USER C_EMAIL C_PASS C_DBPASS
    n=${PROFILE[$P/installer]:-}
    [[ -z $n ]] || rm -rf -- "${PUB:?}/$n"
    [[ -s $PUB/${PROFILE[$P/config]} ]] || die "$d: установщик не создал ${PROFILE[$P/config]}, подробности: $LOG_DIR/deploy.log"
    if [[ ${SITE[$d/db]} != none ]]; then
        n=$(db_count "$d")
        [[ $n != 0 ]] || die "$d: установщик не создал таблицы в базе, подробности: $LOG_DIR/deploy.log"
    fi
    site_modes "$d"
    CMS_BUSY=""
    secret_set "$d" cms_state done cms_scheme "$SCHEME"
    rm -rf -- "$CMS_TMP"; CMS_TMP=""
    say "${PROFILE[$P/label]} установлен. Вход: $SCHEME://$d/$(cms_admin "$d"; printf %s "$REPLY")"
    cms_probe "$d"
}

cms_probe() { # отвечают ли главная и страница входа
    local d=$1 path code port=80 auth=""
    [[ $SCHEME == http ]] || port=443
    [[ ${SITE[$d/locked]} == no ]] || auth="user = \"ws:${SECRET[http_password]:-}\""
    cms_admin "$d"
    for path in "" "$REPLY"; do
        code=$(curl -sk --noproxy '*' -m 60 -K - -o /dev/null -w '%{http_code}' --resolve "$d:$port:127.0.0.1" "$SCHEME://$d/$path" <<<"$auth") || code=000
        if [[ $RULES == drupal && -z $path && $code == 403 ]]; then note "$d: главная закрыта для посетителей, пока вы не выберете её в админке Drupal"; continue; fi
        [[ $code =~ ^[23] ]] || warn "$d: страница /$path отвечает кодом $code. Журналы: /var/www/$d/logs, ${WEB_LOGS[${SRV[web]}]}"
    done
}

cms_deploy() {
    local d
    CMS_CHANGED=no CMS_FAILED=""
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        if [[ ${SITE[$d/install_cms]} == yes ]]; then
            secret_load "$d"
            if [[ ${SECRET[cms_state]:-none} != "done" ]]; then
                # Отдельно: сбой одного сайта не должен мешать остальным
                run_isolated cms_install "$d"
                if (( LAST_RC )); then CMS_FAILED+=" $d"; continue; fi
                CMS_CHANGED=yes
            fi
        fi
        cms_https_sync "$d"
    done
}

cms_https_sync() { # сертификат мог появиться уже после установки
    local d=$1
    cms_vars "$d"
    [[ ${SECRET[cms_state]:-} == done && ${SECRET[cms_scheme]:-} == http && $SCHEME == https && -s $PUB/${PROFILE[$P/config]:-.} ]] || return 0
    cms_https
    secret_set "$d" cms_scheme https
    say "$d: ${PROFILE[$P/label]} переведён на https"
}

cms_cron() { # задания установленных CMS -> текст
    local d f php
    for d in "${SITE_LIST[@]}"; do
        secret_load "$d"
        # Клон не должен рассылать письма и обрабатывать заказы, пока его не открыли
        [[ ${SECRET[cms_clone]:-} != yes || ${SITE[$d/locked]} == no ]] || continue
        php=/usr/bin/php${SITE[$d/php]}
        # Консольный PHP настройки пула не читает
        if [[ ${SITE[$d/mail]} != none ]]; then relay_cmd "$d"; php+=" -d sendmail_path='$REPLY'"; fi
        f=cms_cron_${PROFILE[${SITE[$d/profile]}/rules]:-}
        if [[ ${SITE[$d/enabled]} == yes && -s $PREFIX/var/www/$d/public/${PROFILE[${SITE[$d/profile]}/config]:-.} ]] && declare -F "$f" >/dev/null; then
            printf '*/5 * * * * %s %s >/dev/null 2>&1\n' "${SITE[$d/user]}" "$("$f" "$php" "/var/www/$d/public")"
        fi
    done
}

cms_reset() { # ws site reset: копия, затем пустой сайт
    local d=$1
    cms_vars "$d"
    [[ ${SECRET[cms_state]:-none} != none ]] || die "$d: CMS ставил не ws, очищать не буду"
    backup_create "$d" -before
    say "Копия: ${REPLY#"$PREFIX"}"
    cms_clean "$d"
    say "Сайт $d очищен."
}
