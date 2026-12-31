#!/usr/bin/env bash
# Прогон согласованных проверок проекта (быстрый или полный) с компактным выводом ошибок.
# Использование:
#   bash run-checks.sh [--fast|--full] [--cwd DIR] [--config-dir DIR] [--continue] [--allow-empty]
# Зависимости: bash (3.2+), grep, tail, mktemp (timeout используется, если установлен в системе).
# Побочные эффекты: запускает команды из checks-fast.list / checks-full.list в каталоге --cwd
# (сами команды выбираются человеком/агентом из реальных тестов/линтеров проекта; деструктивные
# команды из стоп-листа отклоняются до запуска). Временные файлы удаляются автоматически.
# Коды возврата: 0 — все проверки прошли, 1 — проверка упала или список пуст, 2 — ошибка аргументов или конфига.
set -eu
set -o pipefail

usage() {
    cat <<'EOF'
Использование: bash run-checks.sh [режим] [опции]
Режимы:
  --fast              (по умолчанию) выполнить команды из checks-fast.list
  --full              выполнить checks-fast.list, затем checks-full.list (порядок сохраняется, дубли пропускаются)
Опции:
  --cwd DIR           каталог проекта, в котором выполнять команды (по умолчанию текущий)
  --config-dir DIR    каталог с .list файлами (по умолчанию каталог самого скрипта)
  --continue          не останавливаться на первом упавшем чеке (по умолчанию стоп на первой ошибке)
  --allow-empty       вернуть 0 на пустом списке проверок (по умолчанию пустой список = код 1)
  -h, --help          показать эту справку

Переменная окружения CHECK_TIMEOUT_SEC задаёт лимит секунд на одну команду (по умолчанию 120; если в системе нет timeout, команда запускается без ограничителя — выведется WARN).
EOF
}

mode="fast"
run_cwd="$(pwd -P)"
config_dir=""
stop_first=1
allow_empty=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --fast) mode="fast"; shift ;;
        --full) mode="full"; shift ;;
        --continue) stop_first=0; shift ;;
        --allow-empty) allow_empty=1; shift ;;
        --cwd)
            [ "$#" -ge 2 ] || { printf 'ERROR: --cwd требует каталог\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверное значение --cwd: %s\n' "$2" >&2; exit 2 ;; esac
            run_cwd="$2"; shift 2 ;;
        --config-dir)
            [ "$#" -ge 2 ] || { printf 'ERROR: --config-dir требует каталог\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверное значение --config-dir: %s\n' "$2" >&2; exit 2 ;; esac
            config_dir="$2"; shift 2 ;;
        *) printf 'ERROR: неизвестный аргумент: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$run_cwd" in -*) run_cwd="./$run_cwd" ;; esac
[ -d "$run_cwd" ] || { printf 'ERROR: каталог --cwd не найден: %s\n' "$run_cwd" >&2; exit 2; }
run_cwd="$(cd "$run_cwd" && pwd -P)"

script_dir="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [ -z "$config_dir" ]; then
    config_dir="$script_dir"
else
    case "$config_dir" in -*) config_dir="./$config_dir" ;; esac
fi
[ -d "$config_dir" ] || { printf 'ERROR: каталог --config-dir не найден: %s\n' "$config_dir" >&2; exit 2; }
config_dir="$(cd "$config_dir" && pwd -P)"

fast_list="$config_dir/checks-fast.list"
full_list="$config_dir/checks-full.list"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/run-checks.XXXXXX")" || { printf 'ERROR: mktemp failed\n' >&2; exit 1; }
cleanup() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        find "$TMP_DIR" -type f -exec rm -f {} + 2>/dev/null || true
        rmdir "$TMP_DIR" 2>/dev/null || true
    fi
}
on_exit() {
    if [ -n "${child_pid:-}" ]; then
        kill -TERM "$child_pid" 2>/dev/null || true
    fi
    cleanup
}
child_pid=""
trap on_exit EXIT

# Формируем итоговый список команд без комментариев и пустых строк.
: > "$TMP_DIR/cmds.raw"
for req_list in "$fast_list" "$full_list"; do
    if [ "$req_list" = "$full_list" ] && [ "$mode" != "full" ]; then
        continue
    fi
    if [ ! -f "$req_list" ] || [ ! -r "$req_list" ]; then
        printf 'ERROR: файл списка проверок отсутствует или не читается: %s (отсутствие файла — ошибка конфигурации, код 2; пустой список команд допустим). Установи шаблоны через init-harness.sh.\n' "$req_list" >&2
        exit 2
    fi
done
cat "$fast_list" >> "$TMP_DIR/cmds.raw"
if [ "$mode" = "full" ]; then
    cat "$full_list" >> "$TMP_DIR/cmds.raw"
fi

awk '{ sub(/\r$/, "") } NF && $0 !~ /^[[:space:]]*#/ { print }' "$TMP_DIR/cmds.raw" > "$TMP_DIR/cmds.unsorted"
awk '!seen[$0]++' "$TMP_DIR/cmds.unsorted" > "$TMP_DIR/cmds"

# Стоп-лист деструктивных, сетевых публикаций и команд изменения окружения: проверки должны быть локальными чеками.
danger_re='rm[[:space:]]+-[^|;&]*r|git[[:space:]]+push|git[[:space:]]+reset[[:space:]]+--hard|git[[:space:]]+clean|git[[:space:]]+checkout[[:space:]]+--[[:space:]]|terraform[[:space:]]+apply|kubectl[[:space:]]+delete|drop[[:space:]]+(database|table)|(npm|pnpm|yarn)[[:space:]]+install|pip[[:space:]]+install|poetry[[:space:]]+install|apt(-get)?[[:space:]]+install|(^|[;&|(])[[:space:]]*([^[:space:];&|]*/)?(deploy|publish)([[:space:]]|$)'

if [ -s "$TMP_DIR/cmds" ]; then
    if grep -iE -- "$danger_re" "$TMP_DIR/cmds" > "$TMP_DIR/bad.txt" 2>/dev/null; then
        printf 'ERROR: в списке проверок есть запрещённые команды (деструктивные, публикация/деплой или изменение окружения):\n' >&2
        sed 's/^/  - /' "$TMP_DIR/bad.txt" >&2
        printf 'Исправление: оставь в checks-*.list только команды тестов, линтера, проверки типов или статической сборки из манифестов/CI проекта.\n' >&2
        exit 2
    fi
fi

n_cmds="$(wc -l < "$TMP_DIR/cmds" | tr -d ' ')"
if [ "$n_cmds" -eq 0 ]; then
    if [ "$allow_empty" -eq 1 ]; then
        printf 'WARN: список проверок пуст (--allow-empty)\n'
        exit 0
    fi
    printf 'ERROR: список проверок (%s) пуст — проверки не выполнялись.\nИсправление: запиши реальные команды тестов/линтера из проекта в %s (одна команда на строку) или явно разреши пустой список флагом --allow-empty.\n' "$mode" "$([ "$mode" = full ] && printf '%s + %s' "$fast_list" "$full_list" || printf '%s' "$fast_list")" >&2
    exit 1
fi

# Не оставлять кэш байткода Python в рабочем дереве проекта во время проверок:
export PYTHONDONTWRITEBYTECODE=1

timeout_sec="${CHECK_TIMEOUT_SEC:-120}"
use_timeout=0
if command -v timeout >/dev/null 2>&1; then
    use_timeout=1
else
    printf 'WARN: утилита timeout не найдена — команды запускаются без ограничителя времени\n' >&2
fi

ran=0
failed=0
while IFS= read -r cmd || [ -n "$cmd" ]; do
    [ -n "$cmd" ] || continue
    ran=$((ran + 1))
    rc=0
    child_pid=""
    if [ "$use_timeout" -eq 1 ]; then
        (cd "$run_cwd" && exec timeout --kill-after=10 "$timeout_sec" bash -c "$cmd") > "$TMP_DIR/log" 2>&1 &
    else
        (cd "$run_cwd" && exec bash -c "$cmd") > "$TMP_DIR/log" 2>&1 &
    fi
    child_pid=$!
    wait "$child_pid" 2>/dev/null || rc=$?
    child_pid=""
    if [ "$rc" -eq 0 ]; then
        printf '[OK] %s\n' "$cmd"
    else
        failed=$((failed + 1))
        printf '[FAIL] код=%s (124 = таймаут %sс) команда: %s\n' "$rc" "$timeout_sec" "$cmd" >&2
        printf '%s\n' '--- хвост вывода (не более 30 строк) ---' >&2
        tail -n 30 "$TMP_DIR/log" >&2
        printf '%s\n' '--- конец вывода ---' >&2
        printf 'Подсказка агенту: исправь причину падения в коде/тестах проекта и повтори run-checks.sh; не меняй список команд проверок ради зелёного прогона.\n' >&2
        if [ "$stop_first" -eq 1 ]; then
            printf 'Проверки остановлены на первой ошибке (--fast/--full, флаг --continue отключает остановку). Пройдено до остановки: %s из %s.\n' "$((ran - 1))" "$n_cmds" >&2
            exit 1
        fi
    fi
done < "$TMP_DIR/cmds"

if [ "$failed" -gt 0 ]; then
    printf 'FAIL: упало проверок — %s из %s\n' "$failed" "$ran" >&2
    exit 1
fi

printf 'OK: все проверки пройдены (%s из %s, режим %s)\n' "$ran" "$n_cmds" "$mode"
exit 0
