# shellcheck shell=bash
# Веб-почта Roundcube. Ставится вместе с почтовым сервером: ws mail setup.
#
# В public только два коротких файла. Программа - в private/roundcube, настройки и база SQLite
# (контакты, подписи, предпочтения) - в private/webmail: обновление программы их не касается.
profile roundcube label="Веб-почта Roundcube" runtime=php php_min=8.1 php=8.4 db= cli=yes rules=roundcube config=index.php \
    note="работает только с почтовым сервером ws"

# Картинки и стили Roundcube отдаёт сам: /static.php/skins/...
web_rules roundcube front='/static\.php/|/static.php?ws='
nginx_rules_roundcube() {
    put <<'CONF'
    location ~ ^/static\.php/ { rewrite ^/static\.php/(.*)$ /static.php?ws=$1 last; }
    location / { try_files $uri $uri/ =404; }
CONF
}

webmail_get() { # webmail_get КАТАЛОГ: скачать и распаковать программу; нужны cms_vars и CMS_TMP
    github_release roundcube/roundcubemail '1\.7\.\d+' 'roundcubemail-[\d.]+-complete\.tar\.gz'
    fetch "$REL_URL" "$CMS_TMP/roundcube.tar.gz" "$REL_SHA"
    rm -rf -- "${1:?}"
    run_cmd "каталог Roundcube" as_site mkdir -p "$1"
    run_cmd "распаковка Roundcube" as_site tar -xzf "$CMS_TMP/roundcube.tar.gz" -C "$1" --strip-components=1 --no-same-owner
    [[ -f $1/public_html/index.php && -f $1/bin/initdb.sh ]] || die "в архиве Roundcube нет нужных файлов: формат изменился"
    rm -rf -- "${1:?}/installer" "${1:?}/public_html/installer.php"
    webmail_driver | as_site tee "$1/plugins/password/drivers/ws.php" >/dev/null
    printf '<?php\nrequire __DIR__ . "/../../webmail/config.inc.php";\n' | as_site tee "$1/config/config.inc.php" >/dev/null
}

webmail_driver() { # смена пароля: драйвер из состава Roundcube рассчитан на старый Stalwart
    put <<'CONF'
<?php
// Создано ws: пароль ящика меняется через JMAP Stalwart
class rcube_ws_password
{
    public function save($curpass, $newpass, $username)
    {
        $set = ['update' => ['singleton' => ['currentSecret' => $curpass, 'secret' => $newpass]]];
        try {
            $r = password::get_http_client()->request('POST', rcmail::get_instance()->config->get('password_ws_url'), [
                'auth' => [$username, $curpass],
                'json' => ['using' => ['urn:ietf:params:jmap:core', 'urn:stalwart:jmap'], 'methodCalls' => [['x:AccountPassword/set', $set, '0']]],
                'http_errors' => false, 'timeout' => 20,
            ]);
            $d = json_decode((string) $r->getBody(), true)['methodResponses'][0][1] ?? [];
        } catch (Exception $e) {
            return PASSWORD_CONNECT_ERROR;
        }
        if (array_key_exists('singleton', $d['updated'] ?? [])) return PASSWORD_SUCCESS;
        $why = $d['notUpdated']['singleton'] ?? [];
        if (($why['type'] ?? '') === 'invalidProperties') return ['code' => PASSWORD_CONSTRAINT_VIOLATION, 'message' => (string) ($why['description'] ?? '')];
        return PASSWORD_ERROR;
    }
}
CONF
}

webmail_config() {
    put <<CONF
<?php
// Создано ws. Свои настройки: config.local.php рядом с этим файлом
\$config = [];
\$config['db_dsnw'] = 'sqlite:///' . __DIR__ . '/db.sqlite?mode=0600';
// Почтовый сервер на этой же машине: имя в сертификате с 127.0.0.1 не совпадает
\$ws_local = ['ssl' => ['verify_peer' => false, 'verify_peer_name' => false]];
\$config['imap_host'] = 'ssl://127.0.0.1:993';
\$config['smtp_host'] = 'ssl://127.0.0.1:465';
\$config['managesieve_host'] = 'tls://127.0.0.1:4190';
\$config['imap_conn_options'] = \$config['smtp_conn_options'] = \$config['managesieve_conn_options'] = \$ws_local;
\$config['des_key'] = '$1';
\$config['log_dir'] = dirname(__DIR__, 2) . '/logs/';
\$config['temp_dir'] = dirname(__DIR__, 2) . '/tmp/';
\$config['plugins'] = ['archive', 'zipdownload', 'markasjunk', 'managesieve', 'password'];
\$config['password_driver'] = 'ws';
\$config['password_ws_url'] = 'http://$MAIL_HTTP/jmap';
\$config['password_confirm_current'] = true;
\$config['password_minimum_length'] = 10;
\$config['drafts_mbox'] = 'Drafts';
\$config['sent_mbox'] = 'Sent Items';
\$config['junk_mbox'] = 'Junk Mail';
\$config['trash_mbox'] = 'Deleted Items';
\$config['identities_level'] = 0;
if (is_file(__DIR__ . '/config.local.php')) include __DIR__ . '/config.local.php';
CONF
}

cms_files_roundcube() {
    webmail_get "$ROOT/private/roundcube"
    say "Roundcube $REL_VER"
}
cms_setup_roundcube() {
    run_cmd "каталог настроек Roundcube" as_site install -d -m 700 "$ROOT/private/webmail"
    webmail_config "$(rand_hex 12)" | as_site tee "$ROOT/private/webmail/config.inc.php" >/dev/null
    run_cmd "права настроек Roundcube" as_site chmod 600 "$ROOT/private/webmail/config.inc.php"
    # Создаёт базу при первом обращении и дополняет её после обновления
    webmail_db "$ROOT/private/roundcube"
    [[ -s $ROOT/private/webmail/db.sqlite ]] || die "$D: Roundcube не создал базу, подробности: $LOG_DIR/deploy.log"
    # shellcheck disable=SC2016
    printf '<?php\nif (isset($_GET["ws"])) $_SERVER["PATH_INFO"] = "/" . $_GET["ws"];\nrequire dirname(__DIR__) . "/private/roundcube/public_html/static.php";\n' | as_site tee "$PUB/static.php" >/dev/null
    printf '<?php\nrequire dirname(__DIR__) . "/private/roundcube/public_html/index.php";\n' | as_site tee "$PUB/index.php" >/dev/null
}
cms_https_roundcube() { :; }   # адрес нигде не записан

webmail_db() { run_cmd "база Roundcube" site_php "$1/bin/updatedb.sh" "--dir=$1/SQL" --package=roundcube; }

webmail_update() {
    local d cur new old
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/profile]} == roundcube && ${SITE[$d/enabled]} == yes ]] || continue
        cms_vars "$d"
        [[ ${SECRET[cms_state]:-} == "done" ]] || continue
        cur=$(webmail_version "$ROOT/private/roundcube")
        CMS_TMP=$(mktemp -d); chmod 755 "$CMS_TMP"
        github_release roundcube/roundcubemail '1\.7\.\d+' 'roundcubemail-[\d.]+-complete\.tar\.gz'
        if [[ $cur == "$REL_VER" ]]; then say "Roundcube $cur, свежая"
        else
            new=$ROOT/private/.roundcube-new old=$ROOT/private/roundcube-old
            backup_create "$d" -before; say "Копия: ${REPLY#"$PREFIX"}"
            cms_vars "$d"
            webmail_get "$new"
            rm -rf -- "${old:?}"
            mv -T -- "$ROOT/private/roundcube" "$old"
            mv -T -- "$new" "$ROOT/private/roundcube"
            if ! try_cmd "база Roundcube" site_php "$ROOT/private/roundcube/bin/updatedb.sh" "--dir=$ROOT/private/roundcube/SQL" --package=roundcube; then
                rm -rf -- "${ROOT:?}/private/roundcube"; mv -T -- "$old" "$ROOT/private/roundcube"
                die "Roundcube $REL_VER не обновил базу, возвращена версия $cur"
            fi
            rm -rf -- "${old:?}"
            log_event "Roundcube обновлён: $cur -> $REL_VER"
            say "Roundcube обновлён: $cur -> $REL_VER"
        fi
        rm -rf -- "${CMS_TMP:?}"; CMS_TMP=""
    done
}
webmail_version() { sed -n "s/^define('RCMAIL_VERSION', '\([^']*\)').*/\1/p" "$1/program/include/iniset.php" 2>/dev/null || true; }
