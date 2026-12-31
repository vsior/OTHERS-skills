#!/usr/bin/env bash
# Ограниченный гейт завершения агента с лимитом отказов и честным выходом (защита от бесконечного цикла).
# Поведение:
#   - Запускает проверочную команду (по умолчанию run-checks.sh --full из соседнего каталога ../ либо команду после --).
#   - Если проверки прошли (код 0) — сбрасывает счётчик отказов и возвращает 0 (остановка разрешена).
#   - Если проверки упали и счётчик подряд идущих отказов меньше лимита — увеличивает счётчик, печатает короткий хвост
#     ошибки и возвращает код блокировки (по умолчанию 2), чтобы агент продолжил работу.
#   - Если лимит исчерпан — сбрасывает счётчик, печатает требование честно сообщить о непройденных проверках и возвращает 0
#     (агенту разрешено завершиться, но с честным отчётом о поломках, а не с «всё готово»).
# Использование:
#   bash gate-with-limit.sh [--state-dir DIR] [--max-attempts N] [--block-code CODE] [--session-id KEY] [--cwd DIR] (--cmd "СТРОКА" | -- CMD ...)
# Зависимости: bash (3.2+), cksum, mktemp, tail, rm/rmdir.
# Побочные эффекты: создаёт/обновляет маленький файл счётчика ТОЛЬКО в каталоге --state-dir
# (по умолчанию ${TMPDIR:-/tmp}/harness-gate-state — вне репозитория проекта).
set -eu
set -o pipefail

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

TAB_DEFAULT_STATE="${TMPDIR:-/tmp}/harness-gate-state"
state_dir="$TAB_DEFAULT_STATE"
max_attempts=3
block_code=2
session_key=""
has_session_id=0
run_cwd=""
cmd_string=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --state-dir) [ "$#" -ge 2 ] || { printf 'ERROR: --state-dir требует DIR\n' >&2; exit 2; }; state_dir="$2"; shift 2 ;;
        --max-attempts) [ "$#" -ge 2 ] || { printf 'ERROR: --max-attempts требует N\n' >&2; exit 2; }; max_attempts="$2"; shift 2 ;;
        --block-code) [ "$#" -ge 2 ] || { printf 'ERROR: --block-code требует код\n' >&2; exit 2; }; block_code="$2"; shift 2 ;;
        --session-id) [ "$#" -ge 2 ] || { printf 'ERROR: --session-id требует KEY\n' >&2; exit 2; }; session_key="$2"; has_session_id=1; shift 2 ;;
        --cwd) [ "$#" -ge 2 ] || { printf 'ERROR: --cwd требует DIR\n' >&2; exit 2; }; run_cwd="$2"; shift 2 ;;
        --cmd) [ "$#" -ge 2 ] || { printf 'ERROR: --cmd требует строку команды\n' >&2; exit 2; }; case "$2" in ''|--*) printf 'ERROR: пустая строка --cmd\n' >&2; exit 2 ;; esac; cmd_string="$2"; shift 2 ;;
        --) shift; break ;;
        *) printf 'ERROR: неизвестный аргумент: %s (команду проверки передавай после --)\n' "$1" >&2; exit 2 ;;
    esac
done

case "$max_attempts" in ''|*[!0-9]*) printf 'ERROR: --max-attempts должен быть целым >= 1\n' >&2; exit 2 ;; esac
[ "$max_attempts" -ge 1 ] || { printf 'ERROR: --max-attempts >= 1\n' >&2; exit 2; }
case "$block_code" in ''|*[!0-9]*) printf 'ERROR: --block-code должен быть целым числом\n' >&2; exit 2 ;; esac
if [ "$block_code" -lt 1 ] || [ "$block_code" -gt 255 ]; then
    printf 'ERROR: --block-code должен быть в диапазоне 1..255 (0 означает разрешение остановки, а >=256 оборачивается в 0 у ОС)\n' >&2
    exit 2
fi
case "$state_dir" in -*) state_dir="./$state_dir" ;; esac

if [ -n "$run_cwd" ] && [ ! -d "$run_cwd" ]; then
    printf 'ERROR: каталог --cwd не существует: %s (это ошибка аргументов, попытки гейта не тратятся)\n' "$run_cwd" >&2
    exit 2
fi
if [ "$has_session_id" -eq 0 ]; then
    cwd_base="$run_cwd"
    [ -z "$cwd_base" ] && cwd_base="$(pwd -P)"
    cwd_canon="$(cd "$cwd_base" 2>/dev/null && pwd -P)" || cwd_canon="$cwd_base"
    # Дефолтный счётчик изолирован по проекту (по cwd), а для параллельных сессий передавай --session-id явно.
    session_key="cwd:$cwd_canon"
fi

mkdir -p "$state_dir" || { printf 'ERROR: не удалось создать --state-dir: %s\n' "$state_dir" >&2; exit 2; }
state_dir="$(cd "$state_dir" && pwd -P)"

key_hash="$(printf '%s' "$session_key" | cksum | awk '{print $1}')"
counter_file="$state_dir/attempts-$key_hash.count"

script_dir="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# Скрипт может лежать в harness/snippets/ — ищем run-checks.sh на уровень выше или в том же каталоге.
run_checks="$script_dir/run-checks.sh"
if [ ! -f "$run_checks" ]; then
    run_checks="$script_dir/../run-checks.sh"
fi

tmp_log="$(mktemp "${TMPDIR:-/tmp}/gate-run.XXXXXX")" || exit 2
cleanup() { rm -f "$tmp_log" 2>/dev/null || true; }
trap cleanup EXIT

cmd_rc=0
if [ -n "$cmd_string" ] && [ "$#" -gt 0 ]; then
    printf 'ERROR: указывай либо --cmd "строка", либо аргументы после --, не оба сразу\n' >&2
    exit 2
fi

if [ -n "$cmd_string" ]; then
    if [ -n "$run_cwd" ]; then
        (cd "$run_cwd" && bash -c "$cmd_string") > "$tmp_log" 2>&1 || cmd_rc=$?
    else
        bash -c "$cmd_string" > "$tmp_log" 2>&1 || cmd_rc=$?
    fi
elif [ "$#" -gt 0 ]; then
    # Передана явная команда argv после -- (запускаем напрямую, без лишнего bash)
    if [ -n "$run_cwd" ]; then
        (cd "$run_cwd" && "$@") > "$tmp_log" 2>&1 || cmd_rc=$?
    else
        "$@" > "$tmp_log" 2>&1 || cmd_rc=$?
    fi
else
    if [ ! -f "$run_checks" ]; then
        printf 'ERROR: run-checks.sh не найден рядом с gate-with-limit.sh — передай явную команду после --\n' >&2
        exit 2
    fi
    if [ -n "$run_cwd" ]; then
        bash "$run_checks" --full --cwd "$run_cwd" > "$tmp_log" 2>&1 || cmd_rc=$?
    else
        bash "$run_checks" --full > "$tmp_log" 2>&1 || cmd_rc=$?
    fi
fi

if [ "$cmd_rc" -eq 0 ]; then
    printf '0\n' > "$counter_file"
    cat "$tmp_log"
    exit 0
fi

prev=0
if [ -f "$counter_file" ]; then
    raw="$(cat "$counter_file" 2>/dev/null || printf '0')"
    case "$raw" in ''|*[!0-9]*) prev=0 ;; *) prev="$raw" ;; esac
fi
# Защита от восьмеричной интерпретации (08, 09) и от переполнения целых на очень длинных числах:
if [ "${#prev}" -gt 9 ]; then
    prev=0
fi
prev=$((10#$prev))
n=$((prev + 1))

if [ "$n" -lt "$max_attempts" ]; then
    printf '%s\n' "$n" > "$counter_file"
    printf 'NOT FINISHED (гейт завершения, попытка отказа %s из %s): проверки не прошли — продолжай исправление, работу пока не завершай.\n' "$n" "$max_attempts" >&2
    printf '%s\n' '--- вывод проверок (последние 30 строк) ---' >&2
    tail -n 30 "$tmp_log" >&2
    exit "$block_code"
fi

printf '0\n' > "$counter_file"
printf 'GATE LIMIT REACHED: лимит отказов гейта (%s подряд) исчерпан — завершение сессии разрешено.\n' "$max_attempts" >&2
printf 'ОБЯЗАТЕЛЬНО для финального ответа: честно перечисли пользователю, какие проверки продолжают падать (ниже последний вывод) и почему их не удалось исправить. Не пиши, что «всё готово» или «все тесты зелёные».\n' >&2
printf '%s\n' '--- последний вывод упавших проверок (последние 30 строк) ---' >&2
tail -n 30 "$tmp_log" >&2
exit 0
