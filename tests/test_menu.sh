# shellcheck shell=bash
menu() { OUT=$(printf '%s\n' "$@" | WS_INTERACTIVE=1 bash "$WS" --root "$T/root" 2>&1); RC=$?; [[ $OUT != *непредвиденный* ]] || fail "$OUT"; }
t_wizard_two_sites() {
    # Nginx, MariaDB, без PostgreSQL, файрвол, fail2ban, swap; у каждого сайта: PHP по умолчанию, без установки CMS, база, www, SSL, SFTP
    menu "" "" "" "" "" "" да  site1.ru 1 "" "" "" "" "" ""  да  site2.ru 4 "" "" "" "" "" ""  нет  ""  "" ""  16
    (( RC == 0 )) || fail "$OUT"
    ok export; has "[site site1.ru]"; has "profile = modx"; has "db_name = ws_site2_ru"; has "firewall = ufw"; has "fail2ban = ssh"; has "swap = "; hasnt "install_cms = yes"
}
t_menu_survives_error() {
    add a.ru php
    menu 2 'плохой домен' a.ru b.ru 14 13 нет нет нет нет   3 99 x 1 3 ""   13 нет   16
    (( RC == 0 )) || fail "$OUT"; has "уже есть"; has "введите номер"; has "Отменено"
    ok site show a.ru; has "ssl = yes"
}
t_real_terminal() { # настоящий терминал: мастер, отмена, выход
    python3 - "$WS" "$T/root" >"$T/pty" <<'P' || fail "$(cat "$T/pty")"
import os, pty, sys, select, time
pid, fd = pty.fork()
if pid == 0: os.execvp("bash", ["bash", sys.argv[1], "--root", sys.argv[2]])
out = b""
def until(text):
    global out
    end = time.time() + 15; seen = b""
    while text.encode() not in seen:
        if time.time() > end or not select.select([fd], [], [], 15)[0]: sys.exit("нет: " + text + "\n" + (out + seen).decode(errors="replace"))
        seen += os.read(fd, 4096)
    out += seen
for q, a in [("Номер [1]", ""), ("Номер [1]", ""), ("PostgreSQL?", ""), ("файрвол ufw?", ""), ("Номер [1]", ""), ("(swap)?", ""), ("Добавить сайт?", "нет"), ("почтовый сервер", ""), ("Сохранить?", "нет"), ("Выход", "16")]:
    until(q); os.write(fd, (a + "\n").encode())
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
P
    [[ ! -e $T/root/etc ]] || fail "отмена записала файлы"
}
t_menu_eof() { add a.ru php; menu 2 x.ru; (( RC )) || fail "ожидался код ошибки"; ok site list; hasnt x.ru; }
t_menu_edit() {
    add a.ru php --ssl; menu 3 1 1 ""  "" 3 1 7 "" 16
    ok site list; has "Сайтов пока нет"
}
