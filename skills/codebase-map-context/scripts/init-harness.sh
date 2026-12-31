#!/usr/bin/env bash
# Установка готового набора инструментов контроля (скрипты механизмов, шаблоны .list и примеры сниппетов)
# в указанный целевой каталог harness внутри каталога карты или профиля.
# Скрипт НЕ меняет никакие файлы вне --out DIR и НЕ затирает уже заполненные пользователем/агентом файлы .list.
# Скрипты механизмов (.sh) и справочные snippets всегда обновляются из актуальных шаблонов скилла.
# Использование:
#   bash scripts/init-harness.sh --out /путь/к/каталогу/harness
# Зависимости: bash (3.2+), cp, chmod, mkdir, dirname.
# Коды возврата: 0 — набор установлен/обновлён, 1 — ошибка чтения шаблонов или записи, 2 — неверные аргументы.
set -eu

usage() {
    cat <<'EOF'
Использование: bash scripts/init-harness.sh --out DIR
  --out DIR   целевой каталог набора (передавай каталог harness ВНУТРИ каталога карты или профиля,
              например .kilo/project-style-profile/harness — тогда проверка границ снапшота подтвердит,
              что файлы проекта вне каталога скилла не тронуты).

Поведение:
  - копирует исполняемые скрипты run-checks.sh, rules-check.sh, guard-result.sh, self-test.sh (права 755);
  - копирует snippets/ (примеры хуков и gate-with-limit.sh);
  - создаёт стартовые *.list из шаблонов ТОЛЬКО если такого файла ещё нет в DIR (существующие .list не перезаписываются).
  - HARNESS.md и HARNESS.snippet.md создаёт агент по шаблонам из assets скилла (см. references/harness-tools.md).

Коды возврата: 0 — успех, 1 — ошибка записи/копирования, 2 — неверные аргументы.
EOF
}

out_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --out)
            [ "$#" -ge 2 ] || { printf 'ERROR: --out требует путь к каталогу\n' >&2; exit 2; }
            case "$2" in ''|--*) printf 'ERROR: пустое значение --out или флаг вместо пути\n' >&2; exit 2 ;; esac
            out_dir="$2"; shift 2 ;;
        *) printf 'ERROR: неизвестный аргумент: %s\n' "$1" >&2; exit 2 ;;
    esac
done

[ -n "$out_dir" ] || { usage >&2; exit 2; }
case "$out_dir" in -*) out_dir="./$out_dir" ;; esac

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ASSETS="$SCRIPT_DIR/../assets/harness-tools"

if [ ! -d "$ASSETS/bin" ] || [ ! -d "$ASSETS/templates" ]; then
    printf 'ERROR: не найдены каталоги шаблонов скилла: %s (скилл должен быть установлен целиком вместе с assets/)\n' "$ASSETS" >&2
    exit 1
fi

if [ -e "$out_dir" ] && [ ! -d "$out_dir" ]; then
    printf 'ERROR: путь --out существует, но не является каталогом: %s\n' "$out_dir" >&2
    exit 2
fi

mkdir -p "$out_dir/snippets" || { printf 'ERROR: не удалось создать каталог %s\n' "$out_dir" >&2; exit 1; }

for bin in run-checks.sh rules-check.sh guard-result.sh self-test.sh; do
    cp "$ASSETS/bin/$bin" "$out_dir/$bin" || { printf 'ERROR: не удалось скопировать %s\n' "$bin" >&2; exit 1; }
    chmod 755 "$out_dir/$bin" || { printf 'ERROR: не удалось выставить права на %s\n' "$bin" >&2; exit 1; }
done

if [ -d "$ASSETS/snippets" ]; then
    for snip in "$ASSETS/snippets"/*; do
        [ -f "$snip" ] || continue
        base="$(basename -- "$snip")"
        cp "$snip" "$out_dir/snippets/$base" || { printf 'ERROR: копирование snippets/%s\n' "$base" >&2; exit 1; }
        case "$base" in *.sh) chmod 755 "$out_dir/snippets/$base" ;; esac
    done
fi

copied_lists=""
kept_lists=""
for tpl in "$ASSETS/templates"/*.list.template; do
    [ -f "$tpl" ] || continue
    base="$(basename -- "$tpl" .template)"
    if [ -f "$out_dir/$base" ]; then
        kept_lists="$kept_lists $base"
    else
        cp "$tpl" "$out_dir/$base" || { printf 'ERROR: не удалось создать %s\n' "$base" >&2; exit 1; }
        copied_lists="$copied_lists $base"
    fi
done

printf 'OK: набор инструментов контроля установлен в %s\n' "$out_dir"
printf '  обновлены скрипты: run-checks.sh rules-check.sh guard-result.sh self-test.sh, snippets/\n'
[ -n "$copied_lists" ] && printf '  созданы новые .list из шаблонов:%s\n' "$copied_lists"
[ -n "$kept_lists" ] && printf '  сохранены существующие .list (не перезаписаны):%s\n' "$kept_lists"
printf 'Следующие шаги агента: заполнить *.list по реальным фактам проекта, написать HARNESS.md и соседний HARNESS.snippet.md, прогнать self-test.sh до кода 0. Подробности — references/harness-tools.md.\n'
exit 0
