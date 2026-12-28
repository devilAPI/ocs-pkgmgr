#!/bin/bash
#
# tests/test-pkgmgr-macos.sh - test suite for the macOS (Homebrew) pkgmgr
# provider scripts.
#
# Run from the repo root:  bash tests/test-pkgmgr-macos.sh
#
# The provider scripts are portable bash: the macOS-specific behaviour
# (brew, sudo delegation, console-user detection) is feature-detected in
# the SCRIPTS, so the suite runs on Linux with fake brew / fake sudo shims
# in a temp PATH directory. Every brew invocation of the fake shims is
# recorded to a call-counter file used for cache and fallback assertions.
#
# Bash 3.2 compatible.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COLLECTOR="$ROOT/pkgmgr/backend/pkgmgr/scripts/macos/brew-collector.sh"
RUNNER="$ROOT/pkgmgr/backend/pkgmgr/scripts/macos/brew-runner.sh"

PASS=0
FAIL=0

ok()   { printf 'ok   - %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL - %s\n' "$1"; FAIL=$((FAIL + 1)); }

# check DESC RC [DETAIL] - pass when RC is 0
check() {
    if [ "$2" -eq 0 ]; then
        ok "$1"
    else
        fail "$1${3:+ [$3]}"
    fi
}

# assert_eq DESC ACTUAL EXPECTED
assert_eq() {
    if [ "$2" = "$3" ]; then
        ok "$1"
    else
        fail "$1 (expected [$3], got [$2])"
    fi
}

# assert_contains DESC HAYSTACK NEEDLE (fixed-string)
assert_contains() {
    if printf '%s' "$2" | grep -qF -- "$3"; then
        ok "$1"
    else
        fail "$1 (missing [$3])"
    fi
}

# assert_not_contains DESC HAYSTACK NEEDLE (fixed-string)
assert_not_contains() {
    if printf '%s' "$2" | grep -qF -- "$3"; then
        fail "$1 (unexpected [$3])"
    else
        ok "$1"
    fi
}

# file_contains DESC FILE PATTERN (extended regex)
file_contains() {
    if grep -qE -- "$3" "$2" 2>/dev/null; then
        ok "$1"
    else
        fail "$1 (pattern [$3] not found in $2)"
    fi
}

# file_not_contains DESC FILE PATTERN (extended regex)
file_not_contains() {
    if grep -qE -- "$3" "$2" 2>/dev/null; then
        fail "$1 (pattern [$3] unexpectedly found in $2)"
    else
        ok "$1"
    fi
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pkgmgr-macos-tests.XXXXXX")"
if [ -z "$WORK" ] || [ ! -d "$WORK" ]; then
    echo "FAIL - cannot create test work dir" >&2
    exit 1
fi
cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

# ------------------------------------------------------------ prerequisites --
if ! command -v python3 >/dev/null 2>&1; then
    echo "FAIL - python3 is required to validate the JSON output" >&2
    exit 1
fi

# json_rows FILE -> number of rows in the JSON array
json_rows() {
    python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$1"
}

# json_field FILE ROW-INDEX KEY -> value as printed by python (bools: True/False)
json_field() {
    python3 -c 'import json,sys; rows=json.load(open(sys.argv[1])); print(rows[int(sys.argv[2])][sys.argv[3]])' "$1" "$2" "$3"
}

# json_find FILE KEY VALUE -> row index or -1
json_find() {
    python3 -c '
import json, sys
rows = json.load(open(sys.argv[1]))
for i, r in enumerate(rows):
    if r.get(sys.argv[2]) == sys.argv[3]:
        print(i)
        sys.exit(0)
print(-1)
' "$1" "$2" "$3"
}

# ------------------------------------------------------------ fake shims ------
# Fake brew shim: answers the exact commands the provider scripts issue,
# configured through FAKE_BREW_* environment variables, and records every
# invocation to $FAKE_BREW_CALLS (the call counter).
make_fake_brew() {
    mkdir -p "$1"
    cat >"$1/brew" <<'EOF'
#!/bin/bash
# fake brew for the pkgmgr macOS test suite
printf '%s\n' "$*" >> "${FAKE_BREW_CALLS:?fake brew: FAKE_BREW_CALLS not set}"
for w in ${FAKE_BREW_SLEEP_ON:-}; do
    [ "$1" = "$w" ] && sleep 300
done
cmd="$1"
shift
case "$cmd" in
    --version)
        printf '%s\n' "${FAKE_BREW_VERSION:-Homebrew 4.2.21}"
        exit "${FAKE_BREW_VERSION_RC:-0}"
        ;;
    list)
        data="${FAKE_BREW_LIST:-}"
        cask=0
        names=""
        for a in "$@"; do
            case "$a" in
                --cask)     cask=1 ;;
                --versions) ;;
                -*) ;;
                *)          names="$names $a" ;;
            esac
        done
        [ "$cask" -eq 1 ] && data="${FAKE_BREW_CASK_LIST:-}"
        case " $* " in
            *' --pinned '*) data="${FAKE_BREW_PINNED:-}" ;;
        esac
        if [ -n "${names// /}" ]; then
            data=$(printf '%s\n' "$data" | while read -r n rest; do
                [ -n "$n" ] || continue
                for nm in $names; do
                    if [ "$n" = "$nm" ]; then printf '%s %s\n' "$n" "$rest"; break; fi
                done
            done)
        fi
        if [ "$cask" -eq 1 ]; then
            list_rc="${FAKE_BREW_CASK_LIST_RC:-0}"
        else
            list_rc="${FAKE_BREW_LIST_RC:-0}"
        fi
        if [ "$list_rc" -ne 0 ]; then
            printf 'Error: fake brew list failed (cask=%s exit=%s)\n' "$cask" "$list_rc" >&2
            exit "$list_rc"
        fi
        [ -n "$data" ] && printf '%s\n' "$data"
        exit 0
        ;;
    outdated)
        [ -n "${FAKE_BREW_OUTDATED:-}" ] && printf '%s\n' "$FAKE_BREW_OUTDATED"
        exit "${FAKE_BREW_OUTDATED_RC:-0}"
        ;;
    update)
        printf '%s\n' "Updated Homebrew from 12345678 to 23456789."
        exit 0
        ;;
    install)
        cask=0
        pkg=""
        for a in "$@"; do
            case "$a" in
                --cask) cask=1 ;;
                -*) ;;
                *)      pkg="$a" ;;
            esac
        done
        for bad in ${FAKE_BREW_CASK_ONLY:-}; do
            if [ "$bad" = "$pkg" ] && [ "$cask" -eq 0 ]; then
                printf 'Error: No available formula with the name "%s". Found a cask named "%s" instead.\n' "$pkg" "$pkg" >&2
                exit 1
            fi
        done
        for bad in ${FAKE_BREW_INSTALL_FAIL:-}; do
            if [ "$bad" = "$pkg" ]; then
                if [ -n "${FAKE_BREW_INSTALL_ERROR:-}" ]; then
                    printf '%s\n' "$FAKE_BREW_INSTALL_ERROR" >&2
                else
                    printf 'Error: No available formula with the name "%s".\n' "$pkg" >&2
                fi
                exit 1
            fi
        done
        printf '%s\n' "==> Installing $pkg"
        [ -z "${FAKE_BREW_INSTALL_OUTPUT:-}" ] || printf '%s\n' "$FAKE_BREW_INSTALL_OUTPUT"
        exit 0
        ;;
    upgrade)
        cask=0
        pkg=""
        for a in "$@"; do
            case "$a" in
                --cask) cask=1 ;;
                -*) ;;
                *)      pkg="$a" ;;
            esac
        done
        for bad in ${FAKE_BREW_UPGRADE_FAIL:-}; do
            if [ "$bad" = "$pkg" ] && [ -n "$pkg" ]; then
                printf 'Error: %s not upgraded.\n' "$pkg" >&2
                exit 1
            fi
        done
        if [ -n "$pkg" ]; then
            printf '%s\n' "==> Upgrading $pkg"
        else
            printf '%s\n' "==> Upgrading outdated packages"
        fi
        exit 0
        ;;
    uninstall)
        cask=0
        pkg=""
        for a in "$@"; do
            case "$a" in
                --cask) cask=1 ;;
                -*) ;;
                *)      pkg="$a" ;;
            esac
        done
        for bad in ${FAKE_BREW_UNINSTALL_FAIL:-}; do
            if [ "$bad" = "$pkg" ] && [ "$cask" -eq 0 ]; then
                printf 'Error: No available formula with the name "%s".\n' "$pkg" >&2
                exit 1
            fi
        done
        if [ "$cask" -eq 1 ]; then
            printf '%s\n' "==> Uninstalling Cask $pkg"
        else
            printf '%s\n' "==> Uninstalling $pkg"
        fi
        exit 0
        ;;
    reinstall)
        cask=0
        pkg=""
        for a in "$@"; do
            case "$a" in
                --cask) cask=1 ;;
                -*) ;;
                *)      pkg="$a" ;;
            esac
        done
        for bad in ${FAKE_BREW_REINSTALL_FAIL:-}; do
            if [ "$bad" = "$pkg" ] && [ "$cask" -eq 0 ]; then
                printf 'Error: No available formula with the name "%s".\n' "$pkg" >&2
                exit 1
            fi
        done
        if [ "$cask" -eq 1 ]; then
            printf '%s\n' "==> Reinstalling Cask $pkg"
        else
            printf '%s\n' "==> Reinstalling $pkg"
        fi
        exit 0
        ;;
    pin)
        printf '==> Pinning %s\n' "${!#}"
        exit "${FAKE_BREW_PIN_RC:-0}"
        ;;
    unpin)
        printf '==> Unpinning %s\n' "${!#}"
        exit 0
        ;;
    services)
        sub="${1:-}"
        [ $# -eq 0 ] || shift
        case "$sub" in
            stop)
                exit "${FAKE_BREW_SERVICE_STOP_RC:-0}"
                ;;
            list)
                [ -z "${FAKE_BREW_SERVICES_LIST:-}" ] || printf '%s\n' "$FAKE_BREW_SERVICES_LIST"
                exit "${FAKE_BREW_SERVICES_LIST_RC:-0}"
                ;;
        esac
        exit 0
        ;;
    *)
        printf 'fake brew: unhandled arguments: %s\n' "$*" >&2
        exit 1
        ;;
esac
EOF
    chmod +x "$1/brew"
}

# Fake sudo shim: records the invocation, strips sudo options, execs the rest.
make_fake_sudo() {
    mkdir -p "$1"
    cat >"$1/sudo" <<'EOF'
#!/bin/bash
# fake sudo for the pkgmgr macOS test suite
printf '%s\n' "sudo $*" >> "${FAKE_SUDO_CALLS:?fake sudo: FAKE_SUDO_CALLS not set}"
while [ $# -gt 0 ]; do
    case "$1" in
        -u) shift 2 ;;
        -*) shift ;;
        *)  break ;;
    esac
done
exec "$@"
EOF
    chmod +x "$1/sudo"
}

# Restricted core tools for explicitly exercising the no-gtimeout watchdog.
# gtimeout and timeout are deliberately not linked into this directory.
make_core_bin() {
    mkdir -p "$1"
    local t p
    for t in bash date find mkdir cat tr awk grep sed sort head tail sleep rm mv chmod mktemp pkill id stat dirname paste python3; do
        p=$(command -v "$t" 2>/dev/null)
        [ -z "$p" ] || ln -sf "$p" "$1/$t"
    done
}

# run_collector OUTFILE [extra env assignments...]
#   Runs the collector with a clean environment (only PATH and the passed
#   assignments), so no stray user env leaks into the scripts.
run_collector() {
    local outfile="$1"
    shift
    env -i PATH="/usr/bin:/bin" "$@" \
        bash "$COLLECTOR" >"$outfile" 2>"${outfile}.stderr"
    return $?
}

# run_runner OUTFILE [extra env assignments...] -- runner args via RUNNER_ARGS
run_runner() {
    local outfile="$1"
    shift
    env -i PATH="/usr/bin:/bin" "$@" \
        bash "$RUNNER" $RUNNER_ARGS >"$outfile" 2>"${outfile}.stderr"
    return $?
}

echo "== syntax checks =="
bash -n "$COLLECTOR" 2>"$WORK/collector.bashn"
check "bash -n brew-collector.sh" $? "$(cat "$WORK/collector.bashn")"
bash -n "$RUNNER" 2>"$WORK/runner.bashn"
check "bash -n brew-runner.sh" $? "$(cat "$WORK/runner.bashn")"

# ========================================================================
echo "== 1. machine without brew =="
T1="$WORK/no-brew"
mkdir -p "$T1"
run_collector "$T1/out.json" "PKG_CACHE_DIR=$T1/last-scan.json" "PKG_LOG_DIR=$T1/logs"
check "no brew: collector exits 0" $?
assert_eq "no brew: stdout is a single line" "$(wc -l <"$T1/out.json")" "1"
assert_eq "no brew: nothing on stderr" "$(wc -c <"$T1/out.json.stderr")" "0"
assert_eq "no brew: valid JSON array" \
    "$(python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$T1/out.json" >/dev/null 2>&1; echo $?)" "0"
assert_eq "no brew: exactly one state-only row" "$(json_rows "$T1/out.json")" "1"
assert_eq "no brew: pm_available=false" "$(json_field "$T1/out.json" 0 pm_available)" "False"
assert_eq "no brew: empty id" "$(json_field "$T1/out.json" 0 id)" ""
assert_eq "no brew: empty name" "$(json_field "$T1/out.json" 0 name)" ""
assert_eq "no brew: empty version" "$(json_field "$T1/out.json" 0 version)" ""
ERROR_TXT=$(json_field "$T1/out.json" 0 error)
check "no brew: error explains the situation" $([ -n "$ERROR_TXT" ] ; echo $?) "error=$ERROR_TXT"
assert_eq "no brew: manager is brew" "$(json_field "$T1/out.json" 0 manager)" "brew"
assert_eq "no brew: manager_available=false" "$(json_field "$T1/out.json" 0 manager_available)" "False"
assert_eq "no brew: manager_version is empty" "$(json_field "$T1/out.json" 0 manager_version)" ""
assert_eq "no brew: manager_error preserves the precise error" "$(json_field "$T1/out.json" 0 manager_error)" "$ERROR_TXT"
assert_eq "no brew: exactly 14 keys in schema order" "$(python3 -c 'import json,sys; print(",".join(json.load(open(sys.argv[1]))[0].keys()))' "$T1/out.json")" "id,name,version,available_version,is_upgradable,source,manager,scope,pm_available,pm_version,error,manager_available,manager_version,manager_error"

# ========================================================================
echo "== 2. fake brew: formula and cask rows =="
T2="$WORK/rows"
FB2="$T2/bin"
make_fake_brew "$FB2"
mkdir -p "$T2/logs"
: >"$T2/calls"
run_collector "$T2/out.json" \
    "PATH=$FB2:/usr/bin:/bin" \
    "PKG_CACHE_DIR=$T2/last-scan.json" \
    "PKG_LOG_DIR=$T2/logs" \
    "FAKE_BREW_CALLS=$T2/calls" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\npython@3.12 3.12.3 3.12.2\nvim 9.1')" \
    "FAKE_BREW_CASK_LIST=$(printf 'firefox 126.0\ngoogle-chrome 125.0.1')"
check "fake brew: collector exits 0" $?
assert_eq "fake brew: stdout is a single line" "$(wc -l <"$T2/out.json")" "1"
assert_eq "fake brew: nothing on stderr" "$(wc -c <"$T2/out.json.stderr")" "0"
assert_eq "fake brew: 5 rows (3 formulae + 2 casks)" "$(json_rows "$T2/out.json")" "5"
WGET_ROW=$(json_find "$T2/out.json" id wget)
FFOX_ROW=$(json_find "$T2/out.json" id firefox)
CHROME_ROW=$(json_find "$T2/out.json" id google-chrome)
PY_ROW=$(json_find "$T2/out.json" id 'python@3.12')
check "fake brew: wget row found" $([ "$WGET_ROW" -ge 0 ] ; echo $?)
check "fake brew: firefox row found" $([ "$FFOX_ROW" -ge 0 ] ; echo $?)
assert_eq "fake brew: wget source=homebrew" "$(json_field "$T2/out.json" "$WGET_ROW" source)" "homebrew"
assert_eq "fake brew: wget version" "$(json_field "$T2/out.json" "$WGET_ROW" version)" "1.21.4"
assert_eq "fake brew: wget manager=brew" "$(json_field "$T2/out.json" "$WGET_ROW" manager)" "brew"
assert_eq "fake brew: wget scope=machine" "$(json_field "$T2/out.json" "$WGET_ROW" scope)" "machine"
assert_eq "fake brew: firefox source=cask" "$(json_field "$T2/out.json" "$FFOX_ROW" source)" "cask"
assert_eq "fake brew: firefox version" "$(json_field "$T2/out.json" "$FFOX_ROW" version)" "126.0"
assert_eq "fake brew: firefox manager=brew" "$(json_field "$T2/out.json" "$FFOX_ROW" manager)" "brew"
assert_eq "fake brew: chrome manager=brew" "$(json_field "$T2/out.json" "$CHROME_ROW" manager)" "brew"
assert_eq "fake brew: python@3.12 version uses first token" "$(json_field "$T2/out.json" "$PY_ROW" version)" "3.12.3"
assert_eq "fake brew: pm_available=true" "$(json_field "$T2/out.json" "$WGET_ROW" pm_available)" "True"
assert_eq "fake brew: pm_version first line of brew --version" "$(json_field "$T2/out.json" "$WGET_ROW" pm_version)" "Homebrew 4.2.21"
ALL_BREW=$(python3 -c 'import json,sys; rows=json.load(open(sys.argv[1])); print(all(r["manager"]=="brew" and r["scope"]=="machine" for r in rows))' "$T2/out.json")
assert_eq "fake brew: manager=brew and scope=machine on every row" "$ALL_BREW" "True"
assert_eq "fake brew: no redundant state-only row beside package rows" "$(python3 -c 'import json,sys; print(sum(1 for r in json.load(open(sys.argv[1])) if not r["id"]))' "$T2/out.json")" "0"
assert_eq "fake brew: manager_available=true on package rows" "$(json_field "$T2/out.json" "$WGET_ROW" manager_available)" "True"
assert_eq "fake brew: manager_version on package rows" "$(json_field "$T2/out.json" "$WGET_ROW" manager_version)" "Homebrew 4.2.21"
assert_eq "fake brew: manager_error empty on healthy package rows" "$(json_field "$T2/out.json" "$WGET_ROW" manager_error)" ""
assert_eq "fake brew: every row has exactly 14 keys in schema order" "$(python3 -c 'import json,sys; expected="id,name,version,available_version,is_upgradable,source,manager,scope,pm_available,pm_version,error,manager_available,manager_version,manager_error".split(","); print(all(list(r.keys()) == expected for r in json.load(open(sys.argv[1]))))' "$T2/out.json")" "True"

# ========================================================================
echo "== 3. outdated rows: is_upgradable and available_version =="
T3="$WORK/outdated"
FB3="$T3/bin"
make_fake_brew "$FB3"
mkdir -p "$T3/logs"
: >"$T3/calls"
run_collector "$T3/out.json" \
    "PATH=$FB3:/usr/bin:/bin" \
    "PKG_CACHE_DIR=$T3/last-scan.json" \
    "PKG_LOG_DIR=$T3/logs" \
    "FAKE_BREW_CALLS=$T3/calls" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\nvim 9.1')" \
    "FAKE_BREW_CASK_LIST=$(printf 'firefox 126.0\ngoogle-chrome 125.0.1')" \
    "FAKE_BREW_OUTDATED=$(printf 'wget (1.21.4 -> 1.21.5)\nfirefox (126.0 -> 126.0.1)')"
check "outdated: collector exits 0" $?
WGET_ROW=$(json_find "$T3/out.json" id wget)
FFOX_ROW=$(json_find "$T3/out.json" id firefox)
CHROME_ROW=$(json_find "$T3/out.json" id google-chrome)
VIM_ROW=$(json_find "$T3/out.json" id vim)
assert_eq "outdated: wget is_upgradable=true" "$(json_field "$T3/out.json" "$WGET_ROW" is_upgradable)" "True"
assert_eq "outdated: wget available_version parsed from (x -> y)" "$(json_field "$T3/out.json" "$WGET_ROW" available_version)" "1.21.5"
assert_eq "outdated: firefox (cask) is_upgradable=true" "$(json_field "$T3/out.json" "$FFOX_ROW" is_upgradable)" "True"
assert_eq "outdated: firefox available_version" "$(json_field "$T3/out.json" "$FFOX_ROW" available_version)" "126.0.1"
assert_eq "outdated: google-chrome is_upgradable=false" "$(json_field "$T3/out.json" "$CHROME_ROW" is_upgradable)" "False"
assert_eq "outdated: google-chrome available_version empty" "$(json_field "$T3/out.json" "$CHROME_ROW" available_version)" ""
assert_eq "outdated: vim is_upgradable=false" "$(json_field "$T3/out.json" "$VIM_ROW" is_upgradable)" "False"

# ========================================================================
echo "== 4. local cache: one-day refresh, brew not called on hit =="
T4="$WORK/cache"
FB4="$T4/bin"
make_fake_brew "$FB4"
mkdir -p "$T4/logs"
: >"$T4/calls"
run_collector "$T4/run1.json" \
    "PATH=$FB4:/usr/bin:/bin" \
    "PKG_CACHE_DIR=$T4/last-scan.json" \
    "PKG_LOG_DIR=$T4/logs" \
    "FAKE_BREW_CALLS=$T4/calls" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\nvim 9.1')" \
    "FAKE_BREW_CASK_LIST=firefox 126.0"
check "cache: first run exits 0" $?
CALLS_AFTER_RUN1=$(grep -c . "$T4/calls")
run_collector "$T4/run2.json" \
    "PATH=$FB4:/usr/bin:/bin" \
    "PKG_CACHE_DIR=$T4/last-scan.json" \
    "PKG_LOG_DIR=$T4/logs" \
    "FAKE_BREW_CALLS=$T4/calls" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\nvim 9.1')" \
    "FAKE_BREW_CASK_LIST=firefox 126.0"
check "cache: second run exits 0" $?
CALLS_AFTER_RUN2=$(grep -c . "$T4/calls")
assert_eq "cache: identical output on second run" "$(cmp -s "$T4/run1.json" "$T4/run2.json"; echo $?)" "0"
assert_eq "cache: fake brew not called on second run" "$CALLS_AFTER_RUN2" "$CALLS_AFTER_RUN1"
check "cache: cache file written" $([ -s "$T4/last-scan.json" ]; echo $?)
assert_eq "cache: cached content matches stdout" "$(cmp -s "$T4/run1.json" "$T4/last-scan.json"; echo $?)" "0"
# --no-cache must bypass the cache and re-scan
env -i PATH="$FB4:/usr/bin:/bin" \
    PKG_CACHE_DIR="$T4/last-scan.json" PKG_LOG_DIR="$T4/logs" FAKE_BREW_CALLS="$T4/calls" \
    FAKE_BREW_LIST="$(printf 'wget 1.21.4\nvim 9.1')" FAKE_BREW_CASK_LIST="firefox 126.0" \
    bash "$COLLECTOR" --no-cache >"$T4/run3b.json" 2>/dev/null
CALLS_AFTER_RUN3=$(grep -c . "$T4/calls")
check "cache: --no-cache re-scans (brew called again)" $([ "$CALLS_AFTER_RUN3" -gt "$CALLS_AFTER_RUN2" ]; echo $?)

# ========================================================================
echo "== 5. runner Install: brew install with right args, no cask fallback =="
T5="$WORK/install"
FB5="$T5/bin"
make_fake_brew "$FB5"
mkdir -p "$T5/logs"
: >"$T5/calls"
RUNNER_ARGS="-Mode Install -PackageId wget"
run_runner "$T5/out.txt" \
    "PATH=$FB5:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T5/logs" \
    "FAKE_BREW_CALLS=$T5/calls" \
    "FAKE_BREW_LIST=vim 9.1"
check "runner Install: exit 0" $? "$(cat "$T5/out.txt")"
assert_eq "runner Install: single-line SUCCESS summary" "$(head -n 1 "$T5/out.txt")" "SUCCESS: brew Install wget completed"
assert_eq "runner Install: only one stdout line" "$(wc -l <"$T5/out.txt")" "1"
assert_eq "runner Install: successful stderr remains empty" "$(wc -c <"$T5/out.txt.stderr")" "0"
file_contains "runner Install: brew install called with right args" "$T5/calls" '^install wget$'
file_not_contains "runner Install: cask fallback NOT tried" "$T5/calls" 'install --cask'

# ========================================================================
echo "== 6. runner Install of a cask-only id: --cask fallback =="
T6="$WORK/cask-fallback"
FB6="$T6/bin"
make_fake_brew "$FB6"
mkdir -p "$T6/logs"
: >"$T6/calls"
RUNNER_ARGS="-Mode Install -PackageId slack"
run_runner "$T6/out.txt" \
    "PATH=$FB6:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T6/logs" \
    "FAKE_BREW_CALLS=$T6/calls" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_CASK_ONLY=slack"
check "runner cask fallback: exit 0" $? "$(cat "$T6/out.txt")"
assert_eq "runner cask fallback: SUCCESS summary" "$(head -n 1 "$T6/out.txt")" "SUCCESS: brew Install slack completed"
file_contains "runner cask fallback: formula install attempted first" "$T6/calls" '^install slack$'
file_contains "runner cask fallback: brew install --cask called" "$T6/calls" '^install --cask slack$'

# ========================================================================
echo "== 7. runner UpgradeAll with nothing outdated =="
T7="$WORK/upgradeall-uptodate"
FB7="$T7/bin"
make_fake_brew "$FB7"
mkdir -p "$T7/logs"
: >"$T7/calls"
RUNNER_ARGS="-Mode UpgradeAll"
run_runner "$T7/out.txt" \
    "PATH=$FB7:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T7/logs" \
    "FAKE_BREW_CALLS=$T7/calls" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_OUTDATED="
check "runner UpgradeAll (up-to-date): exit 0" $? "$(cat "$T7/out.txt")"
assert_eq "runner UpgradeAll (up-to-date): ALREADY-UP-TO-DATE summary" "$(head -n 1 "$T7/out.txt")" "ALREADY-UP-TO-DATE"
file_not_contains "runner UpgradeAll (up-to-date): no brew update run" "$T7/calls" '^update$'
file_not_contains "runner UpgradeAll (up-to-date): no brew upgrade run" "$T7/calls" '^upgrade'

# ========================================================================
echo "== 8. runner with an unknown id =="
T8="$WORK/unknown-id"
FB8="$T8/bin"
make_fake_brew "$FB8"
mkdir -p "$T8/logs"
: >"$T8/calls"
RUNNER_ARGS="-Mode Install -PackageId notapack"
run_runner "$T8/out.txt" \
    "PATH=$FB8:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T8/logs" \
    "FAKE_BREW_CALLS=$T8/calls" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_INSTALL_FAIL=notapack"
RC8=$?
assert_eq "runner unknown id: exit 1" "$RC8" "1"
assert_contains "runner unknown id: FAILURE summary with exit code" "$(cat "$T8/out.txt")" "FAILURE exit="
assert_contains "runner unknown id: FAILURE summary carries log tail" "$(cat "$T8/out.txt")" "No available formula"
assert_contains "runner unknown id: failure marker reaches agent stderr" "$(cat "$T8/out.txt.stderr")" "FAILURE exit="
assert_contains "runner unknown id: bounded log tail reaches agent stderr" "$(cat "$T8/out.txt.stderr")" "No available formula"

# ========================================================================
echo "== 9. root emulation: OCS_PKGMGR_BREW_USER delegates via sudo -u =="
T9="$WORK/root-emulation"
FB9="$T9/bin"
SUDO9="$T9/sudo-bin"
make_fake_brew "$FB9"
make_fake_sudo "$SUDO9"
mkdir -p "$T9/logs"
: >"$T9/calls"
: >"$T9/sudo-calls"
RUNNER_ARGS="-Mode Install -PackageId wget"
run_runner "$T9/runner-out.txt" \
    "PATH=$FB9:$SUDO9:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T9/logs" \
    "FAKE_BREW_CALLS=$T9/calls" \
    "FAKE_SUDO_CALLS=$T9/sudo-calls" \
    "OCS_PKGMGR_BREW_USER=tester" \
    "FAKE_BREW_LIST=vim 9.1"
check "root emulation (runner): exit 0" $? "$(cat "$T9/runner-out.txt")"
SUDO_RUNNER_OUT=$(cat "$T9/sudo-calls")
assert_contains "root emulation (runner): commands run via sudo -u tester" "$SUDO_RUNNER_OUT" "-u tester"
assert_contains "root emulation (runner): install delegated through sudo" "$SUDO_RUNNER_OUT" "install wget"
assert_contains "root emulation (runner): version check delegated through sudo" "$SUDO_RUNNER_OUT" "--version"
run_collector "$T9/collector-out.json" \
    "PATH=$FB9:$SUDO9:/usr/bin:/bin" \
    "PKG_CACHE_DIR=$T9/last-scan.json" \
    "PKG_LOG_DIR=$T9/logs" \
    "FAKE_BREW_CALLS=$T9/calls" \
    "FAKE_SUDO_CALLS=$T9/sudo-calls" \
    "OCS_PKGMGR_BREW_USER=tester" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\nvim 9.1')" \
    "FAKE_BREW_CASK_LIST=firefox 126.0"
check "root emulation (collector): exit 0" $?
assert_eq "root emulation (collector): valid single-line JSON" "$(python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$T9/collector-out.json" >/dev/null 2>&1; echo $?)" "0"
assert_contains "root emulation (collector): scan delegated through sudo -u tester" "$(cat "$T9/sudo-calls")" "sudo -u tester"
assert_contains "root emulation (collector): list --versions delegated" "$(cat "$T9/sudo-calls")" "list --versions"
assert_eq "root emulation (collector): pm_available=true" "$(json_field "$T9/collector-out.json" 0 pm_available)" "True"

# ========================================================================
echo "== 10. timeout: hung brew killed, runner fails fast =="
T10="$WORK/timeout"
FB10="$T10/bin"
make_fake_brew "$FB10"
mkdir -p "$T10/logs"
: >"$T10/calls"
RUNNER_ARGS="-Mode UpgradeAll -TimeoutSeconds 2"
T10_START=$(date +%s)
run_runner "$T10/out.txt" \
    "PATH=$FB10:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T10/logs" \
    "FAKE_BREW_CALLS=$T10/calls" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_OUTDATED=wget (1.21.4 -> 1.21.5)" \
    "FAKE_BREW_SLEEP_ON=upgrade"
T10_RC=$?
T10_END=$(date +%s)
T10_ELAPSED=$((T10_END - T10_START))
assert_eq "timeout: exit 1 on hung brew upgrade" "$T10_RC" "1"
assert_contains "timeout: FAILURE summary" "$(cat "$T10/out.txt")" "FAILURE exit="
check "timeout: runner returned within ~5s (took ${T10_ELAPSED}s)" $([ "$T10_ELAPSED" -le 5 ]; echo $?)
file_contains "timeout: timed-out command recorded" "$T10/calls" '^upgrade --greedy$'

# ========================================================================
echo "== 11. runner Uninstall: right args, idempotent skip =="
T11="$WORK/uninstall"
FB11="$T11/bin"
make_fake_brew "$FB11"
mkdir -p "$T11/logs"
: >"$T11/calls"
RUNNER_ARGS="-Mode Uninstall -PackageId wget"
run_runner "$T11/out.txt" \
    "PATH=$FB11:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T11/logs" \
    "FAKE_BREW_CALLS=$T11/calls" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\nvim 9.1')"
check "runner Uninstall: exit 0" $? "$(cat "$T11/out.txt")"
assert_eq "runner Uninstall: single-line SUCCESS summary" "$(head -n 1 "$T11/out.txt")" "SUCCESS: brew Uninstall wget completed"
assert_eq "runner Uninstall: only one stdout line" "$(wc -l <"$T11/out.txt")" "1"
file_contains "runner Uninstall: brew uninstall called with right args" "$T11/calls" '^uninstall wget$'
file_not_contains "runner Uninstall: no --cask fallback for a formula" "$T11/calls" 'uninstall --cask'
T11b="$WORK/uninstall-absent"
FB11b="$T11b/bin"
make_fake_brew "$FB11b"
mkdir -p "$T11b/logs"
: >"$T11b/calls"
RUNNER_ARGS="-Mode Uninstall -PackageId wget"
run_runner "$T11b/out.txt" \
    "PATH=$FB11b:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T11b/logs" \
    "FAKE_BREW_CALLS=$T11b/calls" \
    "FAKE_BREW_LIST=vim 9.1"
check "runner Uninstall (absent): exit 0" $? "$(cat "$T11b/out.txt")"
assert_eq "runner Uninstall (absent): ALREADY-ABSENT summary" "$(head -n 1 "$T11b/out.txt")" "ALREADY-ABSENT: wget"
file_not_contains "runner Uninstall (absent): no brew uninstall run" "$T11b/calls" '^uninstall'

# ========================================================================
echo "== 12. runner Uninstall of a cask + 'No available formula' retry =="
T12="$WORK/uninstall-cask"
FB12="$T12/bin"
make_fake_brew "$FB12"
mkdir -p "$T12/logs"
: >"$T12/calls"
RUNNER_ARGS="-Mode Uninstall -PackageId firefox"
run_runner "$T12/out.txt" \
    "PATH=$FB12:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T12/logs" \
    "FAKE_BREW_CALLS=$T12/calls" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_CASK_LIST=firefox 126.0"
check "runner Uninstall cask: exit 0" $? "$(cat "$T12/out.txt")"
assert_eq "runner Uninstall cask: SUCCESS summary" "$(head -n 1 "$T12/out.txt")" "SUCCESS: brew Uninstall firefox completed"
file_contains "runner Uninstall cask: known cask uninstalled with --cask" "$T12/calls" '^uninstall --cask firefox$'
T12b="$WORK/uninstall-cask-retry"
FB12b="$T12b/bin"
make_fake_brew "$FB12b"
mkdir -p "$T12b/logs"
: >"$T12b/calls"
RUNNER_ARGS="-Mode Uninstall -PackageId slack"
run_runner "$T12b/out.txt" \
    "PATH=$FB12b:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T12b/logs" \
    "FAKE_BREW_CALLS=$T12b/calls" \
    "FAKE_BREW_LIST=slack 1.0" \
    "FAKE_BREW_UNINSTALL_FAIL=slack"
check "runner Uninstall cask retry: exit 0" $? "$(cat "$T12b/out.txt")"
assert_eq "runner Uninstall cask retry: SUCCESS summary" "$(head -n 1 "$T12b/out.txt")" "SUCCESS: brew Uninstall slack completed"
file_contains "runner Uninstall cask retry: formula uninstall attempted first" "$T12b/calls" '^uninstall slack$'
file_contains "runner Uninstall cask retry: retried with --cask" "$T12b/calls" '^uninstall --cask slack$'

# ========================================================================
echo "== 13. runner Reinstall: happy path, cask, absent = plain install =="
T13="$WORK/reinstall"
FB13="$T13/bin"
make_fake_brew "$FB13"
mkdir -p "$T13/logs"
: >"$T13/calls"
RUNNER_ARGS="-Mode Reinstall -PackageId wget"
run_runner "$T13/out.txt" \
    "PATH=$FB13:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T13/logs" \
    "FAKE_BREW_CALLS=$T13/calls" \
    "FAKE_BREW_LIST=$(printf 'wget 1.21.4\nvim 9.1')"
check "runner Reinstall: exit 0" $? "$(cat "$T13/out.txt")"
assert_eq "runner Reinstall: single-line SUCCESS summary" "$(head -n 1 "$T13/out.txt")" "SUCCESS: brew Reinstall wget completed"
file_contains "runner Reinstall: brew reinstall called with right args" "$T13/calls" '^reinstall wget$'
T13b="$WORK/reinstall-cask"
FB13b="$T13b/bin"
make_fake_brew "$FB13b"
mkdir -p "$T13b/logs"
: >"$T13b/calls"
RUNNER_ARGS="-Mode Reinstall -PackageId firefox"
run_runner "$T13b/out.txt" \
    "PATH=$FB13b:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T13b/logs" \
    "FAKE_BREW_CALLS=$T13b/calls" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_CASK_LIST=firefox 126.0"
check "runner Reinstall cask: exit 0" $? "$(cat "$T13b/out.txt")"
assert_eq "runner Reinstall cask: SUCCESS summary" "$(head -n 1 "$T13b/out.txt")" "SUCCESS: brew Reinstall firefox completed"
file_contains "runner Reinstall cask: known cask reinstalled with --cask" "$T13b/calls" '^reinstall --cask firefox$'
T13c="$WORK/reinstall-absent"
FB13c="$T13c/bin"
make_fake_brew "$FB13c"
mkdir -p "$T13c/logs"
: >"$T13c/calls"
RUNNER_ARGS="-Mode Reinstall -PackageId wget"
run_runner "$T13c/out.txt" \
    "PATH=$FB13c:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T13c/logs" \
    "FAKE_BREW_CALLS=$T13c/calls" \
    "FAKE_BREW_LIST=vim 9.1"
check "runner Reinstall (absent): exit 0" $? "$(cat "$T13c/out.txt")"
assert_eq "runner Reinstall (absent): SUCCESS summary" "$(head -n 1 "$T13c/out.txt")" "SUCCESS: brew Reinstall wget completed"
file_contains "runner Reinstall (absent): falls back to a plain install" "$T13c/calls" '^install wget$'
file_not_contains "runner Reinstall (absent): no brew reinstall on absent package" "$T13c/calls" '^reinstall'
T13d="$WORK/reinstall-cask-retry"
FB13d="$T13d/bin"
make_fake_brew "$FB13d"
mkdir -p "$T13d/logs"
: >"$T13d/calls"
RUNNER_ARGS="-Mode Reinstall -PackageId slack"
run_runner "$T13d/out.txt" \
    "PATH=$FB13d:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T13d/logs" \
    "FAKE_BREW_CALLS=$T13d/calls" \
    "FAKE_BREW_LIST=slack 1.0" \
    "FAKE_BREW_REINSTALL_FAIL=slack"
check "runner Reinstall cask retry: exit 0" $? "$(cat "$T13d/out.txt")"
assert_eq "runner Reinstall cask retry: SUCCESS summary" "$(head -n 1 "$T13d/out.txt")" "SUCCESS: brew Reinstall slack completed"
file_contains "runner Reinstall cask retry: formula reinstall attempted first" "$T13d/calls" '^reinstall slack$'
file_contains "runner Reinstall cask retry: retried with --cask" "$T13d/calls" '^reinstall --cask slack$'

# ========================================================================
echo "== 14. runner: invalid mode rejection =="
T14="$WORK/invalid-mode"
FB14="$T14/bin"
make_fake_brew "$FB14"
mkdir -p "$T14/logs"
: >"$T14/calls"
RUNNER_ARGS="-Mode Destroy -PackageId wget"
run_runner "$T14/out.txt" \
    "PATH=$FB14:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T14/logs" \
    "FAKE_BREW_CALLS=$T14/calls" \
    "FAKE_BREW_LIST=vim 9.1"
RC14=$?
assert_eq "runner invalid mode: exit 1" "$RC14" "1"
assert_contains "runner invalid mode: FAILURE summary with exit code" "$(cat "$T14/out.txt")" "FAILURE exit="
assert_contains "runner invalid mode: summary names the valid modes" "$(cat "$T14/out.txt")" "Uninstall|Reinstall"
file_not_contains "runner invalid mode: no brew invocation" "$T14/calls" 'uninstall'

# ========================================================================
echo "== 15. runner token validation and path-traversal rejection =="
T15="$WORK/tokens"
FB15="$T15/bin"
make_fake_brew "$FB15"
mkdir -p "$T15/logs"
: >"$T15/calls"
long255=$(python3 -c 'print("a" * 255)')
long256=$(python3 -c 'print("a" * 256)')
for token in '-y' '--purge' '~root' '../../tmp/x' '@../..' '@scope/../x' '@scope/.' '/tmp/x' '../tmp/x' '..\tmp\x' '@scope\pkg' '@scope/pkg/extra' '@scope//pkg' '@/pkg' '@scope/' '.' '..' '@scope' '@' '@@scope/package' '@scope/@package' '@scope/-package' '@scope/~package' '@./pkg' '@../pkg' '@scope/..' "$long256"; do
    : >"$T15/calls"
    RUNNER_ARGS="-Mode Install -PackageId $token"
    run_runner "$T15/out.txt" \
        "PATH=$FB15:/usr/bin:/bin" \
        "PKG_LOG_DIR=$T15/logs" \
        "FAKE_BREW_CALLS=$T15/calls" \
        "FAKE_BREW_LIST=vim 9.1"
    rc=$?
    if [ "$rc" -eq 2 ] && grep -qF 'FAILURE exit=2' "$T15/out.txt" &&
       grep -qF 'FAILURE exit=2' "$T15/out.txt.stderr" && [ ! -s "$T15/calls" ]; then
        ok "unsafe PackageId [$token] exits 2 before any brew call"
    else
        fail "unsafe PackageId [$token] was accepted or reached brew (rc=$rc out=$(cat "$T15/out.txt"))"
    fi
done
for token in '@scope/pkg' 'name+test' 'name:test' 'name~test' 'name@test' '.pkg' "$long255"; do
    : >"$T15/calls"
    RUNNER_ARGS="-Mode Install -PackageId $token"
    run_runner "$T15/out.txt" \
        "PATH=$FB15:/usr/bin:/bin" \
        "PKG_LOG_DIR=$T15/logs" \
        "FAKE_BREW_CALLS=$T15/calls" \
        "FAKE_BREW_LIST=vim 9.1"
    rc=$?
    if [ "$rc" -eq 0 ] && grep -qF 'SUCCESS' "$T15/out.txt" &&
       [ ! -s "$T15/out.txt.stderr" ] && grep -qFx "install $token" "$T15/calls"; then
        ok "valid PackageId [$token] is preserved through the brew call"
    else
        fail "valid PackageId [$token] was rejected or changed (rc=$rc out=$(cat "$T15/out.txt"))"
    fi
done
for token in '-y' '--purge' '~root' '../svc' '@scope/pkg' '..\svc' '.' '..' 'name+test' 'name:test' 'name~test' 'name@test' 'approved@+:~' '@svc' '.svc' "$long256"; do
    : >"$T15/calls"
    RUNNER_ARGS="-Mode Install -PackageId wget -StopServices $token"
    run_runner "$T15/out.txt" \
        "PATH=$FB15:/usr/bin:/bin" \
        "PKG_LOG_DIR=$T15/logs" \
        "FAKE_BREW_CALLS=$T15/calls" \
        "FAKE_BREW_LIST=vim 9.1"
    rc=$?
    if [ "$rc" -eq 2 ] && grep -qF 'FAILURE exit=2' "$T15/out.txt" &&
       grep -qF 'FAILURE exit=2' "$T15/out.txt.stderr" && [ ! -s "$T15/calls" ]; then
        ok "unsafe StopServices token [$token] exits 2 before any brew call"
    else
        fail "unsafe StopServices token [$token] was accepted or reached brew (rc=$rc out=$(cat "$T15/out.txt"))"
    fi
done
for token in 'svc' 'name-test' 'name_test' 'name.test' 'Name123' "$long255"; do
    : >"$T15/calls"
    RUNNER_ARGS="-Mode Install -PackageId wget -StopServices $token"
    run_runner "$T15/out.txt" \
        "PATH=$FB15:/usr/bin:/bin" \
        "PKG_LOG_DIR=$T15/logs" \
        "FAKE_BREW_CALLS=$T15/calls" \
        "FAKE_BREW_LIST=vim 9.1"
    rc=$?
    if [ "$rc" -eq 0 ] && grep -qF 'SUCCESS' "$T15/out.txt" &&
       [ ! -s "$T15/out.txt.stderr" ] && grep -qFx "services stop $token" "$T15/calls"; then
        ok "valid StopServices token [$token] is not silently skipped"
    else
        fail "valid StopServices token [$token] was rejected or skipped (rc=$rc out=$(cat "$T15/out.txt"))"
    fi
done

# ========================================================================
echo "== 16. shared runner/collector token contract vectors =="
contract255=$(python3 -c 'print("a" * 255)')
contract256=$(python3 -c 'print("a" * 256)')
scoped255=$(python3 -c 'print("@" + "s" * 121 + "/" + "p" * 132)')
scoped256=$(python3 -c 'print("@" + "s" * 122 + "/" + "p" * 132)')
run_package_contract_vectors() {
    local label=$1 token shown
    for token in 'pkg' 'name+test' 'name:test' 'name~test' 'name@test' '@scope/pkg' '@scope.name/pkg.name' '.pkg' "$contract255" "$scoped255"; do
        shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
        if valid_package_token "$token"; then ok "$label accepts package [$shown]"; else fail "$label rejects valid package [$shown]"; fi
    done
    for token in '' "$contract256" "$scoped256" '-y' '--purge' '~root' '/tmp/x' '../tmp/x' '../../tmp/x' '..\tmp\x' '@scope\pkg' '@scope' '@' '@@scope/package' '@scope/@package' '@scope/-package' '@scope/~package' '@scope/pkg/extra' '@scope//pkg' '@/pkg' '@scope/' '@../..' '@scope/../x' '@scope/.' '@scope/..' '@./pkg' '@../pkg' '.' '..' 'name space' $'name\n' 'päckage'; do
        shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
        if valid_package_token "$token"; then fail "$label accepts invalid package [$shown]"; else ok "$label rejects package [$shown]"; fi
    done
}
run_service_contract_vectors() {
    local label=$1 token shown
    for token in 'svc' 'name-test' 'name_test' 'name.test' 'Name123' "$contract255"; do
        shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
        if valid_service_token "$token"; then ok "$label accepts service [$shown]"; else fail "$label rejects valid service [$shown]"; fi
    done
    for token in '' "$contract256" '-svc' '~svc' '.svc' '.' '..' '@svc' 'name+test' 'name:test' 'name~test' 'name@test' 'approved@+:~' '@scope/pkg' '../svc' '/svc' '..\svc' 'name space' $'name\n' 'svc*'; do
        shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
        if valid_service_token "$token"; then fail "$label accepts invalid service [$shown]"; else ok "$label rejects service [$shown]"; fi
    done
}
extract_between() { # file output start-marker end-marker
    python3 - "$1" "$2" "$3" "$4" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
a = s.index(sys.argv[3])
b = s.index(sys.argv[4], a + len(sys.argv[3]))
Path(sys.argv[2]).write_text(s[a:b])
PY
}
extract_between "$RUNNER" "$T15/contract-runner-package.sh" 'valid_package_segment() {' 'valid_service_token() {'
. "$T15/contract-runner-package.sh"
run_package_contract_vectors 'macOS runner'
extract_between "$RUNNER" "$T15/contract-runner-service.sh" 'valid_service_token() {' 'validate_runner_tokens() {'
. "$T15/contract-runner-service.sh"
run_service_contract_vectors 'macOS runner'
extract_between "$COLLECTOR" "$T15/contract-collector-package.sh" 'valid_package_segment() {' 'add_row() {'
. "$T15/contract-collector-package.sh"
run_package_contract_vectors 'macOS collector'

# ========================================================================
echo "== 17. collector package-ID enforcement and legacy-cache rejection =="
T17="$WORK/collector-contract"
FB17="$T17/bin"
make_fake_brew "$FB17"
mkdir -p "$T17/logs"
: >"$T17/calls"
run_collector "$T17/out.json" \
    "PATH=$FB17:/usr/bin:/bin" \
    "PKG_CACHE_DIR=$T17/last-scan.json" \
    "PKG_LOG_DIR=$T17/logs" \
    "FAKE_BREW_CALLS=$T17/calls" \
    "FAKE_BREW_LIST=$(printf '%s\n' 'name+test 1.0' 'name:test 1.0' 'name~test 1.0' 'name@test 1.0' '@scope/pkg 1.0' '@scope.name/pkg.name 1.0' '.pkg 1.0' '@@scope/package 1.0' '@scope/@package 1.0' '@scope 1.0' '../bad 1.0')"
check "collector contract scan exits 0" $?
for token in 'name+test' 'name:test' 'name~test' 'name@test' '@scope/pkg' '@scope.name/pkg.name' '.pkg'; do
    row=$(json_find "$T17/out.json" id "$token")
    check "collector preserves valid package ID [$token]" $([ "$row" -ge 0 ]; echo $?)
done
assert_eq "collector omits all unsafe package ID rows" "$(python3 -c 'import json,sys; print(sum(1 for r in json.load(open(sys.argv[1])) if r["id"] in ("@@scope/package","@scope/@package","@scope","../bad")))' "$T17/out.json")" "0"
assert_contains "collector marks unsafe IDs as ambiguous" "$(json_field "$T17/out.json" 0 manager_error)" "unsafe package id"
check "collector scan with unsafe IDs is not cached" $([ ! -e "$T17/last-scan.json" ]; echo $?)
assert_eq "collector diagnostics do not leak to stderr" "$(wc -c <"$T17/out.json.stderr")" "0"

T17C="$WORK/collector-cache-contract"
FB17C="$T17C/bin"
make_fake_brew "$FB17C"
mkdir -p "$T17C/logs"
: >"$T17C/calls"
run_collector "$T17C/initial.json" \
    "PATH=$FB17C:/usr/bin:/bin" "PKG_CACHE_DIR=$T17C/last-scan.json" \
    "PKG_LOG_DIR=$T17C/logs" "FAKE_BREW_CALLS=$T17C/calls" \
    "FAKE_BREW_LIST=wget 1.0"
check "healthy cache fixture is created" $([ -s "$T17C/last-scan.json" ]; echo $?)
for badid in '../bad' 7; do
    python3 - "$T17C/last-scan.json" "$badid" <<'PY'
import json, sys
p = sys.argv[1]
rows = json.load(open(p))
bad = sys.argv[2]
value = 7 if bad == '7' else bad
for row in rows:
    if row.get('id'):
        row['id'] = value
        break
with open(p, 'w') as f:
    json.dump(rows, f, separators=(',', ':'))
PY
    before=$(grep -c . "$T17C/calls")
    run_collector "$T17C/fresh.json" \
        "PATH=$FB17C:/usr/bin:/bin" "PKG_CACHE_DIR=$T17C/last-scan.json" \
        "PKG_LOG_DIR=$T17C/logs" "FAKE_BREW_CALLS=$T17C/calls" \
        "FAKE_BREW_LIST=wget 1.0"
    after=$(grep -c . "$T17C/calls")
    check "legacy cache ID [$badid] triggers a fresh scan" $([ "$after" -gt "$before" ]; echo $?)
    assert_eq "legacy cache ID [$badid] is absent from fresh output" "$(json_field "$T17C/fresh.json" 0 id)" "wget"
done

# ========================================================================
echo "== 18. Unix reboot status and bounded dual-stream summaries =="
T18="$WORK/reboot"
FB18="$T18/bin"
make_fake_brew "$FB18"
mkdir -p "$T18/logs"
: >"$T18/calls"
RUNNER_ARGS="-Mode Install -PackageId wget"
run_runner "$T18/out.txt" \
    "PATH=$FB18:/usr/bin:/bin" "PKG_LOG_DIR=$T18/logs" \
    "FAKE_BREW_CALLS=$T18/calls" "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_INSTALL_OUTPUT=Please reboot to complete installation"
rc=$?
assert_eq "Unix observes reboot exit 3010 modulo 256 as 194" "$rc" "194"
assert_contains "reboot marker remains on stdout" "$(cat "$T18/out.txt")" "REBOOT-REQUIRED"
assert_contains "authoritative reboot marker reaches stderr" "$(cat "$T18/out.txt.stderr")" "REBOOT-REQUIRED"

T18B="$WORK/bounded-failure"
FB18B="$T18B/bin"
make_fake_brew "$FB18B"
mkdir -p "$T18B/logs"
: >"$T18B/calls"
long_error=$(python3 -c 'print("x" * 5000)')
run_runner "$T18B/out.txt" \
    "PATH=$FB18B:/usr/bin:/bin" "PKG_LOG_DIR=$T18B/logs" \
    "FAKE_BREW_CALLS=$T18B/calls" "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_INSTALL_FAIL=wget" "FAKE_BREW_INSTALL_ERROR=$long_error"
rc=$?
assert_eq "bounded failure fixture exits 1" "$rc" "1"
python3 - "$T18B/out.txt" "$T18B/out.txt.stderr" <<'PY'
import sys
for path in sys.argv[1:]:
    lines = open(path).read().splitlines()
    assert len(lines) == 1, (path, len(lines))
    assert len(lines[0]) <= 4003, (path, len(lines[0]))
    assert 'FAILURE exit=1' in lines[0] and 'xxx' in lines[0]
PY
check "failure marker and bounded log tail reach stdout and stderr" $?

# ========================================================================
echo "== 19. brew prerelease comparison =="
T19="$WORK/prerelease"
mkdir -p "$T19"
python3 - "$RUNNER" "$T19/version-functions.sh" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
a = s.index('brew_numeric_compare() {')
b = s.index('\nversion_ge() {', a) + 1
Path(sys.argv[2]).write_text(s[a:b])
PY
. "$T19/version-functions.sh"
if brew_version_ge 1.2.3 1.2.3-beta; then ok 'brew release is newer than its prerelease'; else fail 'brew prerelease ordering is wrong'; fi
if ! brew_version_ge 1.2.3-beta 1.2.3; then ok 'brew prerelease is older than release'; else fail 'brew prerelease compared as newer'; fi
if brew_version_ge 1.2.3-beta.10 1.2.3-beta.2; then ok 'brew prerelease numeric segments compare naturally'; else fail 'brew prerelease numeric comparison failed'; fi
if brew_version_ge 1.2.3_1 1.2.3 && brew_version_ge 1.2.3 1.2.3.0; then ok 'brew revisions and trailing zero segments compare correctly'; else fail 'brew revision comparison failed'; fi


# ========================================================================
echo "== 20. runner invalidates the stale collector cache after success =="
T20="$WORK/cache-invalidate"
FB20="$T20/bin"
make_fake_brew "$FB20"
mkdir -p "$T20/logs"
: >"$T20/calls"
# the collector caches its payload for up to 24h; a successful action must
# drop that file or the next inventory re-reports the pre-action state
printf '[]' >"$T20/last-scan.json"
touch -d '2020-01-01 00:00:00' "$T20/last-scan.json" 2>/dev/null || true
RUNNER_ARGS="-Mode Install -PackageId wget"
run_runner "$T20/out.txt" \
    "PATH=$FB20:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T20/logs" \
    "PKG_CACHE_DIR=$T20/last-scan.json" \
    "FAKE_BREW_CALLS=$T20/calls" \
    "FAKE_BREW_LIST=vim 9.1"
check "cache invalidation: runner Install exits 0" $? "$(cat "$T20/out.txt")"
if [ ! -e "$T20/last-scan.json" ]; then
    ok 'cache invalidation: successful action removed the cached scan'
else
    fail 'cache invalidation: stale scan survived a successful action'
fi
# a directory-valued PKG_CACHE_DIR (the Linux convention) is honoured too
mkdir -p "$T20/dircache"
printf '[]' >"$T20/dircache/last-scan.json"
RUNNER_ARGS="-Mode Install -PackageId wget"
run_runner "$T20/out2.txt" \
    "PATH=$FB20:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T20/logs" \
    "PKG_CACHE_DIR=$T20/dircache" \
    "FAKE_BREW_CALLS=$T20/calls" \
    "FAKE_BREW_LIST=vim 9.1"
if [ ! -e "$T20/dircache/last-scan.json" ]; then
    ok 'cache invalidation: directory-valued cache dir is honoured'
else
    fail 'cache invalidation: directory-valued cache dir was not invalidated'
fi
# a failed action must NOT drop the cache (the machine did not change)
printf '[]' >"$T20/keep-scan.json"
RUNNER_ARGS="-Mode Install -PackageId broken"
run_runner "$T20/out3.txt" \
    "PATH=$FB20:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T20/logs" \
    "PKG_CACHE_DIR=$T20/keep-scan.json" \
    "FAKE_BREW_CALLS=$T20/calls" \
    "FAKE_BREW_INSTALL_FAIL=broken"
if [ -e "$T20/keep-scan.json" ]; then
    ok 'cache invalidation: failed action keeps the cached scan'
else
    fail 'cache invalidation: failed action dropped the cached scan'
fi
# UpgradeAll success path invalidates as well
printf '[]' >"$T20/all-scan.json"
RUNNER_ARGS="-Mode UpgradeAll"
run_runner "$T20/out4.txt" \
    "PATH=$FB20:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T20/logs" \
    "PKG_CACHE_DIR=$T20/all-scan.json" \
    "FAKE_BREW_CALLS=$T20/calls" \
    "FAKE_BREW_OUTDATED=wget 9.1 9.2"
if [ ! -e "$T20/all-scan.json" ]; then
    ok 'cache invalidation: UpgradeAll removed the cached scan'
else
    fail 'cache invalidation: UpgradeAll kept the stale cached scan'
fi


# ========================================================================
echo "== 21. UpgradeAll blacklist (policy file) =="
T21="$WORK/blacklist"
FB21="$T21/bin"
make_fake_brew "$FB21"
mkdir -p "$T21/logs"
: >"$T21/calls"
printf 'wget\n' >"$T21/policy.txt"
RUNNER_ARGS="-Mode UpgradeAll -UpgradePolicyFile $T21/policy.txt"
run_runner "$T21/out.txt" \
    "PATH=$FB21:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T21/logs" \
    "FAKE_BREW_CALLS=$T21/calls" \
    "FAKE_BREW_LIST=wget 1.21" \
    "FAKE_BREW_OUTDATED=wget 1.21 1.22"
check "blacklist: UpgradeAll exits 0" $? "$(cat "$T21/out.txt")"
file_contains "blacklist: the excluded formula is pinned before the upgrade" "$T21/calls" '^pin wget$'
file_contains "blacklist: the pin is released afterwards" "$T21/calls" '^unpin wget$'
file_contains "blacklist: the upgrade still runs" "$T21/calls" '^upgrade --greedy$'
if [ "$(grep -n '^pin wget$' "$T21/calls" | cut -d: -f1)" -lt "$(grep -n '^upgrade --greedy$' "$T21/calls" | cut -d: -f1)" ]; then
    ok 'blacklist: the pin is applied before brew upgrades anything'
else
    fail 'blacklist: the pin was applied after the upgrade started'
fi

# an operator pin is left untouched: the runner only releases its own pins
: >"$T21/calls2"
RUNNER_ARGS="-Mode UpgradeAll -UpgradePolicyFile $T21/policy.txt"
run_runner "$T21/out2.txt" \
    "PATH=$FB21:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T21/logs" \
    "FAKE_BREW_CALLS=$T21/calls2" \
    "FAKE_BREW_LIST=wget 1.21" \
    "FAKE_BREW_OUTDATED=wget 1.21 1.22" \
    "FAKE_BREW_PINNED=wget"
check "blacklist: an already-pinned formula still completes" $? "$(cat "$T21/out2.txt")"
file_not_contains "blacklist: an operator pin is never released" "$T21/calls2" '^unpin'

# a failing pin must refuse the upgrade rather than upgrade the package
: >"$T21/calls3"
RUNNER_ARGS="-Mode UpgradeAll -UpgradePolicyFile $T21/policy.txt"
run_runner "$T21/out3.txt" \
    "PATH=$FB21:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T21/logs" \
    "FAKE_BREW_CALLS=$T21/calls3" \
    "FAKE_BREW_LIST=wget 1.21" \
    "FAKE_BREW_OUTDATED=wget 1.21 1.22" \
    "FAKE_BREW_PIN_RC=1"
check "blacklist: a failed pin fails the action" \
    $([ $? -ne 0 ]; echo $?) "$(cat "$T21/out3.txt")"
file_not_contains "blacklist: nothing is upgraded when the pin fails" "$T21/calls3" '^upgrade --greedy$'

# casks cannot be pinned, so a blacklisted cask refuses the upgrade
printf 'slack\n' >"$T21/cask-policy.txt"
: >"$T21/calls4"
RUNNER_ARGS="-Mode UpgradeAll -UpgradePolicyFile $T21/cask-policy.txt"
run_runner "$T21/out4.txt" \
    "PATH=$FB21:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T21/logs" \
    "FAKE_BREW_CALLS=$T21/calls4" \
    "FAKE_BREW_LIST=vim 9.1" \
    "FAKE_BREW_CASK_LIST=slack 4.0" \
    "FAKE_BREW_OUTDATED=slack 4.0 4.1"
check "blacklist: a blacklisted cask fails the action" \
    $([ $? -ne 0 ]; echo $?) "$(cat "$T21/out4.txt")"
file_not_contains "blacklist: no upgrade runs for an unpinnable cask" "$T21/calls4" '^upgrade --greedy$'

# a policy file that cannot be read must fail closed
RUNNER_ARGS="-Mode UpgradeAll -UpgradePolicyFile $T21/missing/policy.txt"
run_runner "$T21/out5.txt" \
    "PATH=$FB21:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T21/logs" \
    "FAKE_BREW_CALLS=$T21/calls" \
    "FAKE_BREW_LIST=wget 1.21" \
    "FAKE_BREW_OUTDATED=wget 1.21 1.22"
check "blacklist: a missing policy file fails closed" \
    $([ $? -ne 0 ]; echo $?) "$(cat "$T21/out5.txt")"

# other modes ignore the policy file
: >"$T21/calls6"
RUNNER_ARGS="-Mode Install -PackageId wget -UpgradePolicyFile $T21/policy.txt"
run_runner "$T21/out6.txt" \
    "PATH=$FB21:/usr/bin:/bin" \
    "PKG_LOG_DIR=$T21/logs" \
    "FAKE_BREW_CALLS=$T21/calls6" \
    "FAKE_BREW_LIST=vim 9.1"
check "blacklist: Install ignores the policy file" $? "$(cat "$T21/out6.txt")"
file_not_contains "blacklist: Install never pins anything" "$T21/calls6" '^pin'

# ========================================================================
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
