# shellcheck shell=bash
profile php label="Обычный сайт на PHP" runtime=php php=8.4 db=mariadb,mysql,postgresql rules=php
profile node label="Приложение Node.js" runtime=node db=mariadb,mysql,postgresql rules=node
profile static label="Статический сайт (HTML)" runtime=static db= rules=static

web_rules php front='/|/index.php'
web_rules static deny='\.php(/|$)'

nginx_rules_php() {
    put <<'CONF'
    location / { try_files $uri $uri/ /index.php?$args; }
CONF
}

nginx_rules_static() {
    put <<'CONF'
    location ~* \.(php|phtml|phar)$ { deny all; }
    location / { try_files $uri $uri/ =404; }
CONF
}

nginx_rules_node() { # d - сайт из nginx_body
    put <<CONF
    location / {
        proxy_pass http://127.0.0.1:${SITE[$d/port]};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$ws_connection;
CONF
    # Пароль закрытого сайта приложению не нужен
    [[ ${SITE[$d/locked]} == no ]] || printf '        proxy_set_header Authorization "";\n'
    printf '        proxy_read_timeout 120s;\n        expires off;\n    }\n'
}
