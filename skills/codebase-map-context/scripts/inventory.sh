#!/usr/bin/env bash
# Read-only инвентаризация репозитория для codebase-map-context.
# Использование: bash scripts/inventory.sh [project-root]
# Зависимости: bash, git (опционально), find, grep, sed, awk, sort, uniq, head, wc.
# Побочные эффекты: нет; скрипт печатает сводку в stdout и ничего не записывает.
set -eu

if [ "$#" -gt 1 ]; then
    printf 'Использование: %s [project-root]\n' "$0" >&2
    exit 2
fi

root="${1:-.}"
if [ ! -d "$root" ]; then
    printf 'ERROR: каталог не найден: %s\n' "$root" >&2
    exit 1
fi

cd "$root"

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    files="$(git ls-files 2>/dev/null || true)"
    commit="$(git rev-parse --short HEAD 2>/dev/null || printf 'нет коммитов')"
else
    files="$(find . -type f \
        -not -path './.git/*' \
        -not -path './node_modules/*' \
        -not -path './vendor/*' \
        -not -path './dist/*' \
        -not -path './build/*' \
        -not -path './target/*' \
        -not -path './.venv/*' \
        -not -path './__pycache__/*' \
        -not -path './.kilo/*' \
        -not -path './.cache/*' \
        -not -path './out/*' \
        | sed 's#^\./##' | sort || true)"
    commit='не git-репозиторий'
fi

count_lines() {
    printf '%s\n' "$1" | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' '
}

filter_files() {
    printf '%s\n' "$files" | grep -E "$1" || true
}

print_list() {
    title="$1"
    list="$2"
    empty_msg="$3"
    total="$(count_lines "$list")"
    printf '\n## %s\n\n' "$title"
    if [ "$total" -eq 0 ]; then
        printf '%s\n' "$empty_msg"
        return 0
    fi
    printf '%s\n' "$list" | sed '/^[[:space:]]*$/d' | head -n 50 | awk '{printf "- `%s`\n", $0}'
    if [ "$total" -gt 50 ]; then
        printf -- '- ... ещё %s (показаны первые 50)\n' "$((total - 50))"
    fi
}

total="$(count_lines "$files")"
ext_stats="$(printf '%s\n' "$files" | sed -n 's/.*\.\([A-Za-z0-9_+-]*\)$/\1/p' | sort | uniq -c | sort -rn | head -n 15 || true)"
top_dirs="$(printf '%s\n' "$files" | awk -F/ 'NF>1 {print $1}' | sort | uniq -c | sort -rn | head -n 20 || true)"

manifest_re='(^|/)(go\.mod|go\.sum|package\.json|package-lock\.json|pnpm-lock\.yaml|yarn\.lock|bun\.lockb?|pyproject\.toml|requirements([^/]*)?\.txt|Pipfile|Pipfile\.lock|poetry\.lock|Cargo\.toml|Cargo\.lock|pom\.xml|build\.gradle(\.kts)?|settings\.gradle(\.kts)?|gradle\.properties|.*\.csproj|.*\.sln|Gemfile|Gemfile\.lock|composer\.json|composer\.lock|mix\.exs|mix\.lock|pubspec\.yaml|Package\.swift|Makefile|GNUmakefile|Justfile|Dockerfile(\..*)?|docker-compose[^/]*\.ya?ml|compose\.ya?ml)$'
ci_re='(^|/)(\.github/workflows/[^/]+\.ya?ml|\.gitlab-ci\.ya?ml|azure-pipelines\.ya?ml|\.circleci/config\.ya?ml|Jenkinsfile|\.buildkite/[^/]+\.ya?ml|bitbucket-pipelines\.ya?ml)$'
config_re='(^|/)(\.editorconfig|\.golangci[^/]*\.ya?ml|eslint\.config\.[^/]+|\.eslintrc[^/]*|\.prettierrc[^/]*|prettier\.config\.[^/]+|ruff\.toml|\.ruff\.toml|rustfmt\.toml|clippy\.toml|\.flake8|setup\.cfg|mypy\.ini|\.pylintrc|biome\.json[^/]*|\.stylelintrc[^/]*|\.rubocop\.ya?ml|phpstan[^/]*\.neon|psalm\.xml|tsconfig[^/]*\.json)$'
entry_re='(^|/)(main|index|app|server|cli|run)\.(go|py|js|mjs|cjs|ts|tsx|jsx|rb|rs|java|kt|kts|cs|php|swift|m|mm|ex|exs|sh|ps1)$|(^|/)cmd/'
test_re='(^|/)(tests?|__tests__|spec)(/|$)|(_test\.|\.test\.|\.spec\.|Test\.(java|kt)|Tests\.cs)'
docs_re='(^|/)(README[^/]*|AGENTS\.md|CONTRIBUTING[^/]*|CHANGELOG[^/]*)$|^docs/.*\.md$|(^|/)docs/.*\.md$'

printf '# Инвентаризация репозитория\n\n'
printf -- '- Корень: %s\n' "$(pwd)"
printf -- '- HEAD-коммит: %s\n' "$commit"
printf -- '- Всего файлов: %s\n' "$total"

printf '\n## Расширения (топ-15)\n\n'
if [ -n "$ext_stats" ]; then
    printf '%s\n' "$ext_stats" | awk '{printf "- .%s — %s\n", $2, $1}'
else
    printf -- '- файлов с расширениями не найдено\n'
fi

printf '\n## Каталоги верхнего уровня (топ-20)\n\n'
if [ -n "$top_dirs" ]; then
    printf '%s\n' "$top_dirs" | awk '{printf "- %s — %s файлов\n", $2, $1}'
else
    printf -- '- файлов в подкаталогах не найдено\n'
fi

print_list 'Манифесты и lock-файлы' "$(filter_files "$manifest_re")" '- не найдено по типовым именам'
print_list 'CI' "$(filter_files "$ci_re")" '- не найдено по типовым именам'
print_list 'Конфиги линтеров и форматтеров' "$(filter_files "$config_re")" '- не найдено по типовым именам'
print_list 'Кандидаты в точки входа' "$(filter_files "$entry_re")" '- не найдено по типовым именам'
print_list 'Кандидаты в тесты' "$(filter_files "$test_re")" '- не найдено по типовым именам'
print_list 'Существующая документация' "$(filter_files "$docs_re")" '- не найдено по типовым именам'

printf '\nСводка эвристическая: списки кандидатов нужно проверить по коду и конфигам проекта.\n'
