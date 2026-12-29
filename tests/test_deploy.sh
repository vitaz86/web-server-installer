# shellcheck shell=bash
# Применение на поддельном сервере: файлы в $T/fs, системные команды - заглушки,
# которые пишут вызовы в $T/calls. Проверку конфигов и ответы даёт настоящий Nginx.

make_stubs() { # один раз на прогон; своё состояние каждый тест держит в $F
    local c
    stub() { printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\n%s\n' "$1" "$2" > "$STUBS/$1"; }
    for c in dpkg gpasswd chown chgrp logrotate; do stub $c 'exit 0'; done
    stub ufw '[[ $1 != --force ]] || shift
        case $1 in
            status) if [[ -n ${UFW:-} || -e $F/ufw.on ]]; then echo "Status: active"; seq 1 20000; else echo "Status: inactive"; fi ;;
            allow) [[ -n ${UFW_LOSE:-} ]] || echo "ufw allow $2" >> "$F/ufw.rules" ;;
            show) cat "$F/ufw.rules" 2>/dev/null ;;
            enable) [[ -z ${UFW_FAIL:-} ]] || { echo "ERROR: problem running"; exit 1; }; : > "$F/ufw.on" ;;
            disable) rm -f "$F/ufw.on" ;;
        esac'
    stub ss '[[ ! -e $F/active.mail || -n ${MAIL_DEAF:-} || "$*" != *"sport = :"@(25|465|587|993) ]] || echo "LISTEN 0 1 *:25 *:* users:((\"stalwart\",pid=1,fd=1))"; [[ "$*" != *-ltnp || -z ${SS_T:-} ]] || echo -e "$SS_T"; [[ "$*" != *-lunp || -z ${SS_U:-} ]] || echo -e "$SS_U"; [[ -z ${BUSY:-} ]] || echo "LISTEN 0 1 *:80 *:* users:((\"$BUSY\",pid=1,fd=1))"'
    stub ip 'echo "2: eth0 inet 203.0.113.5/24 scope global eth0"'
    stub dig '[[ $* != *" A" || " ${DNS:-} " != *" $4 "* ]] || echo "${DNS_IP:-203.0.113.5}"; [[ ! -f $F/dns ]] || sed -n "s|^$4 $5 ||p" "$F/dns"'
    stub install 'a=(); while (($#)); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
    stub useradd 'u=${!#}; while (($#)); do [[ $1 != --home-dir ]] || h=$2; shift; done; echo "$h" > "$F/users/$u"'
    stub groupadd ': > "$F/grp"'
    stub usermod 'case $1 in -aG) if [[ $3 == www-data || $3 == caddy ]]; then echo "$2" >> "$F/groups.$3"; else echo "$3" >> "$F/grp"; fi;; esac'
    stub gpasswd '[[ ! -f $F/grp ]] || sed -i "/^$2\$/d" "$F/grp"; [[ ! -f $F/groups.$2 ]] || sed -i "/^$3\$/d" "$F/groups.$2"'
    stub id '[[ $1 == -nG ]] && echo $2 $(cat "$F/groups.$2" 2>/dev/null) || exec /usr/bin/id "$@"'
    stub getent 'case $1 in passwd) [[ -f $F/users/$2 ]] || exit 2; echo "$2:x:1:1::$(cat "$F/users/$2"):/x";; group) [[ -f $F/grp ]] || exit 2; echo "$2:x:1:$(paste -sd, "$F/grp")";; esac'
    stub chpasswd 'cat >> "$F/chpasswd"'
    stub runuser 'shift 3; export HOME=/proc/nohome; exec "$@"'
    stub sshd '[[ $1 != -T || $# != 1 || -n ${SSH_NONE:-} ]] || printf "port %s\n" ${SSH_PORT:-22}; [[ $1 != -T ]] || { [[ -n ${SSH_NOINC:-} ]] || echo "forcecommand internal-sftp -u 0027 -d /public"; }'
    stub dpkg-query 'case $* in *Conffiles*) echo " /etc/nginx/sites-available/default $(md5sum < "$F/stock" | cut -d" " -f1)"
          for x in /etc/apache2/sites-available/000-default.conf /etc/caddy/Caddyfile; do echo " $x $(echo stock | md5sum | cut -d" " -f1)"; done;;
        *) shift 3; printf "%s\n" "$@" | grep -Fxf "$F/pkgs" | sed "s/$/ installed/"; exit 1;; esac'
    stub apt-get '[[ -z ${APT_FAIL:-} ]] || { echo "E: сломано"; exit 100; }
        [[ " $* " == *" install "* ]] || exit 0
        for p in "$@"; do [[ $p != -* && $p != install && $p != *::* && $p != DPkg* ]] || continue; echo "$p" >> "$F/pkgs"
          [[ $p =~ ^php(8\.[0-9])-fpm$ ]] && { mkdir -p "$F/etc/php/${BASH_REMATCH[1]}/fpm/pool.d"; echo "[www]" > "$F/etc/php/${BASH_REMATCH[1]}/fpm/pool.d/www.conf"; }
          case $p in caddy) mkdir -p "$F/etc/caddy"; echo stock > "$F/etc/caddy/Caddyfile";;
          apache2) mkdir -p "$F"/etc/apache2/{mods-enabled,sites-available,sites-enabled,conf-enabled}; printf "Listen 80\n<IfModule ssl_module>\n\tListen 443\n</IfModule>\n" > "$F/etc/apache2/ports.conf"
            echo stock > "$F/etc/apache2/sites-available/000-default.conf"; ln -s ../sites-available/000-default.conf "$F/etc/apache2/sites-enabled/";; esac; done; exit 0'
    stub fallocate 'truncate -s "$2" "$3"'
    stub mkswap '[[ -z ${SWAP_FAIL:-} ]]'
    stub swapoff '[[ -z ${SWAP_BUSY:-} ]] || { echo "Cannot allocate memory"; exit 1; }; sed -i "\\|^$1 |d" "$F/proc/swaps"'
    stub systemd-detect-virt '[[ "$*" == *--container* ]] && [[ -n ${CONTAINER:-} ]] || echo kvm; [[ "$*" != *--container* || -n ${CONTAINER:-} ]]'
    stub stat '[[ "$*" != "-f -c %T"* ]] || { echo "${FS:-ext2/ext3}"; exit; }; exec /usr/bin/stat "$@"'
    stub fail2ban-client '[[ -z ${F2B_FAIL:-} ]] || { echo "ERROR: jail"; exit 1; }'
    stub systemctl 's=${!#}; [[ $s != *.swap ]] || { [[ $1 != enable ]] || echo "$F/var/lib/ws/swapfile file 2097148 0 -2" >> "$F/proc/swaps"; exit 0; }; [[ $s != ws-app-* ]] || exec "$STUBS/app" "$1" "$s"; [[ $s != ws-mail* ]] || exec "$STUBS/mail" "$1"; case $1 in is-active) [[ -e $F/active.$s ]]; exit;; disable) rm -f "$F/active.$s"; [[ $s != nginx || ! -s $F/real/pid ]] || { kill "$(cat "$F/real/pid")"; while [[ -e $F/real/pid ]]; do sleep 0.05; done; }
          [[ ! -s $F/web.$s ]] || { kill -9 "$(cat "$F/web.$s")"; rm "$F/web.$s"; };; enable|reload|restart) : > "$F/active.$s"
          if [[ $s =~ ^php(.*)-fpm$ ]]; then rm -f "$F"/run/php/*-${BASH_REMATCH[1]}.sock; for x in $(sed -n "s|^listen = ||p" "$F/etc/php/${BASH_REMATCH[1]}/fpm/pool.d/"*.conf); do : > "$F$x"; done; fi
          [[ $s != nginx ]] || "$F/ngx" reload
          [[ $s != apache2 && $s != caddy || -s $F/web.$s ]] || { [[ -z ${WEB_FAIL:-} ]] || { rm "$F/active.$s"; exit 1; }
            for n in /proc/$$/fd/*; do n=${n##*/}; (( n < 3 || n == 255 )) || eval "exec $n>&-"; done
            python3 "$PWD/tests/acme_server.py" "$PORT" "$F/var/lib/ws/acme" </dev/null >/dev/null 2>&1 & echo $! > "$F/web.$s"; };; esac; exit 0'
    for c in 8.3 8.4 8.5; do stub php-fpm$c '[[ -z ${PHP_FAIL:-} ]]'; done
    stub a2enmod ': > "$F/etc/apache2/mods-enabled/${!#}.load"'
    stub apache2ctl '[[ -z ${WEB_BAD:-} ]] || { echo "AH00526: Syntax error"; exit 1; }'
    stub caddy 'case $1 in hash-password) read -r p; [[ -n $p ]] || exit 1; echo "\$2a\$14\$bcrypt.of.$(md5sum <<<"$p" | cut -c1-20)";; validate) [[ -z ${WEB_BAD:-} ]] || { echo "Error: adapting config"; exit 1; };; esac'
    stub psql 'a=(); while (($#)); do if [[ $1 == -h ]]; then shift 2; else a+=("$1"); shift; fi; done; set -- "${a[@]}"; exec /usr/bin/psql -h "$F/pg" -p 5432 -U postgres "$@"'
    stub pg_dump 'exec /usr/bin/pg_dump -h "$F/pg" -p 5432 -U postgres "$@"'
    stub userdel '[[ -z ${USERDEL_FAIL:-} ]] || exit 8; rm "$F/users/$1"'
    stub mariadb 'if [[ $1 == --defaults-file=* ]]; then  # загрузка выгрузки от имени сайта
            cat > "$F/import"; grep -q "^password=." "${1#*=}" || exit 1; [[ -z ${IMPORT_FAIL:-} || -e $F/failed ]] || { : > "$F/failed"; echo "ERROR 1064" >&2; exit 1; }
            sed -n "s/^-- tables //p" "$F/import" > "$F/db/${!#}"; sed -n "s/^-- row //p" "$F/import" > "$F/row.${!#}"; exit; fi
        q=$(cat); echo "$q" >> "$F/sql"; Q=$(printf "\47")
        arg() { local x=${q#*"$1"}; REPLY=${x%%"$2"*}; }
        there() { [[ -e $F/db/$1 ]] && echo 1 || echo 0; }
        case $q in
        *information_schema.tables*) arg "table_schema=$Q" "$Q"; n=$(cat "$F/db/$REPLY"); [[ $q != *table_name=* || -z $n ]] || n=1; echo "${n:-0}";;
        *modx_users*) arg "\`" "\`"; [[ $(cat "$F/db/$REPLY") == 60 ]] && echo 1 || echo 0;;
        *DROP\ USER*) arg "\`" "\`"; rm -f "$F/db/$REPLY" "$F/db/u.$REPLY";;
        *DROP\ DATABASE*) arg "\`" "\`"; : > "$F/db/$REPLY";;
        *information_schema*) arg "schema_name=$Q" "$Q"; there "$REPLY";;
        *mysql.user*) arg "user=$Q" "$Q"; there "u.$REPLY";;
        *bind_address*) echo 127.0.0.1;; "SELECT 1;") echo 1;;
        *"CREATE DATABASE"*) arg "\`" "\`"; : >> "$F/db/$REPLY"; [[ $q != *"CREATE USER"* ]] || { arg "USER $Q" "$Q"; : > "$F/db/u.$REPLY"; };; esac'
    stub certbot '[[ -z ${CERT_FAIL:-} ]] || { echo "Challenge failed"; exit 1; }
        [[ $1 != delete ]] || { rm -r "$F/etc/letsencrypt/live/${!#}"; exit; }; [[ " $* " != *" --dry-run "* ]] || exit 0; san=""; while (($#)); do case $1 in --cert-name) n=$2;; -d) san+="${san:+,}DNS:$2";; esac; shift; done
        mkdir -p "$F/etc/letsencrypt/live/$n"; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 60 -subj /CN=x -addext "subjectAltName=$san" -keyout "$F/etc/letsencrypt/live/$n/privkey.pem" -out "$F/etc/letsencrypt/live/$n/fullchain.pem" 2>/dev/null'
    # Приложение Node.js: запускает то, что написано в файле службы
    cat > "$STUBS/app" <<'N'
#!/bin/bash
u=$F/etc/systemd/system/$2 pid=$F/web.$2
halt() { [[ ! -s $pid ]] || { kill -9 "$(cat "$pid")" 2>/dev/null; rm "$pid"; }; }
case $1 in
    is-active) [[ -s $pid ]] && kill -0 "$(cat "$pid")" 2>/dev/null; exit ;;
    stop|disable) halt ;;
    restart) halt; [[ -f $u && -z ${APP_FAIL:-} ]] || exit 5
        [[ -e $F$(sed -n 's/^ConditionPathExists=//p' "$u") ]] || exit 0
        for n in /proc/$$/fd/*; do n=${n##*/}; (( n < 3 || n == 255 )) || eval "exec $n>&-"; done
        set -a; for e in $(sed -n 's/^Environment=//p' "$u"); do eval "$e"; done
        d=${2#ws-app-}; for e in $(sed -n 's/^EnvironmentFile=-//p' "$u"); do [[ ! -f $F$e ]] || source "$F$e"; done; set +a
        cd "$F$(sed -n 's/^WorkingDirectory=//p' "$u")"; c=$(sed -n 's/^ExecStart=//p' "$u")
        PATH=/usr/bin:/bin $F$c </dev/null >"$F/app.log" 2>&1 & echo $! > "$pid" ;;
esac
N
    # Почтовый сервер: что systemd сделал бы со службой ws-mail
    cat > "$STUBS/mail" <<'N'
#!/bin/bash
b=$F/opt/stalwart/current/stalwart
case $1 in
    is-active) [[ -e $F/active.mail ]]; exit ;;
    stop|disable) rm -f "$F/active.mail" "$F/mail.mode" ;;
    start|restart) rm -f "$F/active.mail" "$F/mail.mode"
        [[ -x $b && -s $F/etc/stalwart/config.json && -s $F/etc/stalwart/tls/mail.key && -d $F/var/lib/stalwart && -f $F/etc/systemd/system/ws-mail.service ]] || exit 1
        [[ " ${MAIL_BROKEN:-} " != *" $(readlink "$F/opt/stalwart/current") "* ]] || exit 1
        [[ ! -f $F/run/ws-mail.env ]] || { [[ $(stat -c %a "$F/run/ws-mail.env") == 600 ]] || exit 1; printf %s "$(sed -n 's/^STALWART_RECOVERY_ADMIN=//p' "$F/run/ws-mail.env")" > "$F/mail.mode"; }
        : > "$F/active.mail" ;;
esac
exit 0
N
    # Настоящий Nginx: копия конфигов с путями в $F и портами $PORT и $PORT+1
    cat > "$STUBS/ngx" <<'N'
#!/bin/bash
R=$F/real; rm -rf "$R/c"; mkdir -p "$R/c/conf.d" "$R/c/snippets"
cp /etc/nginx/fastcgi_params /etc/nginx/fastcgi.conf /etc/nginx/mime.types "$R/c/"; cp /etc/nginx/snippets/fastcgi-php.conf "$R/c/snippets/"
for f in "$F"/etc/nginx/conf.d/*.conf "$F"/etc/nginx/sites-enabled/*; do [ -f "$f" ] || continue
  sed -E "s#listen( \[::\]:| )80( |;)#listen\1$PORT\2#; s#listen( \[::\]:| )443( |;)#listen\1$((PORT+1))\2#; s#(root|include|access_log|error_log|auth_basic_user_file|ssl_certificate|ssl_certificate_key) /#\1 $F/#; s#unix:/#unix:$F/#; s#listen ([0-9])#listen 127.0.0.1:\1#; s#^( *)include snippets#\1include $R/c/snippets#" "$f" > "$R/c/conf.d/${f##*/}.conf"; done
cat > "$R/c/nginx.conf" <<C
pid $R/pid; error_log $R/err; worker_processes 1; events {}
http { include $R/c/mime.types; access_log off; client_body_temp_path $R/b; proxy_temp_path $R/p; fastcgi_temp_path $R/f; uwsgi_temp_path $R/u; scgi_temp_path $R/s; include $R/c/conf.d/*.conf; }
C
if [ "$1" = test ]; then exec /usr/sbin/nginx -p "$R/" -t -c "$R/c/nginx.conf"; fi
if [ -s "$R/pid" ] && kill -0 "$(cat "$R/pid")" 2>/dev/null; then kill -HUP "$(cat "$R/pid")"; else
  # Настоящий сервер запускает systemd; здесь он не должен унаследовать вывод и блокировку ws
  for n in /proc/$$/fd/*; do n=${n##*/}; (( n < 3 || n == 255 )) || eval "exec $n>&-"; done
  /usr/sbin/nginx -p "$R/" -c "$R/c/nginx.conf" </dev/null >/dev/null 2>&1
fi
N
    stub nginx '[[ $1 != -v ]] || { echo "nginx version: nginx/${NGX_VER:-1.24.0} (Ubuntu)" >&2; exit; }; [[ -z ${NGX_FAIL:-} ]] || { echo "emerg: сломано" >&2; exit 1; }; exec "$F/ngx" test'
    stub curl 'a=(); for x in "$@"; do [[ $x =~ ^([^/]*):80:(.*)$ ]] && x=${BASH_REMATCH[1]}:$PORT:127.0.0.1; [[ $x == http://* && ! $x =~ ^http://[^/]*:[0-9]+/ ]] && x=$(sed -E "s#^http://([^/]*)/#http://\1:$PORT/#" <<<"$x"); a+=("$x"); done
        [[ "$*" != *packages.sury.org* && "$*" != *cloudsmith* ]] || { for ((i=1;i<=$#;i++)); do [[ ${!i} != -o ]] || { j=$((i+1)); echo key > "${!j}"; }; done; exit 0; }
        [[ "$*" != *127.0.0.1:8480/* ]] || { [[ -e $F/active.mail ]]; exit; }
        [[ "$*" != *nodejs.org*SHASUMS* ]] || { cat "$STUBS/fx/SHASUMS${NODE_NEW:-}"; exit; }
        if [[ "$*" == *github.com* || "$*" == *modx.com* || "$*" == *drupal.org* || "$*" == *prestashop-project.org* || "$*" == *nodejs.org* ]]; then
            for ((i=1;i<=$#;i++)); do [[ ${!i} != -o ]] || { j=$((i+1)); o=${!j}; }; [[ ${!i} != https://* ]] || u=${!i}; done
            f=${u##*/}; [[ $u != *api.github.com* ]] || { f=${u#*repos/}; f=${f//\//_}; f=${f%%\?*}; }
            [[ -n ${o:-} ]] || { cat "$STUBS/fx/$f" || exit 22; exit 0; }
            cp "$STUBS/fx/$f" "$o" || exit 22; [[ -z ${BADSHA:-} || $f != *.zip ]] || echo x >> "$o"; exit 0
        fi
        exec /usr/bin/curl "${a[@]}"'
    stub unzip 'python3 -m zipfile -e "$2" "$4"'
    stub mariadb-dump 'n=${!#}; printf "/*M!999999\\\\- enable the sandbox mode */ \n/*!50017 DEFINER=\`root\`@\`localhost\`*/\n-- tables %s\n-- row %s\n" "$(cat "$F/db/$n")" "$(cat "$F/row.$n" 2>/dev/null)"; [[ -n ${DUMP_CUT:-} ]] || echo "-- Dump completed on 2026-12-29"'
    sed 's/echo "mariadb /echo "mysql /' "$STUBS/mariadb" > "$STUBS/mysql"; sed 's/echo "mariadb-dump /echo "mysqldump /' "$STUBS/mariadb-dump" > "$STUBS/mysqldump"
    for c in 8.3 8.4 8.5; do stub php$c 'exec /usr/bin/php "$@"'; done
    chmod +x "$STUBS"/*
    python3 tests/make_fixtures.py "$STUBS/fx"
}

server() { # server [ID ВЕРСИЯ КОДОВОЕ_ИМЯ]
    export F=$T/fs CALLS=$T/calls PORT=$((20000 + (RANDOM * 2 + $$ + BASHPID) % 40000)) WS_RETRY_WAIT=0
    mkdir -p "$F"/{etc/nginx/{conf.d,sites-enabled,sites-available,snippets},etc/ssh/sshd_config.d,run/{systemd/system,php},proc/net,var/{log/nginx,www},db,users} "$T/bin" "$T/lim"
    printf 'ID=%s\nVERSION_ID="%s"\nVERSION_CODENAME=%s\nPRETTY_NAME="%s %s"\n' "${1:-ubuntu}" "${2:-26.04}" "${3:-resolute}" "${1:-ubuntu}" "${2:-26.04}" > "$F/etc/os-release"
    printf 'MemTotal: 4096000 kB\nSwapTotal: 0 kB\n' > "$F/proc/meminfo"
    echo "Filename Type Size Used Priority" > "$F/proc/swaps"
    : > "$CALLS"; : > "$F/pkgs"
    ln -s "$STUBS/ngx" "$F/ngx"
    export PATH=$T/bin:$STUBS:$PATH WS_FSROOT=$F WS_SYSROOT=$F
    trap stop_all EXIT
}
stop_all() { local p; for p in "$F"/real/pid "$F"/web.*; do [[ ! -s $p ]] || kill "$(cat "$p")" 2>/dev/null; done; [[ ! -s $F/pg/data/postmaster.pid ]] || kill -INT "$(head -1 "$F/pg/data/postmaster.pid")"; }
sv() { OUT=$(bash "$WS" "$@" 2>&1 </dev/null); RC=$?; }
sok() { sv "$@"; (( RC == 0 )) || fail "ожидался успех: ws $*"$'\n'"$OUT"; [[ $OUT != *непредвиденный* ]] || fail "$OUT"; }
sno() { sv "$@"; (( RC != 0 )) || fail "ожидался отказ: ws $*"$'\n'"$OUT"; [[ $OUT != *непредвиденный* ]] || fail "$OUT"; }
sadd() { local d=$1 p=$2; shift 2; sok --yes site add "$d" --profile "$p" "$@"; }
secret() { sed -n "s/^$2 = //p" "$F/etc/ws/secrets/$1"; }
code() { /usr/bin/curl -s -o "$T/body" -w '%{http_code}' --resolve "$1:$PORT:127.0.0.1" "${@:3}" "http://$1:$PORT$2"; }
want() { local c; c=$(code "$2" "$3" "${@:4}"); [[ $c == "$1" ]] || fail "$2$3: ожидался $1, получен $c"; }
https() { local c; c=$(/usr/bin/curl -sk -o /dev/null -w '%{http_code}' --resolve "$2:$((PORT+1)):127.0.0.1" "${@:3}" "https://$2:$((PORT+1))/"); [[ $c == "$1" ]] || fail "https $2: ожидался $1, получен $c"; }
fsnap() { (cd "$F" && find etc var/lib var/www -type f ! -name '*.log' -printf '%p %m %T@\n' | sort); }

t_d_example() { # пример из задания целиком
    server ubuntu 24.04 noble; export DNS="site1.ru www.site1.ru site2.ru"
    printf '[server]\nweb=nginx\n[site site1.ru]\nprofile=joomla\ndb=mariadb\nssl=yes\nsftp=yes\n[site site2.ru]\nprofile=modx\nphp=8.5\ndb=mariadb\nssl=yes\n' > "$T/c"
    sok --yes apply "$T/c"; has "packages.sury.org"; has "Сертификат получен"; has "www.site2.ru: нет записи A"
    has "Готово"; [[ ! -e $F/var/lib/ws/pending ]] || fail "осталась отметка"
    want 301 site1.ru /; https 401 site1.ru; https 200 site1.ru -u "ws:$(secret site1.ru http_password)"; https 401 site2.ru
    grep -q 'GRANT ALL PRIVILEGES ON `ws\\_site1\\_ru`.\*' "$F/sql" || fail "GRANT без экранирования"
    grep -q '^listen = /run/php/ws_site2_ru-8.5.sock' "$F/etc/php/8.5/fpm/pool.d/ws_site2_ru.conf" || fail "нет пула"
    [[ $(cat "$F/chpasswd") == "ws_site1_ru:$(secret site1.ru sftp_password)" ]] || fail "пароль SFTP"
    [[ -d $F/var/www/site1.ru/public && -x $F/usr/local/sbin/ws ]] || fail "нет каталогов"
    # Пароли не должны попадать в аргументы команд и журналы
    local p; for p in $(secret site1.ru db_password) $(secret site1.ru sftp_password) $(secret site1.ru http_password); do
        ! grep -rqs -- "$p" "$CALLS" "$F/var/log/ws" || fail "пароль в журнале или аргументах"; done
}
t_d_repeat_changes_nothing() {
    server; printf '[site a.ru]\nprofile=joomla\ndb=mariadb\nssl=yes\nsftp=yes\nwww=no\n' > "$T/c"; export DNS=a.ru
    sok --yes apply "$T/c"
    local s; s=$(fsnap)
    sok --yes apply "$T/c"; has "Изменений нет"
    sleep 1; : > "$CALLS"; sok --yes deploy; [[ $s == "$(fsnap)" ]] || fail "повтор изменил файлы: $(diff <(echo "$s") <(fsnap))"
    ! grep -Eq '^(apt-get|useradd|systemctl (reload|restart|enable)|certbot)' "$CALLS" || fail "лишние действия: $(cat "$CALLS")"
}
t_d_isolation_files() {
    server; sadd a.ru php --db mariadb
    [[ $(stat -c %a "$F/etc/ws/secrets/a.ru") == 600 && $(stat -c %a "$F/etc/ws/secrets") == 700 ]] || fail "права паролей"
    [[ $(stat -c %a "$F/var/www/a.ru") == 755 && $(stat -c %a "$F/var/www/a.ru/public") == 750 && $(stat -c %a "$F/var/www/a.ru/tmp") == 700 ]] || fail "права каталогов"
    grep -q "chown -R ws_a_ru:ws_a_ru" "$CALLS" || fail "владелец"
}
t_d_locked_open() {
    server; sadd a.ru joomla; local pub=$F/var/www/a.ru/public pass; pass=$(secret a.ru http_password)
    want 401 a.ru /; want 200 a.ru / -u "ws:$pass"; want 401 a.ru / -u ws:bad
    mkdir "$pub/installation"; sno --yes site open a.ru; has "удалите каталог установщика"; rmdir "$pub/installation"
    sno site open a.ru; has "--yes"; echo x > "$pub/configuration.php"
    sok --yes site open a.ru; want 200 a.ru /; [[ ! -e $F/etc/nginx/ws/a.ru.htpasswd ]] || fail "лишний файл"
    sok --yes site close a.ru; want 401 a.ru /; want 200 a.ru / -u "ws:$pass"
    sok site access a.ru; has "$pass"
}
rules() { # rules ПРОФИЛЬ: сайт с настоящим FastCGI-эхом вместо PHP
    server; sadd a.ru "$1"; sok --yes site open a.ru; P=$F/var/www/a.ru/public; rm -f "$P/index.html"
    local s=$F/run/php/ws_a_ru-${2:-8.4}.sock; rm -f "$s"
    python3 tests/fcgi_echo.py "$s" & FP=$!
    trap 'kill $FP $(cat "$F/real/pid") 2>/dev/null' EXIT
    for _ in {1..50}; do [[ ! -S $s ]] || break; sleep 0.1; done; chmod 666 "$s"
}
f() { mkdir -p "$P/$(dirname "$1")"; echo "file $1" > "$P/$1"; }
php_got() { want 200 a.ru "$1"; [[ $(cat "$T/body") == "$2" ]] || fail "$1: ожидалось «$2», получено «$(cat "$T/body")»"; }
common_denied() { f .env; f .git/config; f dump.sql; local x; for x in /.env /.git/config /dump.sql; do want 403 a.ru $x; done; }
t_d_rules_joomla() {
    rules joomla; f index.php; f api/index.php; f administrator/index.php; f images/x.php; f media/a.css; common_denied
    php_got "/about/us?x=1" "/index.php|x=1|/about/us?x=1"; php_got "/api/v1/a" "/api/index.php||/api/v1/a"
    php_got /administrator/ "/administrator/index.php||/administrator/"; want 403 a.ru /images/x.php; want 200 a.ru /media/a.css -D "$T/h"; grep -qi '^cache-control: max-age=2592000' "$T/h" || fail "нет кеша"
    want 404 a.ru /nofile.php; want 403 a.ru /media/a.css/x.php
}
t_d_rules_wordpress() { rules wordpress; f index.php; f wp-content/uploads/x.php; common_denied; php_got "/2026/post/?p=1" "/index.php|p=1|/2026/post/?p=1"; want 403 a.ru /wp-content/uploads/x.php; }
t_d_rules_modx() { rules modx; f index.php; f core/config/config.inc.php; f assets/components/x/connector.php; f assets/images/x.php; common_denied
    php_got "/news/item.html?p=2" "/index.php|q=news/item.html&p=2|/news/item.html?p=2"; want 403 a.ru /core/config/config.inc.php; want 403 a.ru /assets/images/x.php
    php_got /assets/components/x/connector.php "/assets/components/x/connector.php||/assets/components/x/connector.php"; }
t_d_rules_opencart() { rules opencart; f index.php; f admin/index.php; f system/config/a.php; f robots.txt; f a.twig; common_denied
    php_got "/en-gb/product/mac?sort=1" "/index.php|_route_=en-gb/product/mac&sort=1|/en-gb/product/mac?sort=1"; php_got /admin/ "/admin/index.php||/admin/"
    want 403 a.ru /system/config/a.php; want 403 a.ru /a.twig; want 200 a.ru /robots.txt; }
t_d_rules_drupal() { rules drupal 8.5; f index.php; f update.php; f core/install.php; f core/lib/x.php; f vendor/a.css; f sites/default/files/x.php; f sites/default/services.yml; f core/a.css; common_denied
    php_got "/node/1?x=1" "/index.php|x=1|/node/1?x=1"; php_got "/update.php/selection" "/update.php||/update.php/selection"; php_got /core/install.php "/core/install.php||/core/install.php"
    local x; for x in /core/lib/x.php /vendor/a.css /sites/default/files/x.php /sites/default/services.yml; do want 403 a.ru $x; done; want 200 a.ru /core/a.css; php_got / "/index.php||/"; }
t_d_rules_prestashop() { rules prestashop; f index.php; f webservice/dispatcher.php; f admin123abc/index.php; f admin123abc/themes/a.css; f app/config/parameters.php; f img/x.php; f img/p/1/2/12-home_default.jpg; f img/c/3-small.webp; f modules/a/ajax.php; f modules/a/vendor/x.php; common_denied
    php_got "/12-tee.html?a=1" "/index.php|a=1|/12-tee.html?a=1"; php_got "/api/products/3" "/webservice/dispatcher.php|url=products/3|/api/products/3"; php_got "/admin123abc/sell/orders?t=1" "/admin123abc/index.php|t=1|/admin123abc/sell/orders?t=1"
    php_got /admin123abc/ "/admin123abc/index.php||/admin123abc/"; php_got "/admin123abc/index.php/sell" "/admin123abc/index.php||/admin123abc/index.php/sell"; php_got /modules/a/ajax.php "/modules/a/ajax.php||/modules/a/ajax.php"; php_got /administration/x "/index.php||/administration/x"
    want 200 a.ru /12-home_default/tee.jpg; [[ $(cat "$T/body") == "file img/p/1/2/12-home_default.jpg" ]] || fail "картинка"; want 200 a.ru /c/3-small/cat.webp; want 200 a.ru /admin123abc/themes/a.css
    local x; for x in /app/config/parameters.php /img/x.php /modules/a/vendor/x.php; do want 403 a.ru $x; done; grep -q 'memory_limit\] = 512M' "$F/etc/php/8.4/fpm/pool.d/ws_a_ru.conf" || fail память; }
t_d_static() { server; sadd a.ru static; want 200 a.ru /; echo x > "$F/var/www/a.ru/public/x.php"; want 403 a.ru /x.php; want 404 a.ru /none; want 404 unknown.ru /; }
t_d_php_switch() {
    server; sadd a.ru php --php 8.4; sok --yes site set a.ru --php 8.5
    [[ ! -e $F/etc/php/8.4/fpm/pool.d/ws_a_ru.conf && -e $F/etc/php/8.5/fpm/pool.d/ws_a_ru.conf ]] || fail "пулы"
    grep -q 'ws_a_ru-8.5.sock' "$F/etc/nginx/conf.d/ws-site-a.ru.conf" || fail "nginx"
    rm "$F/etc/php/8.5/fpm/pool.d/www.conf"; sok --yes site remove a.ru; grep -q 'systemctl disable --now php8.5-fpm' "$CALLS" || fail "служба без пулов не отключена"
    [[ -d $F/var/www/a.ru/public ]] || fail "файлы сайта удалены"
}
t_d_nginx_failure() { # сломанный конфиг: файлы и службы возвращаются, повтор доводит до конца
    server; sadd a.ru php; local s; s=$(cat "$F"/etc/nginx/conf.d/* "$F"/etc/php/8.4/fpm/pool.d/*)
    NGX_FAIL=1 sno --yes site add b.ru --profile php; has "Nginx не принял"
    [[ $s == "$(cat "$F"/etc/nginx/conf.d/* "$F"/etc/php/8.4/fpm/pool.d/*)" ]] || fail "нет отката"; want 401 a.ru /
    sok site list; has "ws deploy"; sok --yes deploy; want 401 b.ru /; sok site list; hasnt "не завершилось"
}
t_d_rollback() {
    server; sadd a.ru php; sadd b.ru static; want 200 b.ru /; sok --yes rollback; want 404 b.ru /; want 401 a.ru /
    sok --yes rollback; want 200 b.ru /
}
t_d_pending_and_apt() {
    server; APT_FAIL=1 sno --yes site add a.ru --profile php; has "обновить список пакетов"
    printf '[site a.ru]\nprofile=php\n' > "$T/c"; sok --yes apply "$T/c"; has "Продолжаю"; want 401 a.ru /
}
t_d_php_failure() { server; sadd a.ru php; PHP_FAIL=1 sno --yes site add b.ru --profile php; [[ ! -e $F/etc/php/8.4/fpm/pool.d/ws_b_ru.conf ]] || fail "нет отката"; want 401 a.ru /; }
t_d_ssl_not_ready() {
    server; sadd a.ru static --ssl; has "нет записи A"; want 200 a.ru /
    /usr/bin/curl -sk --resolve "a.ru:$((PORT+1)):127.0.0.1" "https://a.ru:$((PORT+1))/" | grep -q a.ru || fail "нет HTTPS"
    ! grep -q ^certbot "$CALLS" || fail "лишний запрос"
    DNS=a.ru CERT_FAIL=1 sno --yes ssl issue a.ru; has "пробный выпуск не прошёл"; want 200 a.ru /
    DNS="a.ru www.a.ru" sok --yes ssl issue a.ru; has "Сертификат получен"; want 301 a.ru /
    [[ $(grep -c '^certbot.*dry-run' "$CALLS") == 2 ]] || fail "нет пробного выпуска"
}
t_d_ssl_nat_and_foreign_ip() { # адрес не свой: решает, дошёл ли запрос до нас
    server; export DNS="a.ru www.a.ru" DNS_IP=198.51.100.7; sadd a.ru static --ssl; has "Сертификат получен"
    printf '#!/bin/bash\n[[ $* != *198.51.100.7* ]] || exit 7\nexec "$F/curl.real" "$@"\n' > "$T/x"; cp "$STUBS/curl" "$F/curl.real"; mv "$T/x" "$T/bin/curl"; chmod +x "$T/bin/curl"
    DNS="b.ru" sok --yes site add b.ru --profile static --ssl; has "198.51.100.7 ведёт не на этот сервер"
}
t_d_foreign() { # чужое не трогаем
    server; mkdir -p "$F/var/www/a.ru"; sno --yes site add a.ru --profile php; has "создан не через ws"; [[ ! -e $F/etc/ws/server.conf ]] || fail "записано"
    BUSY=apache2 sno --yes site add b.ru --profile php; has "порт 80 занят: apache2"
    : > "$F/db/shop"; sno --yes site add c.ru --profile php --db mariadb --db-name shop; has "уже есть и создана не для этого"
    ! grep -q 'GRANT.*shop' "$F/sql" || fail "выдан доступ к чужой базе"
}
t_d_foreign_vhost() {
    server; printf 'server { listen 80; server_name a.ru; }\n' > "$F/etc/nginx/conf.d/mine.conf"
    sno --yes site add a.ru --profile static; has "уже описан"; [[ ! -e $F/etc/nginx/conf.d/ws-site-a.ru.conf ]] || fail "нет отката"
}
t_d_stock_default() {
    server; echo 'server { listen 80 default_server; server_name _; }' > "$F/etc/nginx/sites-available/default"; cp "$F/etc/nginx/sites-available/default" "$F/stock"
    ln -s "$F/etc/nginx/sites-available/default" "$F/etc/nginx/sites-enabled/default"
    NGX_FAIL=1 sno --yes site add a.ru --profile static; [[ -L $F/etc/nginx/sites-enabled/default ]] || fail "ссылка не возвращена"
    sok --yes deploy; [[ ! -e $F/etc/nginx/sites-enabled/default ]] || fail "осталась"
}
t_d_custom_default_kept() {
    server; echo 'server { listen 80 default_server; server_name _; return 418; }' > "$F/etc/nginx/sites-available/default"; echo другой > "$F/stock"
    ln -s "$F/etc/nginx/sites-available/default" "$F/etc/nginx/sites-enabled/default"
    sadd a.ru static; want 418 zzz.ru /; want 200 a.ru /
}
t_d_manual_edit() {
    server; sadd a.ru static; echo '# моё' >> "$F/etc/nginx/conf.d/ws-site-a.ru.conf"
    sok --yes site set a.ru --no-www; has "изменён вручную"; grep -rq '# моё' "$F/var/backups/ws/manual" || fail "нет копии"
    mkdir -p "$F/etc/ws/custom"; echo 'location = /hi { return 299; }' > "$F/etc/ws/custom/a.ru.nginx.conf"; sok --yes site set a.ru --www; want 299 a.ru /hi
}
t_d_not_ready_yet() {
    server ubuntu 24.04 noble; sno --yes site add a.ru --profile drupal --db postgresql; has "требует PostgreSQL от 18"; WS_ARCH=riscv64 sno --yes server set --node 24; has "нет официальной сборки"
    [[ ! -e $F/etc/ws/server.conf ]] || fail "записано"
}
t_d_dry_run() {
    server; sok --dry-run site add a.ru --profile joomla --db mariadb --ssl; has "mariadb-server"; has "+ /etc/nginx/conf.d/ws-site-a.ru.conf"
    [[ ! -e $F/etc/ws && ! -e $F/var/lib/ws ]] || fail "что-то записано"; ! grep -Eq '^(apt-get|useradd|systemctl (enable|reload))' "$CALLS" || fail "действия"
}
t_d_sftp() {
    server; sadd a.ru static --sftp; local p; p=$(secret a.ru sftp_password); grep -q 'ChrootDirectory %h' "$F/etc/ssh/sshd_config.d/50-ws-sftp.conf" || fail conf
    sok --yes sftp password a.ru; [[ $(secret a.ru sftp_password) != "$p" ]] || fail "не сменился"
    sok --yes site set a.ru --no-sftp; [[ ! -s $F/grp && ! -e $F/etc/ssh/sshd_config.d/50-ws-sftp.conf ]] || fail "не отключён"; grep -q 'usermod -L ws_a_ru' "$CALLS" || fail "пароль жив"
    SSH_NOINC=1 sok --yes site add b.ru --profile static --sftp; has "SFTP отключён"; [[ ! -s $F/grp ]] || fail "оставлен без ограничений"
}
t_d_db_password() {
    server; sadd a.ru php --db mariadb; local p; p=$(secret a.ru db_password); sadd b.ru static; [[ $p == "$(secret a.ru db_password)" ]] || fail "пароль сменился сам"
    rm "$F/etc/ws/secrets/a.ru"; sok --yes deploy; has "пароль базы неизвестен"; ! grep -q 'ALTER USER' "$F/sql" || fail "пароль сброшен"
    sok --yes db password a.ru; grep -q "ALTER USER.*$(secret a.ru db_password)" "$F/sql" || fail "не сменился"
}
t_d_disable_enable() { server; sadd a.ru static; sok --yes site disable a.ru; want 404 a.ru /; sok --yes site enable a.ru; want 200 a.ru /; }
t_d_http2_syntax() { server; DNS="a.ru www.a.ru" sadd a.ru static --ssl; grep -q 'listen 443 ssl http2;' "$F/etc/nginx/conf.d/ws-site-a.ru.conf" || fail old
    NGX_VER=1.28.3 sok --dry-run deploy; has "~ /etc/nginx/conf.d/ws-site-a.ru.conf"; }
t_d_debian_native() { server debian 13 trixie; sadd a.ru php --php 8.4; hasnt sury; [[ ! -e $F/etc/apt/apt.conf.d/52ws-sury ]] || fail лишнее; sadd b.ru php --php 8.3; grep -q 'Suites: trixie' "$F/etc/apt/sources.list.d/ws-sury-php.sources" || fail sury; }
t_d_old_state() { # настройки, сохранённые версией 0.1
    server; mkdir -p "$F/etc/ws/sites"; printf '[server]\nweb = nginx\ndb = none\nphp = 8.4\nnode = none\nemail = none\n' > "$F/etc/ws/server.conf"
    printf '[site a.ru]\nprofile = php\nuser = ws_a_ru\nphp = 8.4\nnode = none\ndb = none\ndb_name = none\nwww = yes\nssl = no\ninstall_cms = no\nenabled = yes\n' > "$F/etc/ws/sites/a.ru.conf"
    sok --yes deploy; want 401 a.ru /
}
t_d_real_tools() { # настоящие certbot и logrotate понимают то, что им передаёт ws
    [[ -x /usr/bin/certbot && -x /usr/sbin/logrotate ]] || { echo "нет certbot или logrotate"; return 0; }
    server; export DNS="a.ru www.a.ru"; sadd a.ru php --ssl
    sed "s/su ws_a_ru ws_a_ru/su nobody nogroup/" "$F/etc/logrotate.d/ws" > "$T/rot"
    local o; o=$(/usr/sbin/logrotate -d -s "$T/lr" "$T/rot" 2>&1) || true; [[ $o != *error:* && $o == *"/var/www/a.ru/logs/*.log"* ]] || fail "$o"
    # Сервер ACME недоступен намеренно: ошибка соединения значит, что параметры приняты
    local a; read -ra a < <(sed -n 's/^certbot //p' "$CALLS" | grep -v dry-run | tail -1)
    a=("${a[@]/#\/var\/lib\/ws/$F/var/lib/ws}")
    o=$(/usr/bin/certbot "${a[@]}" --server https://127.0.0.1:1/dir --config-dir "$T/cb" --work-dir "$T/cb" --logs-dir "$T/cb" 2>&1) && fail "ожидалась ошибка соединения"
    [[ $o == *onnection* && $o != *unrecognized* ]] || fail "$o"
}
