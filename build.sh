#!/usr/bin/env bash
# Сборка src/ в один файл: bash build.sh [куда]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
out=${1:-dist/ws.sh}
# Порядок профилей = порядок в меню; новые файлы добавляются в конец
cms=(src/cms/{joomla,wordpress,modx,opencart,drupal,prestashop,generic}.sh)
for f in src/cms/*.sh; do [[ " ${cms[*]} " == *" $f "* ]] || cms+=("$f"); done
mkdir -p "$(dirname "$out")"
tmp=$out.tmp.$$
trap 'rm -f "$tmp"' EXIT
{
    echo '#!/usr/bin/env bash'
    echo '# Собрано build.sh из src/. Менять нужно исходники.'
    for f in src/core/{common,ask,txn,validate,catalog,system,state,preflight}.sh "${cms[@]}" src/deploy/*.sh src/cmd/*.sh src/main.sh; do
        printf '\n# ===== %s =====\n' "$f"
        grep -v '^# shellcheck shell=' "$f"
    done
    printf '\n[[ -n ${WS_LIB_ONLY:-} ]] || main "$@"\n'
} | tr -d '\r' > "$tmp"
bash -n "$tmp"
chmod 755 "$tmp"
mv -f "$tmp" "$out"
echo "Готово: $out"
