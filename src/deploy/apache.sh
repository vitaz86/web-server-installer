# shellcheck shell=bash
# Apache: PHP через PHP-FPM, .htaccess работает.

apache_common() {
    local port conf=$PREFIX/etc/apache2/ports.conf
    printf '# Создано ws.\nServerTokens Prod\nServerSignature Off\n'
    for port in 80 443; do
        [[ $port == 80 ]] || any_site ssl yes || continue
        # В штатном ports.conf оба порта уже есть
        if [[ -f $conf ]] && ! grep -Eqi "^[[:space:]]*Listen[[:space:]]+([^#[:space:]]*:)?$port\\b" "$conf"; then printf 'Listen %s\n' "$port"; fi
    done
}

apache_acme() {
    put <<CONF
    Alias /.well-known/acme-challenge/ $ACME_ROOT/.well-known/acme-challenge/
    <Directory $ACME_ROOT>
        Options None
        AllowOverride None
        Require all granted
    </Directory>
CONF
}

apache_default() { # запрос к незнакомому домену не должен попадать на чей-то сайт
    printf '# Создано ws.\n<VirtualHost *:80>\n    ServerName default.invalid\n'
    apache_acme
    printf '    RedirectMatch 404 ^/(?!\\.well-known/acme-challenge/)\n</VirtualHost>\n'
    any_site ssl yes || return 0
    printf '<VirtualHost *:443>\n    ServerName default.invalid\n'
    apache_tls /etc/ws/ssl/default.invalid.crt /etc/ws/ssl/default.invalid.key
    printf '    RedirectMatch 404 ^/\n</VirtualHost>\n'
}

apache_tls() {
    put <<CONF
    SSLEngine on
    SSLCertificateFile $1
    SSLCertificateKeyFile $2
    SSLProtocol -all +TLSv1.2 +TLSv1.3
    Protocols h2 http/1.1
CONF
}

apache_front() { # адреса без файла отдаются CMS; свой .htaccess с RewriteEngine заменяет эти правила
    local r=${PROFILE[${SITE[$1/profile]}/rules]} x from to
    [[ -n ${RULE[$r/front]:-} ]] || return 0
    printf '        RewriteEngine On\n'
    for x in ${RULE[$r/front]}; do
        from=${x%|*} to=${x##*|}
        printf '        RewriteCond %%{REQUEST_FILENAME} !-f\n        RewriteCond %%{REQUEST_FILENAME} !-d\n'
        # B: символы &, % и пробел в адресе не должны ломать параметр
        if [[ $to == *= ]]; then printf '        RewriteRule ^%s(.*)$ %s$1 [B,QSA,L]\n' "${from#/}" "$to"
        # $1 в адресе назначения - часть исходного адреса
        else printf '        RewriteRule ^%s %s [L]\n' "${from#/}" "$to"; fi
    done
}

apache_body() {
    local d=$1 v=${SITE[$1/php]} r=${PROFILE[${SITE[$1/profile]}/rules]} x allow port=${SITE[$1/port]}
    put <<CONF
    DocumentRoot /var/www/$d/public
    DirectoryIndex index.php index.html
    LimitRequestBody 67108864
    ProxyTimeout 120
    CustomLog /var/log/apache2/$d.access.log combined
    ErrorLog /var/log/apache2/$d.error.log
    Header always set X-Content-Type-Options nosniff
    <FilesMatch "(?i)\\.(css|m?js|png|jpe?g|gif|webp|avif|svg|ico|woff2?|ttf|otf)\$">
        ExpiresActive On
        ExpiresDefault "access plus 30 days"
    </FilesMatch>
    <Directory /var/www/$d/public>
        Options SymLinksIfOwnerMatch
        AllowOverride All
        Require all granted
        CGIPassAuth On
CONF
    if [[ $v != none ]]; then
        put <<CONF
        <FilesMatch "\\.php\$">
            SetHandler "proxy:unix:/run/php/${SITE[$d/user]}-$v.sock|fcgi://localhost"
        </FilesMatch>
CONF
    fi
    apache_front "$d"
    printf '    </Directory>\n'
    apache_acme
    if [[ $port != none ]]; then
        [[ ${SITE[$d/locked]} == no ]] || printf '    RequestHeader unset Authorization\n'
        put <<CONF
    ProxyPreserveHost On
    RequestHeader unset X-Forwarded-For
    RequestHeader set X-Forwarded-Proto expr=%{REQUEST_SCHEME}
    ProxyPass /.well-known/acme-challenge/ !
    ProxyPass / http://127.0.0.1:$port/ upgrade=websocket
    ProxyPassReverse / http://127.0.0.1:$port/
CONF
    fi
    if [[ ${SITE[$d/locked]} == yes ]]; then
        put <<CONF
    <Location "/">
        AuthType Basic
        AuthName "Site is being prepared"
        AuthBasicProvider file
        AuthUserFile /etc/apache2/ws/$d.htpasswd
        Require valid-user
    </Location>
CONF
    fi
    # Разделы Location действуют после .htaccess: сайт не может снять эти запреты
    allow=${RULE[$r/allow]:-}
    for x in '/\.(?!well-known/)' $COMMON_DENY ${RULE[$r/deny]:-}; do
        [[ -z $allow ]] || x="^(?!$allow\$)(?=.*?(?:$x))"
        printf '    <LocationMatch "(?i)%s">\n        Require all denied\n    </LocationMatch>\n' "$x"
    done
    printf '    <Location "/.well-known/acme-challenge/">\n        Require all granted\n    </Location>\n'
    printf '    IncludeOptional /etc/ws/custom/%s.apache*.conf\n' "$d"
}

apache_site() {
    local d=$1 names
    names="    ServerName $d"
    [[ ${SITE[$d/www]} == no ]] || names+=$'\n'"    ServerAlias www.$d"
    printf '# Создано ws. Свои дополнения: /etc/ws/custom/%s.apache.conf\n' "$d"
    ssl_select "$d"
    printf '<VirtualHost *:80>\n%s\n' "$names"
    if [[ $CERT_KIND == le ]]; then
        apache_acme
        le_host "$d" '%{SERVER_NAME}'
        put <<CONF
    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\\.well-known/acme-challenge/
    RewriteRule ^ https://$REPLY%{REQUEST_URI} [R=301,NE,L]
CONF
    else apache_body "$d"; fi
    printf '</VirtualHost>\n'
    [[ $CERT_KIND != none ]] || return 0
    printf '<VirtualHost *:443>\n%s\n' "$names"
    apache_tls "$CERT_CRT" "$CERT_KEY"
    apache_body "$d"
    printf '</VirtualHost>\n'
}

apache_write() {
    local d text
    web_drop_stock apache2 /etc/apache2/sites-available/000-default.conf /etc/apache2/sites-enabled/000-default.conf
    text=$(apache_common); gen_file /etc/apache2/conf-enabled/ws.conf 644 "$text"
    # Первый по алфавиту сайт получает запросы к незнакомым доменам
    text=$(apache_default); gen_file /etc/apache2/sites-enabled/000-ws-default.conf 644 "$text"
    for d in "${SITE_LIST[@]}"; do
        [[ ${SITE[$d/enabled]} == yes ]] || continue
        if [[ ${SITE[$d/locked]} == yes ]]; then
            [[ $DRY_RUN == yes ]] || web_htpasswd "$d"
            secret_load "$d"
            gen_file "/etc/apache2/ws/$d.htpasswd" 640 "ws:${SECRET[http_hash]:-}"
        fi
        text=$(apache_site "$d"); gen_file "/etc/apache2/sites-enabled/ws-site-$d.conf" 644 "$text"
    done
}

apache_prepare() {
    local m f d out
    local -a mods=(proxy proxy_fcgi rewrite headers expires setenvif alias dir mime auth_basic authn_core authn_file authz_core authz_user)
    if any_site ssl yes; then
        ssl_self_signed default.invalid
        mods+=(ssl)
        [[ -e $PREFIX/etc/apache2/mods-enabled/mpm_prefork.load ]] || mods+=(http2)
    fi
    ! any_site profile node || mods+=(proxy_http)
    for m in "${mods[@]}"; do
        [[ -e $PREFIX/etc/apache2/mods-enabled/$m.load ]] || run_cmd "модуль Apache $m" a2enmod -q "$m"
    done
    web_auth_perms /etc/apache2/ws www-data
    for f in "$PREFIX"/etc/apache2/sites-enabled/*.conf; do
        [[ -f $f ]] || continue
        case ${f##*/} in ws-*|000-ws-*) continue ;; esac
        for d in "${SITE_LIST[@]}"; do
            if grep -Eqi "^[[:space:]]*Server(Name|Alias)[[:space:]]([^#]*[[:space:]])?${d//./\\.}([[:space:]:]|\$)" "$f"; then
                die "$d уже описан в другом конфиге Apache (не через ws): ${f#"$PREFIX"}"
            fi
        done
    done
    out=$(apache2ctl configtest 2>&1) || { printf '%s\n' "$out" >&2; die "Apache не принял настройки"; }
}
