# shellcheck shell=bash
# Проверка и приведение значений. Результат в REPLY; при ошибке - сообщение и код 1.

norm_domain() {
    local d=$1 label
    d=${d#http://}; d=${d#https://}; d=${d%%/*}; d=${d%.}
    # Кириллица и другие не-ASCII символы; остальное проверяется ниже по частям
    if [[ $d == *[^[:ascii:]]* ]]; then
        to_punycode "$d" || return 1
        d=$REPLY
    fi
    d=${d,,}
    if (( ${#d} > 253 )) || [[ $d != *.* || $d == .* || $d == *..* ]]; then
        err "недопустимый домен: $1"; return 1
    fi
    local -a labels
    IFS=. read -ra labels <<<"$d"
    for label in "${labels[@]}"; do
        [[ $label =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || { err "недопустимый домен: $1"; return 1; }
    done
    [[ ${labels[-1]} =~ [a-z] ]] || { err "нужен домен, а не IP-адрес: $1"; return 1; }
    [[ $d != www.* ]] || { err "укажите домен без www: ${d#www.} (www включается отдельно)"; return 1; }
    REPLY=$d
}

to_punycode() {
    local out=""
    if command -v idn2 >/dev/null; then
        out=$(idn2 -- "$1" 2>/dev/null) || out=""
    elif command -v python3 >/dev/null; then
        out=$(python3 -c 'import sys; print(sys.argv[1].encode("idna").decode())' "$1" 2>/dev/null) || out=""
    else
        err "для кириллического домена нужен пакет idn2 (apt install idn2) или запись вида xn--..."
        return 1
    fi
    [[ -n $out ]] || { err "недопустимый домен: $1"; return 1; }
    REPLY=$out
}

norm_email() {
    [[ -z $1 || $1 == none ]] && { REPLY=none; return 0; }
    [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || { err "недопустимый e-mail: $1"; return 1; }
    REPLY=$1
}

norm_list() { # "8.5, 8.4,8.5" -> "8.4,8.5"; пустой список -> none
    local -a parts=()
    local p
    local -A seen=()
    IFS=, read -ra parts <<<"$1"
    for p in "${parts[@]}"; do
        trim "$p"
        [[ -z $REPLY || $REPLY == none ]] || seen[$REPLY]=1
    done
    if (( ${#seen[@]} == 0 )); then REPLY=none; return 0; fi
    REPLY=$(printf '%s\n' "${!seen[@]}" | sort -V | paste -sd,)
}

make_user_name() { # make_user_name ДОМЕН [hash] -> имя пользователя Linux и БД, до 32 символов
    local slug=ws_${1//[.-]/_}
    if [[ ${2:-} == hash ]] || (( ${#slug} > 32 )); then
        local h
        h=$(printf '%s' "$1" | sha256sum)
        slug=${slug:0:23}_${h:0:8}
    fi
    REPLY=$slug
}
