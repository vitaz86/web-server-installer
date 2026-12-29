# shellcheck shell=bash
# Вопросы пользователю.

interactive() { [[ -n ${WS_INTERACTIVE:-} || -t 0 ]]; }

read_line() { # read_line "приглашение" -> REPLY
    interactive || die "нужен ответ, но терминала нет. Задайте параметры в команде и добавьте --yes"
    printf '%s' "$1" >&2
    IFS= read -r REPLY || { printf '\n' >&2; die "ввод прерван, ничего не изменено"; }
    trim "$REPLY"
}

ask_text() { # ask_text ПЕРЕМЕННАЯ "вопрос" "по умолчанию" [функция проверки]
    local var=$1 text=$2 def=$3 check=${4:-}
    while :; do
        read_line "$text${def:+ [$def]}: "
        REPLY=${REPLY:-$def}
        # Функция проверки приводит REPLY к нужному виду или сообщает об ошибке
        if [[ -z $check ]] || "$check" "$REPLY"; then break; fi
    done
    printf -v "$var" '%s' "$REPLY"
}

norm_yesno() { # -> REPLY=yes|no
    case ${1,,} in
        y|yes|д|да) REPLY=yes ;;
        n|no|н|нет) REPLY=no ;;
        *) return 1 ;;
    esac
}

ask_yesno() { # ask_yesno ПЕРЕМЕННАЯ "вопрос" yes|no
    local var=$1 text=$2 def=$3 hint="Д/н"
    [[ $def == yes ]] || hint="д/Н"
    while :; do
        read_line "$text [$hint]: "
        if norm_yesno "${REPLY:-$def}"; then break; fi
        warn "ответьте «да» или «нет»"
    done
    printf -v "$var" '%s' "$REPLY"
}

choose() { # choose ПЕРЕМЕННАЯ "заголовок" "значение по умолчанию" "значение|подпись"...
    local var=$1 title=$2 def=$3 i defn=""; shift 3
    local -a items=("$@")
    printf '\n%s\n' "$title" >&2
    for i in "${!items[@]}"; do
        [[ ${items[i]%%|*} == "$def" ]] && defn=$((i + 1))
        printf '  %2d) %s\n' $((i + 1)) "${items[i]#*|}" >&2
    done
    while :; do
        read_line "Номер${defn:+ [$defn]}: "
        REPLY=${REPLY:-$defn}
        if [[ $REPLY =~ ^[0-9]{1,3}$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= ${#items[@]} )); then break; fi
        warn "введите номер от 1 до ${#items[@]}"
    done
    printf -v "$var" '%s' "${items[10#$REPLY - 1]%%|*}"
}

confirm() { # подтверждение изменений
    [[ $ASSUME_YES == no ]] || return 0
    interactive || die "нужно подтверждение: добавьте --yes"
    local ok
    ask_yesno ok "$1" yes
    [[ $ok == yes ]] || { say "Отменено, ничего не изменено."; exit 0; }
}

ask_secret() { # ask_secret ПЕРЕМЕННАЯ "вопрос": без показа на экране; без терминала - строка из stdin
    local value=""
    if interactive; then
        printf '%s: ' "$2" >&2
        IFS= read -rs value || { printf '\n' >&2; die "ввод прерван, ничего не изменено"; }
        printf '\n' >&2
    else IFS= read -r value || true; fi
    [[ $value != *[[:cntrl:]]* ]] || die "в пароле недопустимые символы"
    printf -v "$1" '%s' "$value"
}
