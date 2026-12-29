#!/usr/bin/env bash
# Проверка всех скиллов в репозитории AI-OTHERS-skills (см. AGENTS.md):
#  - наличие skills/<name>/SKILL.md
#  - YAML frontmatter с обязательными полями name, description, license, metadata.version
#  - name == имя каталога скилла
#  - единая metadata.version во всех SKILL.md
#  - отсутствие битых относительных ссылок вида ](references/...), ](scripts/...), ](assets/...)
#  - запрет заполнителей шаблона (<...>) вне frontmatter-шаблона и README-примеров
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKILLS_DIR="$ROOT/skills"
errors=0
version=""

if [ ! -d "$SKILLS_DIR" ]; then
    echo "ERROR: нет каталога skills/ в $ROOT" >&2
    exit 1
fi

warn() { printf 'WARN: %s\n' "$1"; }
err() { printf 'ERROR: %s\n' "$1" >&2; errors=$((errors + 1)); }

for skill_dir in "$SKILLS_DIR"/*/; do
    [ -d "$skill_dir" ] || continue
    skill_dir="${skill_dir%/}"
    skill_name="$(basename "$skill_dir")"
    skill_file="$skill_dir/SKILL.md"

    if [ ! -f "$skill_file" ]; then
        err "$skill_name: отсутствует SKILL.md"
        continue
    fi

    # Извлекаем frontmatter между первой и второй строками '---'
    fm="$(awk 'NR==1 && $0=="---" {in_fm=1; next} in_fm && $0=="---" {exit} in_fm {print}' "$skill_file")"

    if [ -z "$fm" ]; then
        err "$skill_name: отсутствует YAML frontmatter"
        continue
    fi

    name="$(printf '%s\n' "$fm" | sed -n 's/^name:[[:space:]]*//p' | head -n 1 | tr -d '"'"'"' ')"
    desc="$(printf '%s\n' "$fm" | sed -n 's/^description:[[:space:]]*//p' | head -n 1)"
    lic="$(printf '%s\n' "$fm" | sed -n 's/^license:[[:space:]]*//p' | head -n 1 | tr -d '"'"'"' ')"
    ver="$(printf '%s\n' "$fm" | sed -n 's/^[[:space:]]*version:[[:space:]]*//p' | head -n 1 | tr -d '"'"'"' ')"

    if [ -z "$name" ]; then
        err "$skill_name: нет поля name во frontmatter"
    elif [ "$name" != "$skill_name" ]; then
        err "$skill_name: name='$name' не совпадает с именем каталога"
    fi

    if [ -z "$desc" ]; then
        err "$skill_name: нет поля description во frontmatter"
    elif printf '%s' "$desc" | grep -qv '^Use when'; then
        warn "$skill_name: description не начинается с 'Use when'"
    fi

    if [ -z "$lic" ]; then
        err "$skill_name: нет поля license во frontmatter"
    fi

    if [ -z "$ver" ]; then
        err "$skill_name: нет поля metadata.version во frontmatter"
    elif [ -z "$version" ]; then
        version="$ver"
    elif [ "$ver" != "$version" ]; then
        err "$skill_name: metadata.version='$ver' не совпадает с версией коллекции '$version'"
    fi

    # Заполнители шаблона вида <...>: не проверяем строку name/description с угловыми скобками
    # внутри регулярного выражения триггерных запросов (редко) — они останутся предупреждением.
    if grep -nE '<[A-Z][A-Za-z0-9 _-]+>|<MAJOR\.MINOR\.PATCH>|<topic>|<file>\.md' "$skill_file" >/dev/null 2>&1; then
        err "$skill_name: найдены заполнители шаблона <...> в SKILL.md"
    fi

    # Проверяем ссылки вида ](references/...) ](scripts/...) ](assets/...)
    while IFS= read -r ref; do
        [ -n "$ref" ] || continue
        if [ ! -e "$skill_dir/$ref" ]; then
            err "$skill_name: битая ссылка на '$ref' в SKILL.md"
        fi
    done <<EOF
$(grep -oE '\]\((references|scripts|assets)/[^)#]+' "$skill_file" | sed -E 's/^\]\(//' | sort -u || true)
EOF

    if [ "$errors" -eq 0 ]; then
        echo "OK: $skill_name"
    fi
done

if [ "$errors" -ne 0 ]; then
    echo "FAIL: найдено ошибок: $errors" >&2
    exit 1
fi

if [ -n "$version" ]; then
    echo "Все скиллы валидны (версия коллекции: $version)."
else
    echo "Скиллов ещё нет — валидатор не нашёл каталогов skills/<name>/."
fi
