#!/usr/bin/env bash
# Read-only проверка карты кодовой базы codebase-map-context.
# Использование: bash scripts/verify-map-context.sh path/to/CONTEXT_MAP.md
# Зависимости: bash, grep, sed, find (GNU/POSIX-совместимые).
# Побочные эффекты: нет; скрипт только читает файлы.
set -eu

usage() {
    printf 'Использование: %s path/to/CONTEXT_MAP.md\n' "$0" >&2
}

if [ "$#" -ne 1 ]; then
    usage
    exit 2
fi

index="$1"
if [ ! -f "$index" ]; then
    printf 'ERROR: файл не найден: %s\n' "$index" >&2
    exit 1
fi

dir="$(dirname "$index")"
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

# 1. Шапка и её поля.
if ! grep -qF '<!-- CODEBASE-MAP-CONTEXT:HEADER:START -->' "$index"; then
    fail "нет маркера CODEBASE-MAP-CONTEXT:HEADER:START"
fi
if ! grep -qF '<!-- CODEBASE-MAP-CONTEXT:HEADER:END -->' "$index"; then
    fail "нет маркера CODEBASE-MAP-CONTEXT:HEADER:END"
fi
for field in 'Дата последнего аудита:' 'HEAD-коммит при последнем аудите:' 'Покрытие:'; do
    if ! grep -qF -- "$field" "$index"; then
        fail "в шапке нет поля «$field»"
    fi
done

# 2. Обязательные и рекомендуемые разделы.
check_heading() {
    heading="$1"
    level="$2"
    if grep -qE "^##[[:space:]]+${heading}[[:space:]]*$" "$index"; then
        return 0
    fi
    if [ "$level" = "error" ]; then
        fail "нет раздела «## $heading»"
    else
        warn "нет раздела «## $heading»"
    fi
}

check_heading 'Назначение проекта' error
check_heading 'Навигация по карте' error
check_heading 'Архитектура и слои' error
check_heading 'Команды проекта' warn
check_heading 'Покрытие и пробелы' error

# 3. Сниппет для AGENTS.md.
snippet="$dir/AGENTS.snippet.md"
if [ ! -f "$snippet" ]; then
    fail "рядом с индексом нет файла AGENTS.snippet.md"
else
    if ! grep -qF '<!-- CODEBASE-MAP-CONTEXT:AGENTS:START -->' "$snippet"; then
        fail "в AGENTS.snippet.md нет маркера CODEBASE-MAP-CONTEXT:AGENTS:START"
    fi
    if ! grep -qE '\]\([^)]*CONTEXT_MAP\.md' "$snippet"; then
        fail "в AGENTS.snippet.md нет ссылки на CONTEXT_MAP.md"
    fi
fi

# 4. Незаполненные заглушки.
placeholder_re='TODO|TBD|FIXME|ГГГГ-ММ-ДД|ПУТЬ_К_КАРТЕ|ПУТЬ_К_ИНДЕКСУ'
if grep -RInE --include='*.md' "$placeholder_re" "$dir" >/dev/null 2>&1; then
    grep -RInE --include='*.md' "$placeholder_re" "$dir" >&2 || true
    fail "найдены незаполненные заглушки"
fi

# 5. Относительные ссылки в индексе и кусках.
check_links() {
    file="$1"
    base="$(dirname "$file")"
    while IFS= read -r link; do
        [ -n "$link" ] || continue
        case "$link" in
            http://*|https://*|mailto:*|ftp://*|\#*) continue ;;
        esac
        path="${link%%#*}"
        [ -n "$path" ] || continue
        if [ ! -e "$base/$path" ]; then
            fail "битая ссылка в $(basename "$file"): $link"
        fi
    done < <(grep -oE '\]\([^)]+\)' "$file" | sed -E 's/^\]\(//; s/\)$//' || true)
}

for file in "$dir"/*.md; do
    [ -f "$file" ] || continue
    case "$(basename "$file")" in
        AGENTS.snippet.md) continue ;;
    esac
    check_links "$file"
done

if [ "$errors" -gt 0 ]; then
    printf 'FAIL: ошибок — %d, предупреждений — %d\n' "$errors" "$warnings" >&2
    exit 1
fi

printf 'OK: карта валидна (предупреждений — %d)\n' "$warnings"
