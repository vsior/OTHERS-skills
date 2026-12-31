#!/usr/bin/env bash
# Защита результата и границ задачи: снапшот файлов и проверка защищённых путей / заблокированных команд.
# Режимы:
#   bash guard-result.sh --init SNAPSHOT_FILE [--root DIR]
#   bash guard-result.sh --check SNAPSHOT_FILE [--root DIR] [--config-dir DIR] [--lock-tests]
#   bash guard-result.sh --check-cmd "ТЕКСТ КОМАНДЫ" [--config-dir DIR]
# Конфиги (.list) в каталоге скрипта или --config-dir:
#   protected-paths.list (TSV): regex_пути_ERE <TAB> подсказка_как_делать_правильно
#   test-dirs.list      (по пути на строку): каталоги тестов (проверяются при --lock-tests)
#   blocked-commands.list (TSV): regex_команды_ERE <TAB> причина_блокировки_и_альтернатива (для --check-cmd)
# Зависимости: bash (3.2+), find, xargs, cksum, awk, sort, tail, grep.
# Побочные эффекты: --init перезаписывает указанный файл снапшота; остальные режимы только читают.
# Коды возврата: 0 — чисто/разрешено, 1 — нарушение защищённого пути или команда в стоп-листе, 2 — ошибка аргументов или конфига.
set -eu
set -o pipefail

usage() {
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

TAB="$(printf '\t')"
TMP_DIR=""
cleanup() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        find "$TMP_DIR" -type f -exec rm -f {} + 2>/dev/null || true
        rmdir "$TMP_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

mktmp() {
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/guard-result.XXXXXX")" || { printf 'ERROR: mktemp failed\n' >&2; exit 1; }
}

build_manifest() {
    local bm_root="$1"
    (
        cd "$bm_root" 2>/dev/null || exit 1
        find . \
            \( -name .git -o -name node_modules -o -name vendor -o -name .venv -o -name venv \
               -o -name __pycache__ -o -name target -o -name dist -o -name build \) -prune \
            -o -type f -print0 \
        | xargs -0 -r -n 200 cksum \
        | awk '
            {
                crc = $1; sz = $2; line = $0
                sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+/, "", line)
                sub(/^\.\//, "", line)
                printf "%s:%s\t%s\n", crc, sz, line
            }
        '
    )
}

validate_regex() {
    local rx="$1" label="$2" rc=0
    if [ -z "$rx" ]; then
        printf 'ERROR: пустой regex в записи «%s»\n' "$label" >&2
        exit 2
    fi
    printf 'probe\n' | grep -E -- "$rx" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -gt 1 ]; then
        printf 'ERROR: некорректный ERE regex в записи «%s»: %s\n' "$label" "$rx" >&2
        exit 2
    fi
}

canonical_root() {
    local cr="$1"
    cr="$(cd "$cr" && pwd -P)" || return 1
    if git -C "$cr" rev-parse --show-toplevel >/dev/null 2>&1; then
        cr="$(git -C "$cr" rev-parse --show-toplevel)" || return 1
        cr="$(cd "$cr" && pwd -P)"
    fi
    printf '%s' "$cr"
}

mode=""
snap_file=""
root_arg=""
cmd_text=""
config_dir=""
lock_tests=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --init|--check)
            [ -z "$mode" ] || { printf 'ERROR: укажи только один режим (--init или --check)\n' >&2; exit 2; }
            [ "$#" -ge 2 ] || { printf 'ERROR: %s требует путь к файлу снапшота\n' "$1" >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверный путь снапшота: %s\n' "$2" >&2; exit 2 ;; esac
            mode="$1"; snap_file="$2"; shift 2 ;;
        --check-cmd)
            [ -z "$mode" ] || { printf 'ERROR: укажи только один режим\n' >&2; exit 2; }
            [ "$#" -ge 2 ] || { printf 'ERROR: --check-cmd требует текст команды\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: пустой текст команды для --check-cmd\n' >&2; exit 2 ;; esac
            mode="check-cmd"; cmd_text="$2"; shift 2 ;;
        --root)
            [ "$#" -ge 2 ] || { printf 'ERROR: --root требует каталог\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверный --root\n' >&2; exit 2 ;; esac
            root_arg="$2"; shift 2 ;;
        --config-dir)
            [ "$#" -ge 2 ] || { printf 'ERROR: --config-dir требует каталог\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверный --config-dir\n' >&2; exit 2 ;; esac
            config_dir="$2"; shift 2 ;;
        --lock-tests) lock_tests=1; shift ;;
        *) printf 'ERROR: неизвестный аргумент: %s\n' "$1" >&2; exit 2 ;;
    esac
done

[ -n "$mode" ] || { usage >&2; exit 2; }

case "$snap_file" in -*) snap_file="./$snap_file" ;; esac
case "$root_arg" in -*) root_arg="./$root_arg" ;; esac
case "$config_dir" in -*) config_dir="./$config_dir" ;; esac

script_dir="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[ -n "$config_dir" ] || config_dir="$script_dir"
[ -d "$config_dir" ] || { printf 'ERROR: каталог --config-dir не существует: %s\n' "$config_dir" >&2; exit 2; }
config_dir="$(cd "$config_dir" && pwd -P)"

if [ "$mode" = "--init" ]; then
    if [ -d "$snap_file" ]; then
        printf 'ERROR: --init ожидает путь к файлу снапшота, а указан каталог: %s\n' "$snap_file" >&2
        exit 2
    fi
    snap_parent="$(dirname -- "$snap_file")"
    [ -d "$snap_parent" ] || { printf 'ERROR: родительский каталог снапшота не существует: %s\n' "$snap_parent" >&2; exit 2; }
    base_dir="$(pwd -P)"
    [ -n "$root_arg" ] && base_dir="$root_arg"
    [ -d "$base_dir" ] || { printf 'ERROR: --root каталог не существует: %s\n' "$base_dir" >&2; exit 2; }
    root="$(canonical_root "$base_dir")" || { printf 'ERROR: не удалось определить корень\n' >&2; exit 2; }
    mktmp
    {
        printf 'root\t%s\n' "$root"
        build_manifest "$root" | LC_ALL=C sort
    } > "$TMP_DIR/snap.txt"
    ( umask 077; cat "$TMP_DIR/snap.txt" > "$snap_file" ) || { printf 'ERROR: запись снапшота не удалась: %s\n' "$snap_file" >&2; exit 1; }
    printf 'OK: снапшот состояния задачи сохранён в %s (корень: %s)\n' "$snap_file" "$root"
    exit 0
fi

if [ "$mode" = "check-cmd" ]; then
    blist="$config_dir/blocked-commands.list"
    if [ ! -f "$blist" ] || [ ! -r "$blist" ]; then
        printf 'ERROR: файл blocked-commands.list не найден или не читается (%s) — проверка команды не выполнена (fail-closed).\n' "$blist" >&2
        exit 2
    fi
    # Сначала валидируем все regex из списка, чтобы битый конфиг не «пропускал» команды молча.
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        stripped="${line#"${line%%[![:space:]]*}"}"
        case "$stripped" in ''|'#'*) continue ;; esac
        rx="${line%%"$TAB"*}"
        validate_regex "$rx" "blocked-commands.list"
    done < "$blist"

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        stripped="${line#"${line%%[![:space:]]*}"}"
        case "$stripped" in ''|'#'*) continue ;; esac
        rx="${line%%"$TAB"*}"
        hint="${line#*"$TAB"}"
        if [ "$hint" = "$line" ] || [ -z "$hint" ]; then
            printf 'ERROR: строка blocked-commands.list без второй TSV колонки с объяснением: %s\n' "$line" >&2
            exit 2
        fi
        if printf '%s' "$cmd_text" | grep -iEq -- "$rx" 2>/dev/null; then
            printf 'BLOCKED: команда заблокирована стоп-листом guard-result. Причина и альтернатива: %s\n' "$hint" >&2
            exit 1
        fi
    done < "$blist"
    printf 'OK: команда не попадает под стоп-лист blocked-commands.list\n'
    exit 0
fi

# Режим --check
if [ ! -f "$snap_file" ] || [ ! -r "$snap_file" ]; then
    printf 'ERROR: снапшот не найден: %s. Исправление: сначала выполни guard-result.sh --init <файл> в начале задачи.\n' "$snap_file" >&2
    exit 2
fi

first_line="$(head -n 1 "$snap_file")"
case "$first_line" in
    root"$TAB"*) snap_root="${first_line#*"$TAB"}" ;;
    *) printf 'ERROR: файл снапшота повреждён (нет строки root): %s\n' "$snap_file" >&2; exit 2 ;;
esac
[ -n "$snap_root" ] && [ -d "$snap_root" ] || { printf 'ERROR: каталог проекта из снапшота не существует: %s\n' "$snap_root" >&2; exit 2; }
snap_root="$(cd "$snap_root" && pwd -P)"

if [ -n "$root_arg" ]; then
    req_root="$(canonical_root "$root_arg")"
    [ "$req_root" = "$snap_root" ] || { printf 'ERROR: --root (%s) не совпадает с корнем снапшота (%s)\n' "$req_root" "$snap_root" >&2; exit 2; }
fi

plist="$config_dir/protected-paths.list"
tlist="$config_dir/test-dirs.list"
if [ ! -f "$plist" ] || [ ! -r "$plist" ]; then
    printf 'ERROR: protected-paths.list не найден или не читается: %s (без него нельзя проверить защищённые пути). Создай файл (хотя бы с комментариями) или укажи --config-dir.\n' "$plist" >&2
    exit 2
fi
if [ "$lock_tests" -eq 1 ] && { [ ! -f "$tlist" ] || [ ! -r "$tlist" ]; }; then
    printf 'ERROR: указан --lock-tests, но test-dirs.list не найден или не читается: %s\n' "$tlist" >&2
    exit 2
fi

# Валидация regex защищённых путей до сравнения.
while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|\#*) continue ;; esac
    rx="${line%%"$TAB"*}"
    hint="${line#*"$TAB"}"
    if [ "$hint" = "$line" ] || [ -z "$hint" ]; then
        printf 'ERROR: protected-paths.list требует 2 TSV колонки (regex<TAB>подсказка): строка «%s»\n' "$line" >&2
        exit 2
    fi
    validate_regex "$rx" "protected-paths.list"
done < "$plist"

mktmp
tail -n +2 "$snap_file" > "$TMP_DIR/prev.map"
build_manifest "$snap_root" > "$TMP_DIR/cur.map"

awk '
    NR==FNR { i=index($0, "\t"); if (i>0) prev[substr($0, i+1)] = substr($0, 1, i-1); next }
    { i=index($0, "\t"); if (i>0) cur[substr($0, i+1)] = substr($0, 1, i-1) }
    END {
        for (p in prev) { ch = (p in cur) ? cur[p] : "ABSENT"; if (prev[p] != ch) print p }
        for (p in cur) if (!(p in prev)) print p
    }
' "$TMP_DIR/prev.map" "$TMP_DIR/cur.map" > "$TMP_DIR/diff.txt"

# Файл самого снапшота (если он внутри проекта) не считаем нарушением самого себя.
snap_abs="$(cd "$(dirname -- "$snap_file")" && pwd -P)/$(basename -- "$snap_file")"
snap_rel=""
case "$snap_abs" in "$snap_root"/*) snap_rel="${snap_abs#"$snap_root"/}" ;; esac

violations=0
checked_changes=0
while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    if [ -n "$snap_rel" ] && [ "$rel" = "$snap_rel" ]; then
        continue
    fi
    checked_changes=$((checked_changes + 1))

    while IFS= read -r pline || [ -n "$pline" ]; do
        pline="${pline%$'\r'}"
        case "$pline" in ''|\#*) continue ;; esac
        prx="${pline%%"$TAB"*}"
        phint="${pline#*"$TAB"}"
        if printf '%s' "$rel" | grep -Eq -- "$prx" 2>/dev/null; then
            printf 'ERROR [protected] путь «%s» изменён с начала задачи (сработал шаблон %s). Правильный способ: %s\n' "$rel" "$prx" "$phint" >&2
            violations=$((violations + 1))
            break
        fi
    done < "$plist"

    if [ "$lock_tests" -eq 1 ] && [ -f "$tlist" ]; then
        while IFS= read -r tdir || [ -n "$tdir" ]; do
            tdir="${tdir%$'\r'}"
            case "$tdir" in ''|\#*) continue ;; esac
            tdir="${tdir#./}"; tdir="${tdir%/}"
            [ -n "$tdir" ] || continue
            case "$rel" in
                "$tdir"/*)
                    printf 'ERROR [tests-locked] файл теста «%s» изменён в режиме --lock-tests (каталог %s). При исправлении кода тесты заблокированы, чтобы нельзя было «починить» проверку правкой теста. Исправление: верни тест к исходному состоянию; написание или правка тестов выполняется отдельной задачей с явным разрешением.\n' "$rel" "$tdir" >&2
                    violations=$((violations + 1))
                    break ;;
            esac
        done < "$tlist"
    fi
done < "$TMP_DIR/diff.txt"

if [ "$violations" -gt 0 ]; then
    printf 'FAIL: guard-result нашёл нарушений границ/защищённых путей — %s (всего затронуто файлов относительно снапшота: %s). Отмени запрещённые правки, не ослабляя список защиты.\n' "$violations" "$checked_changes" >&2
    exit 1
fi

printf 'OK: guard-result — защищённые пути и (при включённом флаге) тесты не тронуты (затронуто файлов вне защиты: %s)\n' "$checked_changes"
exit 0
