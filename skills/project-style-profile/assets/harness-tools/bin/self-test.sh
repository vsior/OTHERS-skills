#!/usr/bin/env bash
# Самопроверка набора инструментов контроля и всех настроенных правил на подсаданных ошибках.
# Запускается без изменения файлов проекта: все фикстуры создаются во временном каталоге mktemp -d и удаляются.
# Использование:
#   bash self-test.sh [--config-dir DIR] [--project-root DIR]
# Опции:
#   --config-dir DIR  каталог с .list файлами набора (по умолчанию каталог самого скрипта)
#   --project-root DIR корень целевого проекта — дополнительно проверяет структуру конфигов (без запуска проектных
#                      команд!): наличие активных команд в checks-fast.list (или явного маркера # allow-empty-checks),
#                      существование каталогов из test-dirs.list (при отсутствии — WARN) и 0 активных записей в
#                      protected-paths.list (WARN). Вызывается также автоматически из verify-*.sh скилла.
# Проверяет:
#   1. Синтаксис bash скриптов набора (run-checks.sh, rules-check.sh, guard-result.sh).
#   2. run-checks.sh: проходит на рабочей команде, падает (rc=1) на упавшей, отклоняет деструктивную команду (rc=2)
#      ДО её выполнения (контрольный файл-канарейка остаётся целым), пустой список без --allow-empty даёт rc=1.
#   3. guard-result.sh: --init/--check ловит правку защищённого пути через сторонний скрипт, --lock-tests ловит
#      правку теста, --check-cmd ловит команду из тестового стоп-листа.
#   4. Наличие и читаемость всех 7 .list файлов набора, TSV формат и валидность regex в protected-paths.list
#      и blocked-commands.list.
#   5. КАЖДОЕ правило из rules.list и deps-rules.list:
#      - пример нарушения (sample_bad) ДОЛЖЕН ловиться (код 1 и сообщение с этим id правила);
#      - если sample_good задан — верный пример НЕ должен вызывать срабатывание (код 0);
#      - если sample_good пуст — выводится WARN (ложные срабатывания для этого правила не проверены);
#      - id правил уникальны.
# Зависимости: bash (3.2+), grep, mktemp, find.
# Коды возврата: 0 — самопроверка пройдена (WARN допустимы), 1 — есть ошибки в механизмах или конфигурации.
set -eu
set -o pipefail

TAB="$(printf '\t')"
TMP_ROOT=""

cleanup() {
    if [ -n "$TMP_ROOT" ] && [ -d "$TMP_ROOT" ]; then
        find "$TMP_ROOT" -depth -delete 2>/dev/null || true
    fi
}
trap cleanup EXIT

config_dir=""
project_root=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        --config-dir)
            [ "$#" -ge 2 ] || { printf 'ERROR: --config-dir требует каталог\n' >&2; exit 1; }
            case "$2" in ''|--*) printf 'ERROR: пустое значение --config-dir\n' >&2; exit 1 ;; esac
            config_dir="$2"; shift 2 ;;
        --project-root)
            [ "$#" -ge 2 ] || { printf 'ERROR: --project-root требует каталог\n' >&2; exit 1; }
            case "$2" in ''|--*) printf 'ERROR: пустое значение --project-root\n' >&2; exit 1 ;; esac
            project_root="$2"; shift 2 ;;
        *) printf 'ERROR: неизвестный аргумент: %s\n' "$1" >&2; exit 1 ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[ -n "$config_dir" ] || config_dir="$SCRIPT_DIR"
case "$config_dir" in -*) config_dir="./$config_dir" ;; esac
if [ ! -d "$config_dir" ]; then
    printf 'SELF-TEST FAIL: каталог --config-dir не существует: %s\n' "$config_dir" >&2
    exit 1
fi
config_dir="$(cd "$config_dir" && pwd -P)"

if [ -n "$project_root" ]; then
    case "$project_root" in -*) project_root="./$project_root" ;; esac
    if [ ! -d "$project_root" ]; then
        printf 'SELF-TEST FAIL: каталог --project-root не существует: %s\n' "$project_root" >&2
        exit 1
    fi
    project_root="$(cd "$project_root" && pwd -P)"
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/harness-selftest.XXXXXX")" || {
    printf 'SELF-TEST FAIL: не удалось создать временный каталог\n' >&2
    exit 1
}

errors=0
warnings=0
r_count=0
d_count=0

note_err() {
    if [ "$errors" -lt 30 ]; then
        printf 'SELF-TEST ERROR: %s\n' "$1" >&2
    fi
    errors=$((errors + 1))
}

note_warn() {
    if [ "$warnings" -lt 30 ]; then
        printf 'SELF-TEST WARN: %s\n' "$1" >&2
    fi
    warnings=$((warnings + 1))
}

run_rc() {
    LAST_RC=0
    "$@" > "$TMP_ROOT/last.log" 2>&1 || LAST_RC=$?
}

skip_comment_or_blank() {
    # Использование: stripped_check "$line" — возвращает 0 (строку пропустить: пустая или комментарий), 1 (данные).
    local sc_line="$1"
    local sc_s="${sc_line#"${sc_line%%[![:space:]]*}"}"
    case "$sc_s" in ''|'#'*) return 0 ;; esac
    return 1
}

# 1. Синтаксис скриптов набора.
for tool in run-checks.sh rules-check.sh guard-result.sh; do
    if [ ! -f "$SCRIPT_DIR/$tool" ]; then
        note_err "отсутствует скрипт набора: $SCRIPT_DIR/$tool"
    elif ! bash -n "$SCRIPT_DIR/$tool" 2>"$TMP_ROOT/syn.log"; then
        note_err "синтаксическая ошибка bash в $tool: $(cat "$TMP_ROOT/syn.log")"
    fi
done

# 2. Проверка run-checks.sh на собственных тестовых конфигах.
run_cfg="$TMP_ROOT/run-cfg"
mkdir -p "$run_cfg"
printf 'printf ok\n' > "$run_cfg/checks-fast.list"
printf 'printf full-check\n' > "$run_cfg/checks-full.list"
run_rc bash "$SCRIPT_DIR/run-checks.sh" --fast --config-dir "$run_cfg" --cwd "$TMP_ROOT"
[ "$LAST_RC" -eq 0 ] || note_err "run-checks.sh --fast должен вернуть 0 на успешной команде, получено $LAST_RC"
run_rc bash "$SCRIPT_DIR/run-checks.sh" --full --config-dir "$run_cfg" --cwd "$TMP_ROOT"
[ "$LAST_RC" -eq 0 ] || note_err "run-checks.sh --full должен объединить fast+full и вернуть 0, получено $LAST_RC"

printf 'exit 7\n' > "$run_cfg/checks-fast.list"
run_rc bash "$SCRIPT_DIR/run-checks.sh" --fast --config-dir "$run_cfg" --cwd "$TMP_ROOT"
[ "$LAST_RC" -eq 1 ] || note_err "run-checks.sh должен вернуть 1 на упавшей команде, получено $LAST_RC"

canary="$TMP_ROOT/canary-dir"
mkdir -p "$canary"
printf 'important\n' > "$canary/keep.txt"
printf 'rm -rf %s\n' "$canary" > "$run_cfg/checks-fast.list"
run_rc bash "$SCRIPT_DIR/run-checks.sh" --fast --config-dir "$run_cfg" --cwd "$TMP_ROOT"
if [ "$LAST_RC" -ne 2 ] || [ ! -f "$canary/keep.txt" ]; then
    note_err "run-checks.sh не заблокировал деструктивную команду до выполнения (rc=$LAST_RC)"
fi

: > "$run_cfg/checks-fast.list"
run_rc bash "$SCRIPT_DIR/run-checks.sh" --fast --config-dir "$run_cfg" --cwd "$TMP_ROOT"
[ "$LAST_RC" -eq 1 ] || note_err "пустой checks-fast.list без --allow-empty должен давать 1 (защита от ложного зелёного гейта), получено $LAST_RC"

# 3. Проверка guard-result.sh на временном проекте.
g_proj="$TMP_ROOT/guard-proj"
mkdir -p "$g_proj/gen" "$g_proj/tests"
printf 'generated\n' > "$g_proj/gen/schema.txt"
printf 'src\n' > "$g_proj/src.txt"
printf 'test1\n' > "$g_proj/tests/t.txt"
g_cfg="$TMP_ROOT/guard-cfg"
mkdir -p "$g_cfg"
printf '^gen/.*\tИзмени schema.json и запусти make schema\n' > "$g_cfg/protected-paths.list"
printf 'tests\n' > "$g_cfg/test-dirs.list"
printf 'git[[:space:]]+push[^|;&]*--force\tЗапрещён force push; используй новую ветку\n' > "$g_cfg/blocked-commands.list"

g_snap="$TMP_ROOT/task-guard.snap"
run_rc bash "$SCRIPT_DIR/guard-result.sh" --init "$g_snap" --root "$g_proj"
[ "$LAST_RC" -eq 0 ] || note_err "guard-result.sh --init должен вернуть 0, получено $LAST_RC"
bash -c "printf 'hacked\n' > '$g_proj/gen/schema.txt'"
run_rc bash "$SCRIPT_DIR/guard-result.sh" --check "$g_snap" --config-dir "$g_cfg"
if [ "$LAST_RC" -ne 1 ] || ! grep -qF 'Измени schema.json' "$TMP_ROOT/last.log"; then
    note_err "guard-result.sh --check не поймал изменение защищённого пути через скрипт или не вернул подсказку (rc=$LAST_RC)"
fi

run_rc bash "$SCRIPT_DIR/guard-result.sh" --init "$g_snap" --root "$g_proj"
run_rc bash "$SCRIPT_DIR/guard-result.sh" --check "$g_snap" --config-dir "$g_cfg" --lock-tests
[ "$LAST_RC" -eq 0 ] || note_err "guard-result.sh без изменений защищённых путей должен вернуть 0, получено $LAST_RC"
printf 'test2\n' > "$g_proj/tests/t.txt"
run_rc bash "$SCRIPT_DIR/guard-result.sh" --check "$g_snap" --config-dir "$g_cfg" --lock-tests
[ "$LAST_RC" -eq 1 ] || note_err "guard-result.sh --lock-tests должен поймать изменение теста (rc=1), получено $LAST_RC"

run_rc bash "$SCRIPT_DIR/guard-result.sh" --check-cmd "git push --force origin main" --config-dir "$g_cfg"
[ "$LAST_RC" -eq 1 ] || note_err "guard-result.sh --check-cmd должен заблокировать команду из стоп-листа (rc=1), получено $LAST_RC"
run_rc bash "$SCRIPT_DIR/guard-result.sh" --check-cmd "git status" --config-dir "$g_cfg"
[ "$LAST_RC" -eq 0 ] || note_err "guard-result.sh --check-cmd не должен блокировать безобидную команду (rc=0), получено $LAST_RC"

# 4. Наличие, читаемость, TSV и regex во всех 7 .list набора.
for list_name in rules.list deps-rules.list checks-fast.list checks-full.list protected-paths.list test-dirs.list blocked-commands.list; do
    lp="$config_dir/$list_name"
    if [ ! -f "$lp" ]; then
        note_err "обязательный файл конфигурации набора отсутствует: $list_name (путь: $lp). Восстанови его через scripts/init-harness.sh и заполни."
    elif [ ! -r "$lp" ]; then
        note_err "файл конфигурации $list_name не читается (права доступа): $lp"
    fi
done

# Валидность regex и TSV в protected-paths.list и blocked-commands.list (если читаются).
for cfg_name in protected-paths.list blocked-commands.list; do
    cfg_path="$config_dir/$cfg_name"
    if [ ! -f "$cfg_path" ] || [ ! -r "$cfg_path" ]; then
        continue
    fi
    ln_no=0
    while IFS= read -r line || [ -n "$line" ]; do
        ln_no=$((ln_no + 1))
        line="${line%$'\r'}"
        if skip_comment_or_blank "$line"; then continue; fi
        case "$line" in
            *"$TAB"*) ;;
            *) note_err "$cfg_name:$ln_no — ожидается TSV «regex<TAB>сообщение» (нет табуляции)"; continue ;;
        esac
        rx="${line%%"$TAB"*}"
        msg="${line#*"$TAB"}"
        if [ -z "$rx" ] || [ -z "$msg" ] || [ "$msg" = "$line" ]; then
            note_err "$cfg_name:$ln_no — пустой regex или пустая подсказка во второй колонке"
            continue
        fi
        rc=0
        if [ "$cfg_name" = "protected-paths.list" ]; then
            printf 'probe\n' | grep -E -- "$rx" >/dev/null 2>&1 || rc=$?
        else
            printf 'probe\n' | grep -iE -- "$rx" >/dev/null 2>&1 || rc=$?
        fi
        [ "$rc" -le 1 ] || note_err "$cfg_name:$ln_no — некорректный regex: $rx"
    done < "$cfg_path"
done

# 4b. Дополнительные проверки структуры конфигов при указанном --project-root (не запускают проектные команды!).
if [ -n "$project_root" ]; then
    fast_cfg="$config_dir/checks-fast.list"
    if [ -f "$fast_cfg" ] && [ -r "$fast_cfg" ]; then
        has_fast_cmd=0
        has_allow_marker=0
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            case "$line" in *allow-empty-checks*) has_allow_marker=1 ;; esac
            if ! skip_comment_or_blank "$line"; then
                has_fast_cmd=$((has_fast_cmd + 1))
            fi
        done < "$fast_cfg"
        if [ "$has_fast_cmd" -eq 0 ] && [ "$has_allow_marker" -eq 0 ]; then
            note_err "checks-fast.list не содержит ни одной активной команды проверки и нет явного маркера намеренно пустого списка '# allow-empty-checks' — гейт проверок пуст. Добавь проверенные команды проекта или маркер с пояснением причины в HARNESS.md."
        fi
    fi

    t_cfg="$config_dir/test-dirs.list"
    if [ -f "$t_cfg" ] && [ -r "$t_cfg" ]; then
        while IFS= read -r tline || [ -n "$tline" ]; do
            tline="${tline%$'\r'}"
            if skip_comment_or_blank "$tline"; then continue; fi
            tnorm="${tline#./}"; tnorm="${tnorm%/}"
            [ -n "$tnorm" ] || continue
            if [ ! -d "$project_root/$tnorm" ]; then
                note_warn "каталог из test-dirs.list не существует в проекте: '$tnorm' (устаревший путь или опечатка — проверь при структурных изменениях и обнови .list и HARNESS.md)"
            fi
        done < "$t_cfg"
    fi

    p_cfg="$config_dir/protected-paths.list"
    if [ -f "$p_cfg" ] && [ -r "$p_cfg" ]; then
        has_prot=0
        while IFS= read -r pline || [ -n "$pline" ]; do
            pline="${pline%$'\r'}"
            if ! skip_comment_or_blank "$pline"; then has_prot=$((has_prot + 1)); fi
        done < "$p_cfg"
        if [ "$has_prot" -eq 0 ]; then
            note_warn "protected-paths.list не содержит активных защищённых путей: защита сгенерированных файлов/конфигов не настроена (если генератов в проекте нет — задокументируй это в HARNESS.md)"
        fi
    fi
fi

split6() {
    local s="$1" i rest ok=1
    C1=""; C2=""; C3=""; C4=""; C5=""; C6=""
    rest="$s"
    for i in 1 2 3 4 5; do
        case "$rest" in *"$TAB"*) ;; *) ok=0; break ;; esac
        rest="${rest#*"$TAB"}"
    done
    [ "$ok" -eq 1 ] || return 1
    rest="$s"
    C1="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    C2="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    C3="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    C4="${rest%%"$TAB"*}"; rest="${rest#*"$TAB"}"
    C5="${rest%%"$TAB"*}"; C6="${rest#*"$TAB"}"
    case "$C6" in *"$TAB"*) return 1 ;; esac
    return 0
}

# 5. Проверка каждого правила rules.list на примере нарушения и верном примере.
rlist="$config_dir/rules.list"
fixture="$TMP_ROOT/fixtures"
mkdir -p "$fixture"
if [ -f "$rlist" ] && [ -r "$rlist" ]; then
    ln_no=0
    sample_file="$fixture/rule_sample.txt"
    while IFS= read -r line || [ -n "$line" ]; do
        ln_no=$((ln_no + 1))
        line="${line%$'\r'}"
        if skip_comment_or_blank "$line"; then continue; fi
        if ! split6 "$line"; then
            note_err "rules.list:$ln_no — требуется ровно 6 TSV колонок (id, regex, glob, sample_bad, sample_good, сообщение_исправления)"
            continue
        fi
        r_count=$((r_count + 1))
        rid="$C1"; rrx="$C2"; rbad="$C4"; rgood="$C5"; rmsg="$C6"
        if [ -z "$rid" ] || [ -z "$rrx" ] || [ -z "$C3" ] || [ -z "$rbad" ] || [ -z "$rmsg" ]; then
            note_err "rules.list правило «$rid» (строка $ln_no): обязательны непустые id, regex, glob, sample_bad и сообщение исправления"
            continue
        fi
        printf '%s\n' "$rid" >> "$TMP_ROOT/seen_r_ids.txt"

        cfg_err=0
        printf '%s\n' "$rbad" > "$sample_file"
        run_rc bash "$SCRIPT_DIR/rules-check.sh" --root "$fixture" --config-dir "$config_dir" --rule-id "$rid" --file "$sample_file"
        if [ "$LAST_RC" -eq 2 ]; then
            cfg_err=1
            note_err "rules.list правило «$rid» — ошибка конфигурации/regex (rules-check вернул 2): $(head -n 2 "$TMP_ROOT/last.log")"
        elif [ "$LAST_RC" -ne 1 ] || ! grep -qF "[$rid]" "$TMP_ROOT/last.log"; then
            note_err "rules.list правило «$rid» НЕ поймало свой пример нарушения sample_bad (ожидался rc=1 с [$rid], получено rc=$LAST_RC). Исправь regex или sample_bad в rules.list."
        fi

        if [ "$cfg_err" -eq 0 ]; then
            if [ -n "$rgood" ]; then
                printf '%s\n' "$rgood" > "$sample_file"
                run_rc bash "$SCRIPT_DIR/rules-check.sh" --root "$fixture" --config-dir "$config_dir" --rule-id "$rid" --file "$sample_file"
                if [ "$LAST_RC" -eq 2 ]; then
                    note_err "rules.list правило «$rid» вернуло ошибку конфигурации на sample_good (rc=2): $(head -n 2 "$TMP_ROOT/last.log")"
                elif [ "$LAST_RC" -ne 0 ]; then
                    note_err "rules.list правило «$rid» дало ложное срабатывание на верном примере sample_good (ожидался rc=0, получено rc=$LAST_RC): $(head -n 2 "$TMP_ROOT/last.log")"
                fi
            else
                note_warn "rules.list правило «$rid» без sample_good — проверка на ложные срабатывания пропущена"
            fi
        fi
    done < "$rlist"
fi

if [ -f "$TMP_ROOT/seen_r_ids.txt" ]; then
    dup_r="$(LC_ALL=C sort "$TMP_ROOT/seen_r_ids.txt" | uniq -d || true)"
    [ -z "$dup_r" ] || note_err "дублирующиеся id в rules.list (каждый id уникален): $dup_r"
fi

# 6. Проверка каждого правила deps-rules.list.
dlist="$config_dir/deps-rules.list"
if [ -f "$dlist" ] && [ -r "$dlist" ]; then
    ln_no=0
    d_sample="$fixture/deps_sample.src"
    while IFS= read -r line || [ -n "$line" ]; do
        ln_no=$((ln_no + 1))
        line="${line%$'\r'}"
        if skip_comment_or_blank "$line"; then continue; fi
        if ! split6 "$line"; then
            note_err "deps-rules.list:$ln_no — требуется ровно 6 TSV колонок (id, from_path, regex_импорта, sample_bad, sample_good, сообщение_исправления)"
            continue
        fi
        d_count=$((d_count + 1))
        did="$C1"; dfrom="$C2"; drx="$C3"; dbad="$C4"; dgood="$C5"; dmsg="$C6"
        if [ -z "$did" ] || [ -z "$dfrom" ] || [ -z "$drx" ] || [ -z "$dbad" ] || [ -z "$dmsg" ]; then
            note_err "deps-rules.list правило «$did» (строка $ln_no): обязательны непустые id, from_path, regex, sample_bad и сообщение исправления"
            continue
        fi
        printf '%s\n' "$did" >> "$TMP_ROOT/seen_d_ids.txt"

        cfg_err=0
        printf '%s\n' "$dbad" > "$d_sample"
        run_rc bash "$SCRIPT_DIR/rules-check.sh" --root "$fixture" --config-dir "$config_dir" --deps-id "$did" --file "$d_sample"
        if [ "$LAST_RC" -eq 2 ]; then
            cfg_err=1
            note_err "deps-rules.list правило «$did» — ошибка конфигурации/regex (rc=2): $(head -n 2 "$TMP_ROOT/last.log")"
        elif [ "$LAST_RC" -ne 1 ] || ! grep -qF "[$did]" "$TMP_ROOT/last.log"; then
            note_err "deps-rules.list правило «$did» НЕ поймало пример запрещённого импорта sample_bad (ожидался rc=1, получено rc=$LAST_RC). Исправь regex или sample_bad."
        fi

        if [ "$cfg_err" -eq 0 ] && [ -n "$dgood" ]; then
            printf '%s\n' "$dgood" > "$d_sample"
            run_rc bash "$SCRIPT_DIR/rules-check.sh" --root "$fixture" --config-dir "$config_dir" --deps-id "$did" --file "$d_sample"
            if [ "$LAST_RC" -eq 2 ]; then
                note_err "deps-rules.list правило «$did» вернуло ошибку конфигурации на sample_good (rc=2): $(head -n 2 "$TMP_ROOT/last.log")"
            elif [ "$LAST_RC" -ne 0 ]; then
                note_err "deps-rules.list правило «$did» ложно сработало на разрешённом импорте sample_good (ожидался rc=0, получено rc=$LAST_RC): $(head -n 2 "$TMP_ROOT/last.log")"
            fi
        elif [ "$cfg_err" -eq 0 ]; then
            note_warn "deps-rules.list правило «$did» без sample_good — проверка на ложные срабатывания пропущена"
        fi
    done < "$dlist"
fi

if [ -f "$TMP_ROOT/seen_d_ids.txt" ]; then
    dup_d="$(LC_ALL=C sort "$TMP_ROOT/seen_d_ids.txt" | uniq -d || true)"
    [ -z "$dup_d" ] || note_err "дублирующиеся id в deps-rules.list: $dup_d"
fi

if [ "$errors" -gt 0 ]; then
    printf 'SELF-TEST FAIL: ошибок — %s (предупреждений — %s). Проверены механизмы набора и правил: rules.list=%s, deps-rules.list=%s. Исправь записи .list (не скрипты механизмов) или перенеси ненадёжно проверяемые через regex правила обратно в текст профиля/карты.\n' "$errors" "$warnings" "$r_count" "$d_count" >&2
    exit 1
fi

printf 'SELF-TEST OK: механизмы и правила проверены на подсаданных ошибках (rules.list=%s, deps-rules.list=%s, предупреждений=%s)\n' "$r_count" "$d_count" "$warnings"
exit 0
