# shellcheck shell=bash
t_rollback_and_back() {
    add a.ru php; add b.ru static; local s; s=$(cat "$T"/root/etc/ws/sites/*)
    ok --yes site set b.ru --ssl
    ok --yes rollback; [[ $s == "$(cat "$T"/root/etc/ws/sites/*)" ]] || fail "не вернулось"
    ok --yes rollback; ok site show b.ru; has "ssl = yes"
    ok history; has "отмена: изменён сайт b.ru"
}
t_rollback_remove_and_first() {
    no --yes rollback; has "нечего"
    add a.ru php; ok --yes rollback; ok site list; has "Сайтов пока нет"
    add b.ru php; ok --yes site remove b.ru; ok --dry-run rollback; ok --yes rollback; ok site list; has b.ru
}
lib() { WS_LIB_ONLY=1 bash -c 'source "$WS"; PREFIX=$1; SANDBOX=yes; set_paths; set_traps; '"$1" _ "$T/root" 2>&1; }
t_failure_rolls_back() {
    add a.ru php; local s; s=$(cat "$T"/root/etc/ws/*.conf "$T"/root/etc/ws/sites/*)
    OUT=$(lib 'take_lock; txn_begin x; txn_write "$ETC_DIR/server.conf" 640 broken; txn_write "$ETC_DIR/new" 640 x; txn_remove "$SITES_DIR/a.ru.conf"; false'); RC=$?
    (( RC )) || fail "ожидалась ошибка"
    [[ $s == "$(cat "$T"/root/etc/ws/*.conf "$T"/root/etc/ws/sites/*)" && ! -e $T/root/etc/ws/new ]] || fail "нет отката: $OUT"
    [[ ! -e $T/root/var/backups/ws/config/.active ]] || fail "остался .active"
}
t_kill9_recovers() {
    add a.ru php; local s; s=$(cat "$T"/root/etc/ws/*.conf "$T"/root/etc/ws/sites/*)
    lib 'take_lock; txn_begin x; txn_write "$ETC_DIR/server.conf" 640 broken; txn_remove "$SITES_DIR/a.ru.conf"; kill -9 $$' >/dev/null
    grep -q broken "$T/root/etc/ws/server.conf" || fail "сбой не воспроизведён"
    ok site list; has "прерван"; has a.ru
    [[ $s == "$(cat "$T"/root/etc/ws/*.conf "$T"/root/etc/ws/sites/*)" ]] || fail "не восстановлено"
}
t_sigterm_rolls_back() {
    add a.ru php
    lib 'take_lock; txn_begin x; txn_write "$ETC_DIR/server.conf" 640 broken; kill -TERM $$; sleep 1' >/dev/null
    ! grep -q broken "$T/root/etc/ws/server.conf" || fail "нет отката"
}
t_lock_busy() {
    add a.ru php
    ( flock 9; sleep 4 ) 9>"$T/root/run/ws.lock" & sleep 0.5
    WS_LOCK_WAIT=1 no --yes site set a.ru --ssl; has "другая копия"; wait
}
t_concurrent_change() {
    add a.ru php
    OUT=$(lib 'state_load; echo "# x" >> "$ETC_DIR/server.conf"; SITE[a.ru/ssl]=yes; ASSUME_YES=yes; state_finish x'); [[ $OUT == *"другой процесс"* ]] || fail "$OUT"
}
t_parallel_adds() { # одновременные запуски: ни один успешный не потерян
    add z.ru static; local i n=0
    for i in 1 2 3 4 5; do ( ws --yes site add "p$i.ru" --profile static; (( RC == 0 )) && : > "$T/p$i" ) & done; wait
    for i in 1 2 3 4 5; do [[ ! -e $T/p$i ]] || { n=$((n+1)); ok site show "p$i.ru"; }; done
    (( n > 0 )) || fail "ни один не прошёл"
}
t_symlink_refused() {
    add a.ru php; echo keep > "$T/target"; rm "$T/root/etc/ws/server.conf"; printf '[server]\nweb = nginx\nphp = 8.4\n' > "$T/target"
    ln -s "$T/target" "$T/root/etc/ws/server.conf"
    no --yes server set --web caddy; has "символическая ссылка"; grep -q nginx "$T/target" || fail "ссылка изменена"
}
t_modes_and_history_limit() {
    add a.ru php; [[ $(stat -c %a "$T/root/etc/ws/server.conf") == 640 ]] || fail "права"
    OUT=$(lib 'HISTORY_KEEP=3; take_lock; for i in 1 2 3 4 5 6; do txn_begin "m$i"; txn_write "$ETC_DIR/x" 600 "$i"; txn_commit; done; history_ids; echo "n=${#HISTORY[@]} $(cat "$HISTORY_DIR/${HISTORY[-1]}/message")"')
    has "n=3 m6"
}
