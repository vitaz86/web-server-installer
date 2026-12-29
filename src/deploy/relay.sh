# shellcheck shell=bash
# Письма, которые сайты отправляют функцией mail() в PHP: через внешний SMTP или ящик на этом сервере.
#
# Параметры лежат в /etc/ws/secrets/<домен>, копия для msmtp - в /etc/ws-mail/<домен>.conf.
# Её читает пользователь сайта: взломанный сайт узнает пароль только своего ящика.

RELAY_CMD=/usr/local/lib/ws/ws-sendmail

relay_cmd() { # что PHP запускает для отправки -> REPLY
    secret_load "$1"
    REPLY="$RELAY_CMD $1 ${SECRET[mail_limit]:-100}"
}

relay_script() {
    put <<'CONF'
#!/bin/sh
# Создано ws: письма PHP уходят через SMTP. ws-sendmail ДОМЕН ПИСЕМ_В_ЧАС
d=$1 limit=$2 dir=/var/www/$1
n=$dir/tmp/.ws-mail-$(date +%Y%m%d%H)
umask 077
exec 9>>"$n" || exit 75
flock -w 10 9 || exit 75
if [ "$(stat -c %s "$n")" -ge "$limit" ]; then
    echo "$(date '+%b %d %H:%M:%S') ws: больше $limit писем за час, письмо не отправлено" >> "$dir/logs/mail.log"
    exit 75
fi
printf . >&9
exec 9>&-
find "$dir/tmp" -maxdepth 1 -name '.ws-mail-*' ! -name "${n##*/}" -delete
exec /usr/bin/msmtp -C "/etc/ws-mail/$d.conf" -a default -t
CONF
}

relay_text() { # вызывать после secret_load
    local d=$1 port=${SECRET[mail_port]} start=on check=on
    [[ $port != 465 ]] || start=off
    # У своего сервера адрес 127.0.0.1, имя в сертификате с ним не совпадёт
    [[ ${SECRET[mail_host]} != 127.0.0.1 ]] || check=off
    put <<CONF
# Создано ws.
defaults
auth on
tls on
tls_starttls $start
tls_certcheck $check
timeout 30
logfile /var/www/$d/logs/mail.log

account default
host ${SECRET[mail_host]}
port $port
domain $d
from ${SECRET[mail_from]}
set_from_header on
user "${SECRET[mail_user]}"
password "${SECRET[mail_password]}"
CONF
}

relay_write() { # из configs_write
    local d f dir=$PREFIX/etc/ws-mail text u
    if any_site mail relay || any_site mail local; then
        [[ $DRY_RUN == yes ]] || run_cmd "каталог отправки писем" install -d -m 755 "$PREFIX${RELAY_CMD%/*}" "$dir"
        text=$(relay_script)
        gen_file "$RELAY_CMD" 755 "$text"
    fi
    gen_cleanup "$RELAY_CMD"
    [[ $DRY_RUN == no ]] || return 0
    for f in "$dir"/*.conf; do
        d=${f##*/}; d=${d%.conf}
        [[ ! -f $f || ${SITE[$d/mail]:-none} != none ]] || rm -f -- "$f"
    done
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/mail]} != none && ${SITE[$d/enabled]} == yes ]] || continue
        secret_load "$d"
        u=${SITE[$d/user]}
        f=$(mktemp "$dir/.ws.XXXXXX")
        text=$(relay_text "$d"); printf '%s\n' "$text" > "$f"
        # msmtp не берёт пароль из файла, который принадлежит другому или открыт группе
        chmod 600 "$f"; run_cmd "владелец настроек отправки $d" chown "$u:$u" "$f"
        mv -f -- "$f" "$dir/$d.conf"
    done
}
