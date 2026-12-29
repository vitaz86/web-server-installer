#!/usr/bin/env bash
# Тесты: bash tests/run.sh [начало имени, регулярное выражение]. Нужен Linux; система не меняется,
# всё происходит во временных каталогах. Тесты идут параллельно.
set -uo pipefail
if (( EUID == 0 )); then
    # Настоящие системные команды не должны сработать, даже если тест ошибётся
    echo "Запускайте тесты от обычного пользователя, не от root" >&2; exit 1
fi
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
export LC_ALL=C.UTF-8 NO_COLOR=1 WS_TODAY=2026-12-29
PATH=/usr/sbin:/usr/bin:/sbin:/bin   # без каталогов Windows и чужих программ
unset WS_INTERACTIVE WS_LIB_ONLY WS_SYSROOT
WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK"; rm -rf "$WORK"' EXIT   # Drupal защищает свои каталоги от записи
if [[ ${1:-} != --one ]]; then export WS=$WORK/ws.sh; bash build.sh "$WS" >/dev/null || exit 1; fi

fail() { echo "  $*"; exit 1; }
# ws ...: запуск в песочнице; вывод в $OUT, код в $RC
ws() { OUT=$(bash "$WS" --root "$T/root" "$@" 2>&1 </dev/null); RC=$?; }
ok() { ws "$@"; (( RC == 0 )) || fail "ожидался успех: ws $*"$'\n'"$OUT"; [[ $OUT != *непредвиденный* ]] || fail "$OUT"; }
no() { ws "$@"; (( RC != 0 )) || fail "ожидался отказ: ws $*"$'\n'"$OUT"; [[ $OUT != *непредвиденный* ]] || fail "$OUT"; }
has() { [[ $OUT == *"$1"* ]] || fail "нет текста «$1» в:"$'\n'"$OUT"; }
hasnt() { [[ $OUT != *"$1"* ]] || fail "лишний текст «$1» в:"$'\n'"$OUT"; }
snap() { (cd "$T/root" && find etc var -type f -printf '%p %m %T@ ' -exec sha256sum {} \; | sort); }
add() { local d=$1 p=$2; shift 2; ok --yes site add "$d" --profile "$p" "$@"; }

# Отказы проверяются параллельно, join ждёт все и сообщает о сбое
join() { local p rc=0; for p in "$@"; do wait "$p" || rc=1; done; (( rc == 0 )) || exit 1; }

for f in tests/test_*.sh; do source "$f"; done
# Один тест: run.sh --one имя (так запускает себя сам, с пределом времени)
if [[ ${1:-} == --one ]]; then T=$WORK/$2; mkdir "$T"; ( "$2" ); exit; fi

export STUBS=$WORK/stubs; mkdir "$STUBS"; make_stubs
mapfile -t all < <(compgen -A function | grep -E "^t_(${1:-.*})")
one() {
    local s=$SECONDS out rc=0
    out=$(timeout -k 2 "${WS_TEST_TIMEOUT:-240}" bash tests/run.sh --one "$1" 2>&1 </dev/null) || rc=$?
    if (( rc == 0 )); then : > "$WORK/good.$1"; echo "ok   $1 ($((SECONDS - s)) с)"
    else : > "$WORK/bad.$1"; echo "FAIL $1 (код $rc, $((SECONDS - s)) с)"$'\n'"$out"; fi
}
for t in "${all[@]}"; do
    one "$t" &
    while (( $(jobs -rp | wc -l) >= ${WS_TEST_JOBS:-$(nproc)} )); do wait -n; done
done
wait
# Оборванный тест не оставил отметки об успехе и тоже считается ошибкой
for t in "${all[@]}"; do [[ -e $WORK/good.$t || -e $WORK/bad.$t ]] || { : > "$WORK/bad.$t"; echo "FAIL $t (оборван)"; }; done
bad=$(find "$WORK" -maxdepth 1 -name 'bad.*' | wc -l)
echo "Всего: ${#all[@]}, с ошибкой: $bad"
(( bad == 0 && ${#all[@]} > 0 ))
