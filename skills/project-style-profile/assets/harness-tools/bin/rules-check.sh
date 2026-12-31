#!/usr/bin/env bash
# Проверка кодовых правил (rules.list) и направления зависимостей/импортов (deps-rules.list) по regex.
# Форматы TSV (6 колонок через один таб; внутри полей табы недопустимы):
#   rules.list:      id <TAB> regex_ERE <TAB> glob_файлов <TAB> пример_нарушения <TAB> пример_верного_кода <TAB> сообщение_с_исправлением
#   deps-rules.list: id <TAB> путь_слоя_в_проекте <TAB> regex_импорта_ERE <TAB> пример_плохого_импорта <TAB> пример_разрешённого_импорта <TAB> сообщение_с_исправлением
# Колонки sample_* в обычном прогоне не используются — их читает self-test.sh для проверки самих правил.
# Использование:
#   bash rules-check.sh [--root DIR] [--config-dir DIR] [--rule-id ID | --deps-id ID] [--file ПУТЬ_К_ОДНОМУ_ФАЙЛУ] [--max-findings N]
# Коды возврата: 0 — нарушений не найдено, 1 — найдены нарушения, 2 — ошибка аргументов или конфига (битый regex, не 6 колонок).
set -eu
set -o pipefail

usage() {
    cat <<'EOF'
Использование: bash rules-check.sh [опции]
  --root DIR          корень проверяемого дерева (по умолчанию текущий каталог; относительно него ищутся файлы и пути слоёв)
  --config-dir DIR    каталог с rules.list и deps-rules.list (по умолчанию каталог самого скрипта)
  --rule-id ID        проверить ТОЛЬКО одно правило из rules.list (используется self-test.sh)
  --deps-id ID        проверить ТОЛЬКО одно правило из deps-rules.list (используется self-test.sh)
  --file FILE         проверить один указанный файл вместо обхода по glob/пути слоя (для self-test и точечной проверки)
  --max-findings N    не печатать больше N находок в stdout/stderr (по умолчанию 30, чтобы не переполнять контекст)
  -h, --help          показать справку

Коды возврата: 0 — нарушений нет, 1 — найдены нарушения, 2 — неверные аргументы или конфиг.
EOF
}

root="."
config_dir=""
rule_id=""
deps_id=""
single_file=""
max_findings=30

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --root)
            [ "$#" -ge 2 ] || { printf 'ERROR: --root требует каталог\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверное значение --root\n' >&2; exit 2 ;; esac
            root="$2"; shift 2 ;;
        --config-dir)
            [ "$#" -ge 2 ] || { printf 'ERROR: --config-dir требует каталог\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: неверное значение --config-dir\n' >&2; exit 2 ;; esac
            config_dir="$2"; shift 2 ;;
        --rule-id)
            [ "$#" -ge 2 ] || { printf 'ERROR: --rule-id требует ID\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: пустой --rule-id\n' >&2; exit 2 ;; esac
            rule_id="$2"; shift 2 ;;
        --deps-id)
            [ "$#" -ge 2 ] || { printf 'ERROR: --deps-id требует ID\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: пустой --deps-id\n' >&2; exit 2 ;; esac
            deps_id="$2"; shift 2 ;;
        --file)
            [ "$#" -ge 2 ] || { printf 'ERROR: --file требует путь к файлу\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: пустой --file\n' >&2; exit 2 ;; esac
            single_file="$2"; shift 2 ;;
        --max-findings)
            [ "$#" -ge 2 ] || { printf 'ERROR: --max-findings требует число\n' >&2; exit 2; }
            case "$2" in ''|*[!0-9]*) printf 'ERROR: --max-findings должен быть положительным целым числом\n' >&2; exit 2 ;; esac
            max_findings="$2"
            [ "$max_findings" -ge 1 ] || { printf 'ERROR: --max-findings >= 1\n' >&2; exit 2; }
            shift 2 ;;
        *) printf 'ERROR: неизвестный аргумент: %s\n' "$1" >&2; exit 2 ;;
    esac
done

if [ -n "$rule_id" ] && [ -n "$deps_id" ]; then
    printf 'ERROR: --rule-id и --deps-id нельзя передавать вместе\n' >&2
    exit 2
fi

case "$root" in -*) root="./$root" ;; esac
[ -d "$root" ] || { printf 'ERROR: каталог --root не найден: %s\n' "$root" >&2; exit 2; }
root="$(cd "$root" && pwd -P)"

if [ -n "$single_file" ]; then
    case "$single_file" in -*) single_file="./$single_file" ;; esac
    case "$single_file" in
        /*) resolved_single="$single_file" ;;
        *) resolved_single="$root/$single_file" ;;
    esac
    if [ ! -f "$resolved_single" ] || [ ! -r "$resolved_single" ]; then
        printf 'ERROR: --file не существует, не является обычным файлом или не читается: %s (относительно --root %s)\n' "$single_file" "$root" >&2
        exit 2
    fi
fi

script_dir="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [ -z "$config_dir" ]; then
    config_dir="$script_dir"
else
    case "$config_dir" in -*) config_dir="./$config_dir" ;; esac
fi
[ -d "$config_dir" ] || { printf 'ERROR: каталог --config-dir не найден: %s\n' "$config_dir" >&2; exit 2; }
config_dir="$(cd "$config_dir" && pwd -P)"

TAB="$(printf '\t')"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rules-check.XXXXXX")" || { printf 'ERROR: mktemp failed\n' >&2; exit 1; }
cleanup() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        find "$TMP_DIR" -type f -exec rm -f {} + 2>/dev/null || true
        rmdir "$TMP_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

total_findings=0
printed_findings=0
rules_checked=0
stale_warnings=0

validate_regex() {
    local vr_rx="$1" vr_owner="$2" rc=0
    if [ -z "$vr_rx" ]; then
        printf 'ERROR: пустой regex в записи «%s»\n' "$vr_owner" >&2
        exit 2
    fi
    printf 'probe line\n' | grep -E -- "$vr_rx" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -gt 1 ]; then
        printf 'ERROR: некорректный ERE regex в записи «%s»: %s\n' "$vr_owner" "$vr_rx" >&2
        exit 2
    fi
}

# Сканирует список файлов (по одному пути на строку во входном файле $1) по regex $2 и сообщению $3, правилу $4 (id).
scan_file_list() {
    local fl_list="$1" fl_rx="$2" fl_msg="$3" fl_id="$4"
    local f rel mfile rc mline lno
    while IFS= read -r f || [ -n "$f" ]; do
        [ -n "$f" ] || continue
        [ -f "$f" ] || continue
        mfile="$TMP_DIR/matches-$rules_checked.txt"
        rc=0
        grep -InE -- "$fl_rx" "$f" > "$mfile" 2>/dev/null || rc=$?
        if [ "$rc" -gt 1 ]; then
            printf 'ERROR: ошибка чтения файла при проверке (%s): %s\n' "$fl_id" "$f" >&2
            exit 2
        fi
        if [ -s "$mfile" ]; then
            while IFS= read -r mline || [ -n "$mline" ]; do
                [ -n "$mline" ] || continue
                total_findings=$((total_findings + 1))
                lno="${mline%%:*}"
                if [ "$printed_findings" -lt "$max_findings" ]; then
                    case "$f" in
                        "$root"/*) rel="${f#"$root"/}" ;;
                        *) rel="$f" ;;
                    esac
                    printf 'ERROR [%s] %s:%s — %s\n' "$fl_id" "$rel" "$lno" "$fl_msg" >&2
                    printed_findings=$((printed_findings + 1))
                fi
            done < "$mfile"
        fi
        rm -f "$mfile" 2>/dev/null || true
    done < "$fl_list"
}

check_single_rule_line() {
    # Разбирает TSV строку rules.list на 6 колонок и проверяет одно правило.
    local line="$1" src_label="$2"
    local f1 rest f2 f3 f4 f5 f6 i
    rest="$line"
    local fields_ok=1
    for i in 1 2 3 4 5; do
        case "$rest" in
            *"$TAB"*) ;;
            *) fields_ok=0; break ;;
        esac
        rest="${rest#*"$TAB"}"
    done
    if [ "$fields_ok" -eq 0 ]; then
        printf 'ERROR: строка %s должна содержать ровно 6 колонок через табуляцию (TSV): %s\n' "$src_label" "$line" >&2
        exit 2
    fi
    # Повторный разбор с сохранением колонок
    rest="$line"
    f1="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f2="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f3="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f4="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f5="${rest%%"$TAB"*}"; f6="${rest#*"$TAB"}"
    case "$f6" in
        *"$TAB"*)
            printf 'ERROR: больше 6 колонок (табулятор внутри текста) в строке %s: %s\n' "$src_label" "$f1" >&2
            exit 2 ;;
    esac
    if [ -z "$f1" ] || [ -z "$f3" ] || [ -z "$f6" ]; then
        printf 'ERROR: в rules.list у правила «%s» пустые id, glob или сообщение исправления (колонки 1, 3, 6 обязательны)\n' "$src_label" >&2
        exit 2
    fi
    validate_regex "$f2" "$f1"
    rules_checked=$((rules_checked + 1))

    local flist="$TMP_DIR/files-$rules_checked.txt"
    if [ -n "$single_file" ]; then
        case "$single_file" in
            /*) printf '%s\n' "$single_file" > "$flist" ;;
            *) printf '%s/%s\n' "$root" "$single_file" > "$flist" ;;
        esac
    else
        if ! (cd "$root" && find . \( -name .git -o -name node_modules -o -name vendor -o -name .venv -o -name venv -o -name __pycache__ -o -name target -o -name dist -o -name build \) -prune -o -type f -name "$f3" -print) > "$TMP_DIR/raw_find-$rules_checked.txt" 2>/dev/null; then
            printf 'ERROR: ошибка обхода файлов (find) в --root %s — проверь права доступа к каталогам\n' "$root" >&2
            exit 2
        fi
        if [ ! -s "$TMP_DIR/raw_find-$rules_checked.txt" ]; then
            printf 'WARN: правило %s: glob «%s» не нашёл ни одного файла в %s (проверь шаблон имени файла — glob матчит только basename)\n' "$f1" "$f3" "$root" >&2
        fi
        awk -v r="$root" '{p=$0; sub(/^\.\//, "", p); printf "%s/%s\n", r, p}' "$TMP_DIR/raw_find-$rules_checked.txt" > "$flist"
    fi
    scan_file_list "$flist" "$f2" "$f6" "$f1"
}

check_deps_line() {
    local line="$1" src_label="$2"
    local rest f1 f2 f3 f4 f5 f6 i fields_ok=1
    rest="$line"
    for i in 1 2 3 4 5; do
        case "$rest" in *"$TAB"*) ;; *) fields_ok=0; break ;; esac
        rest="${rest#*"$TAB"}"
    done
    if [ "$fields_ok" -eq 0 ]; then
        printf 'ERROR: строка deps-rules.list должна содержать ровно 6 колонок через табуляцию: %s\n' "$line" >&2
        exit 2
    fi
    rest="$line"
    f1="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f2="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f3="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f4="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    f5="${rest%%"$TAB"*}"; f6="${rest#*"$TAB"}"
    case "$f6" in *"$TAB"*) printf 'ERROR: больше 6 колонок в deps-rules.list у «%s»\n' "$f1" >&2; exit 2 ;; esac
    if [ -z "$f1" ] || [ -z "$f2" ] || [ -z "$f6" ]; then
        printf 'ERROR: в deps-rules.list у «%s» пустые id, путь слоя (колонка 2) или сообщение исправления (колонка 6)\n' "$src_label" >&2
        exit 2
    fi
    validate_regex "$f3" "$f1"
    local flist="$TMP_DIR/files-$rules_checked.txt"
    if [ -n "$single_file" ]; then
        rules_checked=$((rules_checked + 1))
        case "$single_file" in
            /*) printf '%s\n' "$single_file" > "$flist" ;;
            *) printf '%s/%s\n' "$root" "$single_file" > "$flist" ;;
        esac
    else
        local target="$root/$f2"
        if [ -d "$target" ]; then
            rules_checked=$((rules_checked + 1))
            if ! (cd "$target" && find . \( -name .git -o -name node_modules -o -name vendor -o -name .venv -o -name venv -o -name __pycache__ -o -name target -o -name dist -o -name build \) -prune -o -type f ! -name '*.md' ! -name '*.lock' -print) | awk -v r="$target" '{p=$0; sub(/^\.\//, "", p); printf "%s/%s\n", r, p}' > "$flist"; then
                printf 'ERROR: ошибка обхода файлов слоя %s (find) — проверь права доступа\n' "$target" >&2
                exit 2
            fi
        elif [ -f "$target" ]; then
            rules_checked=$((rules_checked + 1))
            printf '%s\n' "$target" > "$flist"
        else
            printf 'WARN: каталог/файл слоя из deps-rules.list не найден в проекте: %s (правило %s пропущено — проверь актуальность слоёв)\n' "$f2" "$f1" >&2
            stale_warnings=$((stale_warnings + 1))
            return 0
        fi
    fi
    scan_file_list "$flist" "$f3" "$f6" "$f1"
}

# Если задан --rule-id или --deps-id, проверяем только выбранное правило (изоляция для self-test).
if [ -n "$rule_id" ]; then
    rlist="$config_dir/rules.list"
    [ -f "$rlist" ] && [ -r "$rlist" ] || { printf 'ERROR: rules.list не найден или не читается: %s\n' "$rlist" >&2; exit 2; }
    found=0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        stripped="${line#"${line%%[![:space:]]*}"}"
        case "$stripped" in ''|'#'*) continue ;; esac
        case "$line" in "$rule_id$TAB"*) check_single_rule_line "$line" "rules.list"; found=1 ;; esac
    done < "$rlist"
    [ "$found" -eq 1 ] || { printf 'ERROR: правило с id «%s» не найдено в %s\n' "$rule_id" "$rlist" >&2; exit 2; }
elif [ -n "$deps_id" ]; then
    dlist="$config_dir/deps-rules.list"
    [ -f "$dlist" ] && [ -r "$dlist" ] || { printf 'ERROR: deps-rules.list не найден или не читается: %s\n' "$dlist" >&2; exit 2; }
    found=0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        stripped="${line#"${line%%[![:space:]]*}"}"
        case "$stripped" in ''|'#'*) continue ;; esac
        case "$line" in "$deps_id$TAB"*) check_deps_line "$line" "deps-rules.list"; found=1 ;; esac
    done < "$dlist"
    [ "$found" -eq 1 ] || { printf 'ERROR: правило зависимостей с id «%s» не найдено в %s\n' "$deps_id" "$dlist" >&2; exit 2; }
else
    rlist="$config_dir/rules.list"
    dlist="$config_dir/deps-rules.list"
    for req in "$rlist" "$dlist"; do
        if [ ! -f "$req" ]; then
            printf 'ERROR: файл конфигурации не найден: %s (отсутствие файла — ошибка конфигурации, код 2; пустой файл с комментариями допустим). Создай его через init-harness.sh.\n' "$req" >&2
            exit 2
        fi
        if [ ! -r "$req" ]; then
            printf 'ERROR: файл конфигурации не читается (права доступа): %s\n' "$req" >&2
            exit 2
        fi
    done
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        stripped="${line#"${line%%[![:space:]]*}"}"
        case "$stripped" in ''|'#'*) continue ;; esac
        check_single_rule_line "$line" "rules.list"
    done < "$rlist"
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        stripped="${line#"${line%%[![:space:]]*}"}"
        case "$stripped" in ''|'#'*) continue ;; esac
        check_deps_line "$line" "deps-rules.list"
    done < "$dlist"
fi

if [ "$total_findings" -gt 0 ]; then
    if [ "$total_findings" -gt "$printed_findings" ]; then
        printf '... ещё %s нарушений скрыто (--max-findings=%s)\n' "$((total_findings - printed_findings))" "$max_findings" >&2
    fi
    printf 'FAIL: rules-check нашёл нарушений — %s (проверено правил: %s). Исправляй код по подсказкам в сообщениях; не ослабляй regex правила ради прохождения.\n' "$total_findings" "$rules_checked" >&2
    exit 1
fi

printf 'OK: rules-check — нарушений не найдено (проверено правил: %s, пропущено устаревших путей слоёв: %s)\n' "$rules_checked" "$stale_warnings"
exit 0
