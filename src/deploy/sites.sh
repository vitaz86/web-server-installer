# shellcheck shell=bash
# Пользователи и каталоги сайтов, пулы PHP.

user_home() { getent passwd "$1" | cut -d: -f6; }

make_public() { # каталог сайта с заготовкой
    local d=$1 u=${SITE[$1/user]} full=$PREFIX/var/www/$1
    # Собирается в стороне, чтобы прерванный запуск не оставил половину
    rm -rf -- "$full/.new"
    mkdir -p "$full/.new"
    printf '<!doctype html><meta charset="utf-8"><title>%s</title><p>Сайт %s подготовлен. Загрузите файлы в каталог public.</p>\n' \
        "$d" "$d" > "$full/.new/index.html"
    chmod 640 "$full/.new/index.html"; chmod 750 "$full/.new"
    run_cmd "владелец /var/www/$d/public" chown -R "$u:$u" "$full/.new"
    mv -T -- "$full/.new" "$full/public"
}

user_deploy() {
    local d=$1 u=${SITE[$1/user]} dir=/var/www/$1 full=$PREFIX/var/www/$1 home new=no web
    home=$(user_home "$u") || home=""
    if [[ -z $home ]]; then
        [[ ! -e $full ]] || die "$dir уже существует и создан не через ws, не трогаю"
        run_cmd "пользователь $u" useradd --system --user-group --no-create-home --home-dir "$dir" \
            --shell /usr/sbin/nologin "$u"
    elif [[ $home != "$dir" ]]; then
        die "пользователь $u уже есть и относится к $home"
    fi
    # Корень сайта принадлежит root: это требование SFTP и защита от подмены каталогов
    run_cmd "каталог $dir" install -d -m 755 -o root -g root "$full"
    [[ -d $full/public ]] || new=yes
    [[ $new == no ]] || make_public "$d"
    run_cmd "права $dir/public" install -d -m 750 -o "$u" -g "$u" "$full/public"
    run_cmd "права служебных каталогов $dir" install -d -m 700 -o "$u" -g "$u" "$full/private" "$full/tmp" "$full/logs"
    [[ ${SRV[web]} != none ]] || return 0
    web_user; web=$REPLY
    # Сокеты PHP принадлежат группе www-data
    if [[ $web != www-data && " $(id -nG "$web") " != *" www-data "* ]]; then run_cmd "доступ $web к PHP" usermod -aG www-data "$web"; WEB_FORCE=yes; fi
    if [[ " $(id -nG "$web") " != *" $u "* ]]; then
        run_cmd "доступ веб-сервера к $dir" usermod -aG "$u" "$web"
        WEB_FORCE=yes   # рабочие процессы должны получить новую группу
    fi
}

# --- PHP ---

php_children() { # процессов на сайт: по памяти и числу сайтов -> REPLY
    local mem=1024 n=0 d
    if [[ -r $SYSROOT/proc/meminfo ]]; then mem=$(awk '$1=="MemTotal:"{print int($2/1024)}' "$SYSROOT/proc/meminfo"); fi
    for d in "${!SITES[@]}"; do [[ ${SITE[$d/php]} == none || ${SITE[$d/enabled]} == no ]] || n=$((n + 1)); done
    REPLY=$(( (mem - 600) * 6 / 10 / 80 / (n > 0 ? n : 1) ))
    if (( REPLY < 4 )); then REPLY=4; elif (( REPLY > 40 )); then REPLY=40; fi
}

php_pool() { # php_pool ДОМЕН -> текст
    local d=$1 u=${SITE[$1/user]} v=${SITE[$1/php]} dir=/var/www/$1 custom=$ETC_DIR/custom/$1.php.conf
    local mem=${PROFILE[${SITE[$1/profile]}/memory]:-256}
    php_children
    put <<CONF
; Создано ws. Свои дополнения: /etc/ws/custom/$d.php.conf
[$u]
user = $u
group = $u
listen = /run/php/$u-$v.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = ondemand
pm.max_children = $REPLY
pm.process_idle_timeout = 30s
pm.max_requests = 500
security.limit_extensions = .php
php_admin_value[memory_limit] = ${mem}M
php_admin_value[upload_max_filesize] = 64M
php_admin_value[post_max_size] = 64M
php_admin_value[max_execution_time] = 120
php_admin_value[max_input_vars] = 5000
php_admin_flag[expose_php] = off
php_admin_flag[display_errors] = off
php_admin_flag[log_errors] = on
php_value[error_log] = $dir/logs/php-error.log
php_admin_value[sys_temp_dir] = $dir/tmp
php_admin_value[upload_tmp_dir] = $dir/tmp
php_value[session.save_path] = $dir/tmp
php_value[session.gc_probability] = 1
php_value[session.gc_divisor] = 1000
CONF
    if [[ ${SITE[$d/mail]} != none ]]; then relay_cmd "$d"; printf 'php_admin_value[sendmail_path] = "%s"\n' "$REPLY"; fi
    [[ ! -f $custom ]] || cat -- "$custom"
}

php_write() {
    local d text
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/php]} != none ]] || continue
        text=$(php_pool "$d")
        gen_file "/etc/php/${SITE[$d/php]}/fpm/pool.d/${SITE[$d/user]}.conf" 644 "$text"
    done
}

php_apply() { # проверить и перечитать версии, где что-то изменилось
    local v d i sock
    for v in 7.4 8.0 8.1 8.2 8.3 8.4 8.5 8.6; do
        [[ -d $PREFIX/etc/php/$v/fpm ]] || continue
        if ! gen_changed "/etc/php/$v/"; then
            # Нужная версия должна работать, даже если настройки не менялись
            if ! has_item "${SRV[php]}" "$v" || svc_active "php$v-fpm"; then continue; fi
        fi
        if ! compgen -G "$PREFIX/etc/php/$v/fpm/pool.d/*.conf" >/dev/null; then
            # Без единого пула PHP-FPM не запускается
            run_cmd "отключение PHP $v" systemctl disable --now "php$v-fpm"
            continue
        fi
        run_cmd "проверка настроек PHP $v" "php-fpm$v" -t
        TXN_SERVICES+=" php$v-fpm"
        svc_reload "php$v-fpm"
    done
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes && ${SITE[$d/php]} != none ]] || continue
        sock=/run/php/${SITE[$d/user]}-${SITE[$d/php]}.sock
        for (( i = 0; i < 50; i++ )); do [[ ! -e $PREFIX$sock ]] || break; sleep 0.1; done
        [[ -e $PREFIX$sock ]] || die "$d: PHP не создал $sock"
    done
}
