#!/usr/bin/env bash
# Read-only проверка профиля (PROJECT_STYLE_PROFILE.md) (+ опциональная фиксация снапшота границ).
# #   scripts/verify-profile.sh path/to/PROJECT_STYLE_PROFILE.md [--project-root DIR] [--check-snapshot FILE]
#   scripts/verify-profile.sh --save-snapshot FILE [--project-root DIR]
# Зависимости: bash (3.2+), grep, sed, awk, find, xargs, sort, cksum (git не обязателен для проверки границ).
# Побочные эффекты:
#   - проверка индекса (в т.ч. с --check-snapshot) только читает проект; временные файлы удаляются автоматически;
#   - --save-snapshot перезаписывает файл снапшота по пути FILE (родительский каталог должен существовать),
#     файлы проекта не меняет; рекомендуется указывать FILE вне репозитория.
set -eu
set -o pipefail

TAB="$(printf '\t')"
TMP_ROOT=""
cleanup_tmp() {
    if [ -n "$TMP_ROOT" ] && [ -d "$TMP_ROOT" ]; then
        find "$TMP_ROOT" -type f -exec rm -f {} + 2>/dev/null || true
        rmdir "$TMP_ROOT" 2>/dev/null || true
    fi
}
trap cleanup_tmp EXIT

ensure_tmp_root() {
    if [ -z "$TMP_ROOT" ] || [ ! -d "$TMP_ROOT" ]; then
        TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/verify-skill.XXXXXX")" || {
            printf 'ERROR: не удалось создать временный каталог\n' >&2
            exit 1
        }
    fi
}

usage() {
    cat <<'EOF'
Использование:
  bash scripts/verify-profile.sh path/to/PROJECT_STYLE_PROFILE.md [--project-root DIR] [--check-snapshot FILE]
      Проверяет шапку, разделы, правила кода (поля Правило/Пример/Антипример и существование пути в «Пример»
      относительно корня проекта — в индексе или в кусках с правилами), относительные ссылки в индексе и
      кусках NN-*.md, заглушки в них, AGENTS.snippet.md (маркеры START/END и ссылку на этот индекс) и
      отсутствие файла журнала изменений в каталоге профиля (если профиль не в корне проекта).
      С --check-snapshot FILE дополнительно проверяет по контентному снапшоту начала работы, что не менялся
      AGENTS.md (включая закоммиченные правки, удаления и переносы) и не менялись/не создавались/не удалялись
      файлы вне каталога профиля. В манифест снапшота не входят .git и каталоги зависимостей/сборки
      (node_modules, vendor, .venv, venv, __pycache__, target, dist, build) на любой глубине; файлы,
      игнорируемые .gitignore, в остальных каталогах учитываются. Имена файлов с символом перевода строки
      \n в проверке границ не поддерживаются. Проверка симлинков как отдельных объектов не входит (учитываются
      обычные файлы).

  bash scripts/verify-profile.sh --save-snapshot FILE [--project-root DIR]
      Сохраняет снапшот содержимого файлов проекта в файл FILE (делать ДО правок агента; FILE лучше указывать
      вне репозитория). FILE не должен быть каталогом; родительский каталог должен существовать.

  Если рядом с индексом создан каталог набора harness/ (есть harness/self-test.sh), скрипт также проверяет наличие
  заполненных HARNESS.md (без токенов шаблона и TODO) и HARNESS.snippet.md и запускает self-test.sh набора
  (его фикстуры создаются во временном каталоге вне проекта и удаляются автоматически).

  --project-root DIR — корень целевого проекта (относительно него проверяются пути «Пример» и ссылка сниппета;
      для снапшота приводится к git-корню репозитория, если DIR внутри git); если не передан — берётся корень
      снапшота (--check-snapshot) или git-корень каталога профиля.
  Коды возврата: 0 — проверки пройдены (WARN допустимы), 1 — ошибки проверки или сбой среды, 2 — неверные аргументы CLI.
EOF
}

fail_arg() {
    printf 'ERROR: %s\n' "$1" >&2
    usage >&2
    exit 2
}

to_dot_path() {
    case "$1" in
        -*) printf './%s' "$1" ;;
        *) printf '%s' "$1" ;;
    esac
}

is_git_dir() {
    git -C "$1" rev-parse --show-toplevel >/dev/null 2>&1
}

canonical_git_or_phys_root() {
    # Для каталога в git — канонический верхний каталог git-репозитория, иначе канонический путь каталога.
    local cg_d="$1" cg_r
    [ -d "$cg_d" ] || return 1
    cg_r="$(cd "$cg_d" && pwd -P)" || return 1
    if is_git_dir "$cg_r"; then
        cg_r="$(git -C "$cg_r" rev-parse --show-toplevel)" || return 1
        cg_r="$(cd "$cg_r" && pwd -P)" || return 1
    fi
    printf '%s' "$cg_r"
}

build_manifest() {
    # Печатает строки "<hash>\t<относительный путь>" для всех обычных файлов проекта, кроме .git и тяжёлых каталогов.
    # Хеш считается пачками cksum через xargs внутри каталога проекта — быстро и без тысяч процессов.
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
                crc = $1; sz = $2
                line = $0
                sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+/, "", line)
                sub(/^\.\//, "", line)
                printf "%s:%s\t%s\n", crc, sz, line
            }
        '
    )
}

strip_fences() {
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*```/ || /^[[:space:]]*~~~/ { inf = !inf; next }
        !inf { print }
    ' < "$1"
}

extract_links() {
    # Извлекает URL из Markdown-ссылок ](...) с учётом <...>, скобок и пробелов в пути и пропуском текста title.
    awk '
    {
        s = $0
        while (match(s, /[]][(]/)) {
            r = substr(s, RSTART + 2)
            sub(/^[ \t]+/, "", r)
            n = length(r)
            depth = 1; out = ""; in_title = 0; angle = 0; quote = ""; endpos = 0; start_i = 1
            if (substr(r, 1, 1) == "<") { angle = 1; start_i = 2 }
            for (i = start_i; i <= n; i++) {
                ch = substr(r, i, 1)
                if (quote != "") {
                    if (ch == "\\") { i++; continue }
                    if (ch == quote) quote = ""
                    continue
                }
                if (angle) {
                    if (ch == ">") { angle = 0; in_title = 1 } else { out = out ch }
                    continue
                }
                if ((ch == "\"" || ch == "\x27") && in_title) { quote = ch; continue }
                if (ch == "(") { depth++; if (!in_title) out = out ch; continue }
                if (ch == ")") {
                    depth--
                    if (depth == 0) { endpos = i; break }
                    if (!in_title) out = out ch
                    continue
                }
                if ((ch == " " || ch == "\t") && depth == 1) { in_title = 1; continue }
                if (!in_title) out = out ch
            }
            if (endpos > 0) {
                if (out != "") print out
                s = substr(r, endpos + 1)
            } else {
                break
            }
        }
    }'
}

check_links_in_file() {
    local cl_clean="$1" cl_real="$2" cl_base cl_raw cl_path
    cl_base="$(dirname -- "$cl_real")"
    while IFS= read -r cl_raw || [ -n "$cl_raw" ]; do
        cl_raw="${cl_raw%$'\r'}"
        [ -n "$cl_raw" ] || continue
        case "$cl_raw" in
            ''|'#'*|http://*|https://*|mailto:*|ftp://*|//*|/*) continue ;;
        esac
        cl_path="${cl_raw%%#*}"
        cl_path="${cl_path//%20/ }"
        [ -n "$cl_path" ] || continue
        if [ ! -e "$cl_base/$cl_path" ]; then
            fail "битая ссылка в $(basename -- "$cl_real"): $cl_raw. Исправление: исправь путь относительно файла $(basename -- "$cl_real") или убери ссылку на несуществующий файл/кусок."
        fi
    done < <(extract_links < "$cl_clean")
}

relative_to_root_path() {
    # Чистый пересчёт относительного пути через awk без внешних зависимостей (работает и на macOS/BSD, и на GNU).
    awk -v b="$1" -v t="$2" 'BEGIN {
        sub(/\/+$/, "", b); sub(/\/+$/, "", t)
        nb = split(b, ba, "/"); nt = split(t, ta, "/"); i = 1
        while (i <= nb && i <= nt && ba[i] == ta[i]) i++
        n = 0
        for (j = i; j <= nb; j++) seg[++n] = ".."
        for (j = i; j <= nt; j++) seg[++n] = ta[j]
        for (j = 1; j <= n; j++) printf "%s%s", (j > 1 ? "/" : ""), seg[j]
        if (n == 0) printf "."
        printf "\n"
    }'
}

index=""
project_root_arg=""
has_project_root_arg=0
save_snap=""
check_snap=""
has_check_snap=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [ "$#" -gt 0 ]; do
                if [ -n "$index" ]; then
                    fail_arg "ожидается не более одного позиционного пути к файлу индекса (лишний: $1)"
                fi
                index="$1"
                shift
            done
            ;;
        --project-root)
            [ "$#" -ge 2 ] || fail_arg "флаг --project-root требует непустой путь к каталогу"
            case "$2" in ''|--*) fail_arg "флаг --project-root требует путь, а не пустую строку или следующий флаг ('$2')" ;; esac
            project_root_arg="$2"
            has_project_root_arg=1
            shift 2
            ;;
        --save-snapshot)
            [ "$#" -ge 2 ] || fail_arg "флаг --save-snapshot требует непустой путь к файлу снапшота"
            case "$2" in ''|--*) fail_arg "флаг --save-snapshot требует путь, а не пустую строку или следующий флаг ('$2')" ;; esac
            save_snap="$2"
            shift 2
            ;;
        --check-snapshot)
            [ "$#" -ge 2 ] || fail_arg "флаг --check-snapshot требует непустой путь к файлу снапшота"
            case "$2" in ''|--*) fail_arg "флаг --check-snapshot требует путь, а не пустую строку или следующий флаг ('$2')" ;; esac
            check_snap="$2"
            has_check_snap=1
            shift 2
            ;;
        -*)
            fail_arg "неизвестный флаг или аргумент с ведущим дефисом: '$1' (для файла с именем на дефис укажи ./имя или используй --)"
            ;;
        *)
            if [ -n "$index" ]; then
                fail_arg "ожидается один путь к файлу индекса, получен лишний аргумент: $1"
            fi
            index="$1"
            shift
            ;;
    esac
done

if [ "$has_project_root_arg" -eq 1 ]; then
    project_root_arg="$(to_dot_path "$project_root_arg")"
    [ -d "$project_root_arg" ] || fail_arg "каталог из --project-root не найден: $project_root_arg"
fi
save_snap="$(to_dot_path "$save_snap")"
check_snap="$(to_dot_path "$check_snap")"
index="$(to_dot_path "$index")"

# Общая функция определения корня для снапшота (используется и при сохранении, и при проверке).
resolve_boundary_root() {
    local rb_arg="$1" rb_default="$2"
    if [ -n "$rb_arg" ]; then
        canonical_git_or_phys_root "$rb_arg"
    elif [ -n "$rb_default" ]; then
        printf '%s' "$rb_default"
    else
        canonical_git_or_phys_root "$(pwd -P)"
    fi
}

if [ -n "$save_snap" ]; then
    if [ -n "$index" ] || [ "$has_check_snap" -eq 1 ]; then
        fail_arg "--save-snapshot нельзя сочетать с проверкой индекса или --check-snapshot"
    fi
    if [ -d "$save_snap" ]; then
        fail_arg "--save-snapshot ожидает путь к файлу, но указан существующий каталог: $save_snap"
    fi
    snap_parent="$(dirname -- "$save_snap")"
    [ -d "$snap_parent" ] || fail_arg "родительский каталог для файла снапшота не существует: $snap_parent"

    root="$(resolve_boundary_root "$project_root_arg" "")" || fail_arg "не удалось определить корень проекта для снапшота"

    ensure_tmp_root
    tmp_snap="$TMP_ROOT/snapshot.txt"
    printf 'root\t%s\n' "$root" > "$tmp_snap"
    if ! build_manifest "$root" > "$TMP_ROOT/manifest.body"; then
        printf 'ERROR: не удалось построить манифест файлов проекта в %s (ошибка find/cksum).\n' "$root" >&2
        exit 1
    fi
    LC_ALL=C sort "$TMP_ROOT/manifest.body" >> "$tmp_snap"

    snap_dest_abs="$(cd "$snap_parent" && pwd -P)/$(basename -- "$save_snap")"
    ( umask 077; cat "$tmp_snap" > "$snap_dest_abs" ) || {
        printf 'ERROR: не удалось записать файл снапшота: %s\n' "$snap_dest_abs" >&2
        exit 1
    }
    printf 'OK: снапшот состояния сохранён в %s (корень: %s)\n' "$snap_dest_abs" "$root"
    exit 0
fi

if [ -z "$index" ]; then
    fail_arg "не указан путь к файлу индекса (или используй --save-snapshot FILE)"
fi

if [ ! -f "$index" ]; then
    printf 'ERROR: файл не найден: %s\nИсправление: передай существующий путь к индексу (по умолчанию .kilo/project-style-profile/PROJECT_STYLE_PROFILE.md).\n' "$index" >&2
    exit 1
fi

dir="$(dirname -- "$index")"
index_name="$(basename -- "$index")"
canon_dir="$(cd "$dir" && pwd -P)"
index_canon="$canon_dir/$index_name"

errors=0
warnings=0

fail() {
    printf 'ERROR: %s\n' "$1" >&2
    errors=$((errors + 1))
}

warn() {
    printf 'WARN: %s\n' "$1" >&2
    warnings=$((warnings + 1))
}

# Чтение снапшота (если передан) — корень снапшота задаёт базу проекта для границ и путей примеров.
snap_root=""
snap_file_ok=0
if [ "$has_check_snap" -eq 1 ]; then
    if [ ! -f "$check_snap" ]; then
        fail "файл снапшота не найден: $check_snap. Исправление: сними снапшот ДО начала правок командой --save-snapshot и передай этот файл."
    else
        snap_first_line="$(head -n 1 "$check_snap")"
        case "$snap_first_line" in
            root"$TAB"*) snap_root="${snap_first_line#*"$TAB"}" ;;
        esac
        if [ -z "$snap_root" ] || [ ! -d "$snap_root" ]; then
            fail "снапшот повреждён или каталог проекта из него больше не существует: $check_snap. Исправление: пересоздай снапшот флагом --save-snapshot."
            snap_root=""
        else
            snap_root="$(cd "$snap_root" && pwd -P)"
            snap_file_ok=1
            if [ "$has_project_root_arg" -eq 1 ]; then
                req_norm_root="$(canonical_git_or_phys_root "$project_root_arg")"
                if [ "$req_norm_root" != "$snap_root" ]; then
                    fail "корень снапшота ($snap_root) не совпадает с корнем --project-root ($req_norm_root). Исправление: снимай снапшот и проверяй с тем же --project-root и для того же проекта."
                fi
            fi
        fi
    fi
fi

# Корень для проверки путей «Пример» и относительных ссылок сниппета:
# 1) явный --project-root (физический каталог, который пользователь назвал корнем проекта);
# 2) корень снапшота (если снапшот корректно прочитан);
# 3) git-корень каталога индекса.
project_root=""
if [ "$has_project_root_arg" -eq 1 ]; then
    project_root="$(cd "$project_root_arg" && pwd -P)"
elif [ -n "$snap_root" ]; then
    project_root="$snap_root"
elif is_git_dir "$canon_dir"; then
    project_root="$(git -C "$canon_dir" rev-parse --show-toplevel)"
    project_root="$(cd "$project_root" && pwd -P)"
fi

canon_root_for_links="$project_root"
at_project_root=0
if [ -n "$project_root" ] && [ "$canon_dir" = "$project_root" ]; then
    at_project_root=1
fi

ensure_tmp_root
clean_index="$TMP_ROOT/clean-index.md"
strip_fences "$index" > "$clean_index"

# 1. Шапка и её поля.
if ! grep -qF '<!-- PROJECT-STYLE-PROFILE:HEADER:START -->' "$clean_index"; then
    fail "нет маркера PROJECT-STYLE-PROFILE:HEADER:START. Исправление: скопируй шапку из references/profile-format.md (раздел «Шапка»), включая строки START и END."
fi
if ! grep -qF '<!-- PROJECT-STYLE-PROFILE:HEADER:END -->' "$clean_index"; then
    fail "нет маркера PROJECT-STYLE-PROFILE:HEADER:END. Исправление: добавь закрывающий маркер шапки после поля «Покрытие:»."
fi
for field in 'Дата последнего аудита:' 'HEAD-коммит при последнем аудите:' 'Покрытие:'; do
    if ! grep -qF -- "$field" "$clean_index"; then
        fail "в шапке нет поля «$field». Исправление: добавь «- $field значение» внутрь блока маркеров шапки."
    fi
done

check_heading() {
    local ch_heading="$1" ch_level="$2"
    if grep -qE "^##[[:space:]]+${ch_heading}[[:space:]]*$" "$clean_index"; then
        return 0
    fi
    if [ "$ch_level" = "error" ]; then
        fail "нет раздела «## $ch_heading». Исправление: добавь заголовок «## $ch_heading» на отдельной строке (структура — в references/profile-format.md)."
    else
        warn "нет раздела «## $ch_heading». Рекомендуется добавить заголовок «## $ch_heading» (структура — в references/profile-format.md)."
    fi
}

check_heading 'Назначение проекта' error
check_heading 'Архитектура и слои' error
check_heading 'Правила кода' error
check_heading 'Границы и запреты' error
check_heading 'Покрытие и пробелы' error
check_heading 'Команды проекта' warn

extract_rules_section() {
    awk '
        /^##[[:space:]]+Правила кода[[:space:]]*$/ {in_sec=1; next}
        /^##[[:space:]]+/ {if (in_sec) exit}
        in_sec {print}
    ' < "$1"
}

VR_in_block=0
VR_title=""
VR_has_rule=0
VR_has_example=0
VR_has_anti=0
VR_example_line=""

flush_rule_block() {
    [ "$VR_in_block" -eq 1 ] || return 0
    if [ "$VR_has_rule" -eq 0 ] || [ "$VR_has_example" -eq 0 ] || [ "$VR_has_anti" -eq 0 ]; then
        local miss=""
        [ "$VR_has_rule" -eq 0 ] && miss="${miss} «Правило:»"
        [ "$VR_has_example" -eq 0 ] && miss="${miss} «Пример:»"
        [ "$VR_has_anti" -eq 0 ] && miss="${miss} «Антипример:»"
        fail "у правила «$VR_title» ($VR_source) не хватает полей:$miss. Исправление: оформи правило тремя строками «- Правило: ...», «- Пример: \`путь/к/файлу\`», «- Антипример: ...» (references/profile-format.md, «Формат правила»)."
    fi
    if [ "$VR_has_example" -eq 1 ]; then
        local bt_info bt_count example_path clean_path full_example real_parent pr_clean
        bt_info="$(printf '%s' "$VR_example_line" | awk '{n=0; s=$0; last=""; while (match(s, /`[^`]+`/)) {n++; last=substr(s, RSTART+1, RLENGTH-2); s=substr(s, RSTART+RLENGTH)} if (n==1) printf "%d\t%s", n, last; else printf "%d\t", n}')"
        bt_count="${bt_info%%"$TAB"*}"
        example_path="${bt_info#*"$TAB"}"
        if [ "$bt_count" = "0" ]; then
            fail "у правила «$VR_title» ($VR_source) в поле «Пример» нет пути в обратных кавычках. Исправление: укажи один реальный путь файла в обратных кавычках, например \`pkg/store/store_test.go\`."
        elif [ "$bt_count" != "1" ]; then
            fail "в поле «Пример» правила «$VR_title» ($VR_source) несколько путей в обратных кавычках ($bt_count). По формату правило иллюстрируется одним конкретным файлом. Исправление: оставь один путь к реальному файлу-образцу."
        else
            clean_path="${example_path%%#*}"
            case "$clean_path" in
                http://*|https://*)
                    fail "поле «Пример» правила «$VR_title» содержит URL ('$clean_path'), а должен быть путь к файлу внутри проекта. Исправление: укажи реальный путь файла проекта, иллюстрирующего правило."
                    ;;
                *'*'*|*'<'*|*'>'*)
                    fail "путь в «Примере» правила «$VR_title» не является конкретным файлом: '$clean_path'. Исправление: укажи один реальный путь существующего файла без масок и <...>."
                    ;;
                *)
                    if [ -n "$project_root" ]; then
                        case "$clean_path" in
                            /*) full_example="$clean_path" ;;
                            *) full_example="$project_root/$clean_path" ;;
                        esac
                        if [ ! -e "$full_example" ]; then
                            fail "путь в «Примере» правила «$VR_title» не существует в проекте: '$clean_path' (корень: $project_root). Пример обязан быть реальным файлом проекта (отсутствовать может только «Антипример»). Исправление: замени на существующий файл (проверь через git ls-files) или, если примера нет, не пиши правило — отметь тему в «Покрытие и пробелы»."
                        elif [ ! -f "$full_example" ]; then
                            fail "путь в «Примере» правила «$VR_title» не является обычным файлом (например, это каталог): '$clean_path' (корень: $project_root). Исправление: укажи конкретный файл проекта, а не каталог."
                        else
                            real_parent="$(cd "$(dirname -- "$full_example")" && pwd -P)"
                            pr_clean="$(cd "$project_root" && pwd -P)"
                            case "$real_parent/" in
                                "$pr_clean/"*) ;;
                                *)
                                    fail "файл в «Примере» правила «$VR_title» лежит вне корня проекта: '$clean_path' -> $real_parent (корень проекта: $pr_clean). Исправление: укажи путь к файлу внутри репозитория проекта."
                                    ;;
                            esac
                        fi
                    fi
                    ;;
            esac
        fi
    fi
}

validate_rules_text() {
    local vr_file="$1"
    VR_source="$2"
    VR_in_block=0
    VR_title=""
    VR_has_rule=0
    VR_has_example=0
    VR_has_anti=0
    VR_example_line=""

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            '### '*|'###	'*)
                flush_rule_block
                VR_in_block=1
                VR_title="$(printf '%s' "$line" | sed -E 's/^###[[:space:]]+//')"
                VR_has_rule=0
                VR_has_example=0
                VR_has_anti=0
                VR_example_line=""
                ;;
            *)
                if [ "$VR_in_block" -eq 1 ]; then
                    if printf '%s' "$line" | grep -qE '^[[:space:]]{0,3}[-*+][[:space:]]+\**Правило(\*\*)?:'; then
                        VR_has_rule=1
                    fi
                    if printf '%s' "$line" | grep -qE '^[[:space:]]{0,3}[-*+][[:space:]]+\**Пример(\*\*)?:'; then
                        VR_has_example=1
                        VR_example_line="$line"
                    fi
                    if printf '%s' "$line" | grep -qE '^[[:space:]]{0,3}[-*+][[:space:]]+\**Антипример(\*\*)?:'; then
                        VR_has_anti=1
                    fi
                fi
                ;;
        esac
    done < "$vr_file"
    flush_rule_block
}

if [ -z "$project_root" ]; then
    warn "корень целевого проекта не определён: существование путей в «Пример» не проверялось. Передай --project-root /путь/к/проекту или используй --check-snapshot для проверки путей."
fi

if grep -qE "^##[[:space:]]+Правила кода[[:space:]]*$" "$clean_index"; then
    idx_rules_txt="$TMP_ROOT/idx-rules.md"
    extract_rules_section "$clean_index" > "$idx_rules_txt"

    if grep -qE '^###[[:space:]]+[^#[:space:]]' "$idx_rules_txt"; then
        validate_rules_text "$idx_rules_txt" "индекс"
    else
        # Формат допускает вынос правил в файлы-куски (например 03-code-style.md): проверяем связанные куски.
        extract_links < "$idx_rules_txt" > "$TMP_ROOT/raw_links_idx.txt"
        : > "$TMP_ROOT/linked_clean.txt"
        while IFS= read -r rl || [ -n "$rl" ]; do
            [ -n "$rl" ] || continue
            case "$rl" in http://*|https://*|'#'*|//*|/*) continue ;; esac
            rl="${rl%%#*}"
            rl="${rl//%20/ }"
            case "$rl" in *.md) printf '%s/%s\n' "$dir" "$rl" >> "$TMP_ROOT/linked_clean.txt" ;; esac
        done < "$TMP_ROOT/raw_links_idx.txt"
        for f in "$dir"/[0-9][0-9]-code-style*.md "$dir"/[0-9][0-9]-rules*.md; do
            [ -f "$f" ] && printf '%s\n' "$f" >> "$TMP_ROOT/linked_clean.txt"
        done
        sort -u "$TMP_ROOT/linked_clean.txt" > "$TMP_ROOT/checked_chunks.txt"

        checked_any=0
        chunk_num=0
        while IFS= read -r cf || [ -n "$cf" ]; do
            [ -n "$cf" ] || continue
            [ -f "$cf" ] || continue
            case "$cf" in
                */AGENTS.snippet.md) continue ;;
            esac
            if [ "$(cd "$(dirname -- "$cf")" && pwd -P)" != "$canon_dir" ]; then
                continue
            fi
            if [ "$(cd "$(dirname -- "$cf")" && pwd -P)/$(basename -- "$cf")" = "$index_canon" ]; then
                continue
            fi
            chunk_num=$((chunk_num + 1))
            clean_chunk="$TMP_ROOT/clean-chunk-$chunk_num.md"
            strip_fences "$cf" > "$clean_chunk"
            if grep -qE "^##[[:space:]]+Правила кода[[:space:]]*$" "$clean_chunk"; then
                extract_rules_section "$clean_chunk" > "$TMP_ROOT/chunk_sec-$chunk_num.txt"
            else
                cp "$clean_chunk" "$TMP_ROOT/chunk_sec-$chunk_num.txt"
            fi
            chunk_rules="$TMP_ROOT/chunk_sec-$chunk_num.txt"
            if grep -qE '^###[[:space:]]+[^#[:space:]]' "$chunk_rules"; then
                validate_rules_text "$chunk_rules" "кусок $(basename -- "$cf")"
                checked_any=1
            fi
        done < "$TMP_ROOT/checked_chunks.txt"

        if [ "$checked_any" -eq 0 ]; then
            if [ -z "$(printf '%s' "$idx_rules_txt" | tr -d '[:space:]')" ]; then
                fail "раздел «## Правила кода» пуст и не содержит ни правил «### ...», ни ссылки на кусок с правилами. Исправление: добавь правила с полями Правило/Пример/Антипример или вынеси их в кусок и дай ссылку из этого раздела."
            else
                warn "в разделе «## Правила кода» индекса нет подразделов «### ...» и не найдено кусков с правилами формата «### + 3 поля»: проверь по смыслу, что правила с примерами действительно описаны в указанных файлах."
            fi
        fi
    fi
fi

# Проверка файла-сниппета для AGENTS.md.
snippet="$dir/AGENTS.snippet.md"
if [ ! -f "$snippet" ]; then
    fail "рядом с индексом нет файла AGENTS.snippet.md ($snippet). Исправление: создай AGENTS.snippet.md, записав в него только блок между маркерами PROJECT-STYLE-PROFILE:AGENTS:START и END из assets/agents-snippet.md с подставленным путём к PROJECT_STYLE_PROFILE.md."
else
    clean_snippet="$TMP_ROOT/clean-snippet.md"
    strip_fences "$snippet" > "$clean_snippet"
    if ! grep -qF '<!-- PROJECT-STYLE-PROFILE:AGENTS:START -->' "$clean_snippet"; then
        fail "в AGENTS.snippet.md нет маркера PROJECT-STYLE-PROFILE:AGENTS:START. Исправление: сохрани маркер START в начале блока сниппета."
    fi
    if ! grep -qF '<!-- PROJECT-STYLE-PROFILE:AGENTS:END -->' "$clean_snippet"; then
        fail "в AGENTS.snippet.md нет маркера PROJECT-STYLE-PROFILE:AGENTS:END. Исправление: сохрани закрывающий маркер END в конце блока сниппета."
    fi

    snippet_inner="$TMP_ROOT/snippet-inner.md"
    awk '
        $0 ~ /PROJECT-STYLE-PROFILE:AGENTS:START/ { inside=1; next }
        $0 ~ /PROJECT-STYLE-PROFILE:AGENTS:END/ { inside=0 }
        inside { print }
    ' "$clean_snippet" > "$snippet_inner"

    first_link="$(extract_links < "$snippet_inner" | head -n 1 || true)"
    if [ -z "$first_link" ]; then
        fail "внутри маркеров AGENTS.snippet.md нет Markdown-ссылки на PROJECT_STYLE_PROFILE.md. Исправление: добавь внутри маркеров ссылку на PROJECT_STYLE_PROFILE.md относительно корня проекта."
    else
        link_clean="${first_link//%20/ }"
        link_clean="${link_clean%%#*}"
        link_base="$canon_root_for_links"
        case "$link_clean" in
            ''|http://*|https://*|'#'*)
                fail "ссылка внутри маркеров AGENTS.snippet.md должна быть относительным путём к PROJECT_STYLE_PROFILE.md ('$first_link'). Исправление: укажи относительный путь к индексу от корня проекта."
                ;;
            *)
                if [ -n "$link_base" ] && [ -d "$link_base" ]; then
                    case "$link_clean" in
                        /*) link_target="$link_clean" ;;
                        *) link_target="$link_base/$link_clean" ;;
                    esac
                    expected_rel="$(relative_to_root_path "$link_base" "$index_canon")"
                    if [ ! -f "$link_target" ]; then
                        fail "файл по ссылке из сниппета не существует: '$first_link' (проверялся относительно $link_base). Исправление: укажи в сниппете относительный путь от корня проекта к этому индексу: $expected_rel."
                    else
                        resolved_dir="$(cd "$(dirname -- "$link_target")" && pwd -P)"
                        resolved_file="$resolved_dir/$(basename -- "$link_target")"
                        if [ "$resolved_file" != "$index_canon" ]; then
                            fail "ссылка в сниппете ('$first_link') ведёт не на проверяемый индекс ($resolved_file вместо $index_canon). Исправление: поправь путь в сниппете на $expected_rel."
                        fi
                    fi
                fi
                ;;
        esac
    fi
fi

if [ "$at_project_root" -eq 0 ]; then
    for hist in "$dir"/CHANGELOG.md "$dir"/changelog.md "$dir"/CHANGELOG "$dir"/HISTORY.md; do
        if [ -f "$hist" ]; then
            fail "рядом с профилем в каталоге профиля найден отдельный журнал изменений (CHANGELOG/HISTORY). Исправление: перенеси суть изменений одной строкой в «- Что изменилось:» в шапке индекса и удали отдельный файл журнала скилла (не трогай проектный CHANGELOG вне каталога профиля). См. references/anti-patterns.md (п. 9)."
        fi
    done
fi

owned_files="$TMP_ROOT/owned-files.list"
printf '%s\n' "$index" > "$owned_files"
for chunk in "$dir"/[0-9][0-9]-*.md; do
    [ -f "$chunk" ] || continue
    if [ "$(cd "$(dirname -- "$chunk")" && pwd -P)/$(basename -- "$chunk")" = "$index_canon" ]; then
        continue
    fi
    printf '%s\n' "$chunk" >> "$owned_files"
done

placeholder_re='TODO|TBD|FIXME|ГГГГ-ММ-ДД|ПУТЬ_К_КАРТЕ|ПУТЬ_К_ИНДЕКСУ'
: > "$TMP_ROOT/ph_final.txt"
file_seq=0
while IFS= read -r of || [ -n "$of" ]; do
    [ -n "$of" ] || continue
    file_seq=$((file_seq + 1))
    clean_of="$TMP_ROOT/clean-owned-$file_seq.md"
    strip_fences "$of" > "$clean_of"
    awk -v name="$(basename -- "$of")" -v pat="$placeholder_re" '$0 ~ pat {print name ":" NR ":" $0}' "$clean_of" >> "$TMP_ROOT/ph_final.txt"
done < "$owned_files"

if [ -s "$TMP_ROOT/ph_final.txt" ]; then
    cat "$TMP_ROOT/ph_final.txt" >&2
    fail "найдены незаполненные заглушки в индексе или кусках профиля (строки выше). Исправление: замени перечисленные TODO/плейсхолдеры реальным содержимым или честным описанием пробела в разделе «Покрытие и пробелы»."
fi

file_seq=0
while IFS= read -r lf || [ -n "$lf" ]; do
    [ -n "$lf" ] || continue
    file_seq=$((file_seq + 1))
    clean_lf="$TMP_ROOT/link-owned-$file_seq.md"
    strip_fences "$lf" > "$clean_lf"
    check_links_in_file "$clean_lf" "$lf"
done < "$owned_files"


# Проверка набора инструментов контроля, если он создан в каталоге harness/ рядом с индексом.
harness_dir="$dir/harness"
if [ -d "$harness_dir" ] && [ -f "$harness_dir/self-test.sh" ]; then
    h_readme="$harness_dir/HARNESS.md"
    if [ ! -f "$h_readme" ]; then
        fail "установлен каталог инструментов harness/, но нет реестра HARNESS.md. Исправление: заполни HARNESS.md по шаблону assets/harness-tools/HARNESS.template.md реальными командами, реестром правил с причинами и датами (без служебных пометок SKILL-FILL-NOTE и токенов шаблона)."
    else
        leftover_tokens="$(grep -oE 'SKILL-FILL-NOTE|__DATE__|__SOURCE_DOC_REL__|__HARNESS_REL_FROM_ROOT__|__RULE_ROWS__|__UNENCODED_LIST__|__SKILL_NAME__|ГГГГ-ММ-ДД|TODO|TBD' "$h_readme" | sort -u | tr '\n' ' ' || true)"
        if [ -n "$leftover_tokens" ]; then
            fail "в HARNESS.md остались незаполненные шаблонные маркеры ($leftover_tokens). Исправление: удали служебные комментарии SKILL-FILL-NOTE и замени перечисленные токены реальными датой, путями и строками реестра правил."
        fi
    fi

    h_snip="$dir/HARNESS.snippet.md"
    if [ ! -f "$h_snip" ]; then
        fail "установлен набор harness/, но рядом с индексом нет файла HARNESS.snippet.md. Исправление: создай HARNESS.snippet.md из assets/harness-snippet.md, записав только блок PROJECT-HARNESS:AGENTS:START/END с реальным путём к каталогу harness/."
    else
        clean_hsnip="$TMP_ROOT/clean-harness-snippet.md"
        strip_fences "$h_snip" > "$clean_hsnip"
        if ! grep -qF '<!-- PROJECT-HARNESS:AGENTS:START -->' "$clean_hsnip" || ! grep -qF '<!-- PROJECT-HARNESS:AGENTS:END -->' "$clean_hsnip"; then
            fail "в HARNESS.snippet.md должны быть маркеры PROJECT-HARNESS:AGENTS:START и PROJECT-HARNESS:AGENTS:END. Исправление: скопируй блок маркеров из assets/harness-snippet.md целиком."
        fi
        if grep -qE '__[A-Z][A-Z_]+__' "$clean_hsnip"; then
            fail "в HARNESS.snippet.md остались неподставленные токены вида __HARNESS_DIR_REL__. Исправление: замени токен пути на реальный относительный путь от корня проекта к каталогу harness/ скилла."
        elif [ -n "$project_root" ]; then
            h_rel_expected="$(relative_to_root_path "$project_root" "$(cd "$harness_dir" && pwd -P)")"
            if ! grep -qF "$h_rel_expected/HARNESS.md" "$clean_hsnip"; then
                fail "в HARNESS.snippet.md указан путь не к этому каталогу набора (ожидается ссылка на $h_rel_expected/HARNESS.md). Исправление: замени путь к harness/ в сниппете на $h_rel_expected относительно корня проекта."
            fi
        fi
    fi

    # Самопроверка инструментов и каждого настроенного правила на подсаданных ошибках (в изолированных фикстурах вне проекта).
    st_out="$TMP_ROOT/self-test.out"
    st_rc=0
    if [ -n "$project_root" ]; then
        bash "$harness_dir/self-test.sh" --config-dir "$harness_dir" --project-root "$project_root" > "$st_out" 2>&1 || st_rc=$?
    else
        bash "$harness_dir/self-test.sh" --config-dir "$harness_dir" > "$st_out" 2>&1 || st_rc=$?
    fi
    if [ "$st_rc" -ne 0 ]; then
        fail "self-test набора инструментов контроля не прошёл (код $st_rc) — сгенерированные проверки ненадёжны. Исправление: исправь записи в rules.list / deps-rules.list / protected-paths.list / blocked-commands.list (не скрипты механизмов) или перенеси неустойчивые regex-правила обратно в текст профиля/карты. Последние строки self-test:
$(tail -n 12 "$st_out")"
    else
        printf '%s\n' "$(tail -n 1 "$st_out")"
        if grep -qF 'SELF-TEST WARN' "$st_out"; then
            grep 'SELF-TEST WARN' "$st_out" >&2 || true
            warn "self-test набора прошёл с предупреждениями (строки SELF-TEST WARN напечатаны выше — устрани указанную причину или задокументируй в HARNESS.md)."
        fi
    fi
fi

# Проверка границ работы по контентному снапшоту проекта (защита результата, а не только текста инструкций).
if [ "$has_check_snap" -eq 1 ] && [ "$snap_file_ok" -eq 1 ] && [ -n "$snap_root" ]; then
    canon_root="$snap_root"
    
    # Канонический путь самого файла снапшота (если лежит внутри корня проекта).
    snap_abs="$(cd "$(dirname -- "$check_snap")" && pwd -P)/$(basename -- "$check_snap")"
    snap_rel=""
    case "$snap_abs" in
        "$canon_root"/*) snap_rel="${snap_abs#"$canon_root"/}" ;;
    esac

    allowed_rel=""
    case "$canon_dir" in
        "$canon_root") allowed_rel="." ;;
        "$canon_root"/*) allowed_rel="${canon_dir#"$canon_root"/}" ;;
    esac

    is_allowed_path() {
        local ap_rel="$1"
        if [ -n "$snap_rel" ] && [ "$ap_rel" = "$snap_rel" ]; then
            return 0
        fi
        if [ -z "$allowed_rel" ]; then
            return 1
        fi
        if [ "$allowed_rel" = "." ]; then
            case "$ap_rel" in
                "$index_name"|AGENTS.snippet.md|HARNESS.snippet.md) return 0 ;;
                [0-9][0-9]-*.md) return 0 ;;
                harness/*) return 0 ;;
                *) return 1 ;;
            esac
        fi
        case "$ap_rel" in
            "$allowed_rel"/*) return 0 ;;
            *) return 1 ;;
        esac
    }

    # Текущий манифест (та же функция и те же исключения каталогов, что и при снапшоте).
    if ! build_manifest "$canon_root" > "$TMP_ROOT/cur.manifest.body"; then
        fail "не удалось построить текущий манифест файлов проекта для проверки границ (ошибка find/cksum). Проверка границ не подтверждена."
    else
        # prev.manifest = строки 2..N снапшота (строка 1 — корень)
        tail -n +2 "$check_snap" > "$TMP_ROOT/prev.manifest.body"
        # Добавляем сам файл снапшота в текущий список как известный, если он внутри корня (чтобы не считать его новым чужим файлом):
        # проще — разрешаем путь snap_rel в is_allowed_path (уже сделано).
        # Сравнение за один проход awk по картам путь -> хеш (O(N) по времени и числу процессов).
        awk '
            NR==FNR {
                i = index($0, "\t")
                if (i > 0) {
                    p = substr($0, i+1)
                    prev[p] = substr($0, 1, i-1)
                }
                next
            }
            {
                i = index($0, "\t")
                if (i > 0) {
                    p = substr($0, i+1)
                    cur[p] = substr($0, 1, i-1)
                }
            }
            END {
                for (p in prev) {
                    ph = prev[p]
                    ch = (p in cur) ? cur[p] : "ABSENT"
                    if (ph != ch) print p
                }
                for (p in cur) {
                    if (!(p in prev)) print p
                }
            }
        ' "$TMP_ROOT/prev.manifest.body" "$TMP_ROOT/cur.manifest.body" > "$TMP_ROOT/diff_paths.txt"

        while IFS= read -r rel || [ -n "$rel" ]; do
            [ -n "$rel" ] || continue
            if [ "$rel" = "AGENTS.md" ]; then
                fail "AGENTS.md изменился, удалён или перемещён с начала работы по снапшоту. Скилл не редактирует AGENTS.md. Исправление: если правку сделал скилл, верни AGENTS.md к содержимому до начала работы (при git без чужих изменений: git restore AGENTS.md) и оставь готовый блок в AGENTS.snippet.md. Если файл менял сам пользователь параллельно — не откатывай его правку, предложи переснять снапшот с его согласия."
            elif ! is_allowed_path "$rel"; then
                fail "изменён, создан, удалён или перемещён файл вне каталога профиля: '$rel' (по сравнению со снапшотом начала работы). Исправление: верни этот путь к состоянию на снапшот или удали созданный скиллом файл вне разрешённого каталога и оставь результаты скилла только в каталоге профиля. Если файл менял пользователь параллельно — не откатывай его правку, предложи переснять снапшот с его согласия."
            fi
        done < "$TMP_ROOT/diff_paths.txt"
    fi
fi

if [ "$errors" -gt 0 ]; then
    printf 'FAIL: ошибок — %d, предупреждений — %d\n' "$errors" "$warnings" >&2
    exit 1
fi

printf 'OK: профиль валиден (предупреждений — %d)\n' "$warnings"
