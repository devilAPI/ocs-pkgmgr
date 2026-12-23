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
        exit 0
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
        if [ -n "${names// /}" ]; then
            data=$(printf '%s\n' "$data" | while read -r n rest; do
                [ -n "$n" ] || continue
                for nm in $names; do
                    if [ "$n" = "$nm" ]; then printf '%s %s\n' "$n" "$rest"; break; fi
                done
            done)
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
                printf 'Error: No available formula with the name "%s".\n' "$pkg" >&2
                exit 1
            fi
        done
        printf '%s\n' "==> Installing $pkg"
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
    services)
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
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
