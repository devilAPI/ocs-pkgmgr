#!/bin/bash
#
# brew-collector.sh - Homebrew inventory collector for the OCS Inventory v3
#                     pkgmgr extension (macOS).
#
# Collects Homebrew-known installed formulae and casks, pending upgrades and
# the Homebrew client version, and prints a JSON ARRAY of rows on stdout -
# the format the OCS v3 agent expects for a "JSON" retrieval section. STDOUT
# CARRIES ONLY THAT SINGLE-LINE JSON ARRAY; every diagnostic goes to the log
# file, never to stdout or stderr.
#
# Each row is one installed package carrying the machine-level Homebrew
# state (repeated per row so a single section carries everything):
#   {
#     "id": "wget",                   # brew formula/cask name
#     "name": "wget",                 # brew reports no display names
#     "version": "1.21.4",
#     "available_version": "1.21.5",  # non-empty when an upgrade is available
#     "is_upgradable": true,
#     "source": "homebrew",           # "homebrew" for formulae, "cask" for casks
#     "manager": "brew",              # this provider only handles brew
#     "scope": "machine",
#     "pm_available": true,
#     "pm_version": "Homebrew 4.2.21",
#     "error": ""
#   }
#
# On a machine without brew (or with an unusable brew) a single state-only
# row is printed with empty id/name/version, pm_available=false and an
# explaining error - inventory never breaks.
#
# The agent may run this script as root via a LaunchDaemon, and Homebrew
# REFUSES to run as root: every brew invocation is delegated to the console
# user (or $OCS_PKGMGR_BREW_USER when set) via "sudo -u <user> brew ...".
# If no usable non-root user can be found, the state-only row carries the
# error "brew requires a non-root user".
#
# There is no "timeout" command on stock macOS: a portable timeout wrapper
# (gtimeout if installed via coreutils, otherwise a background + poll +
# process-group kill implementation) bounds every brew invocation (120s per
# command).
#
# Bash 3.2 compatible (no mapfile, no associative arrays, no ${var,,}).
#
# Local scan cache: results are refreshed at most once per day
# (PKG_CACHE_DIR, default /var/tmp/ocs-pkgmgr/last-scan.json); --no-cache
# forces a fresh scan.

set -u
umask 077
# Keep every child process in the C locale so string comparisons
# ([[ "$a" > "$b" ]] collation) and any parsed output are deterministic.
export LC_ALL=C LANG=C

# --------------------------------------------------------------- parameters --
BREW_TIMEOUT_SECONDS="${OCS_PKGMGR_TIMEOUT:-120}"
CACHE_FILE="${PKG_CACHE_DIR:-/var/tmp/ocs-pkgmgr/last-scan.json}"
LOG_DIR="${PKG_LOG_DIR:-/var/tmp/ocs-pkgmgr/logs}"
NO_CACHE=0
PM_ERROR=""
SCAN_CACHEABLE=1
SCAN_PARTIAL=0
SCAN_AMBIGUOUS=0
CACHE_TMP=""

# PKG_CACHE_DIR may point at a directory (the convention of the Linux
# provider, where it names the cache DIRECTORY): use last-scan.json inside
# it in that case.
if [ -d "$CACHE_FILE" ]; then
    CACHE_FILE="$CACHE_FILE/last-scan.json"
fi

# ----------------------------------------------------------- log file only --
# BSD and GNU stat are feature-detected by their numeric output.  No fallback
# log directory is used: an unsafe path fails closed before any brew call.
path_owner() {
    local v
    v=$(stat -f %u "$1" 2>/dev/null)
    case "$v" in ''|*[!0-9]*) v=$(stat -c %u "$1" 2>/dev/null) ;; esac
    printf '%s' "$v"
}
path_mode() {
    local v
    v=$(stat -f %Lp "$1" 2>/dev/null)
    case "$v" in ''|*[!0-9]*) v=$(stat -c %a "$1" 2>/dev/null) ;; esac
    printf '%s' "$v"
}
secure_dir() {
    local d="$1" owner mode mode_num
    [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] || return 1
    owner=$(path_owner "$d")
    mode=$(path_mode "$d")
    case "$owner" in ''|*[!0-9]*) return 1 ;; esac
    case "$mode" in ''|*[!0-9]*) return 1 ;; esac
    [ "$owner" -eq "$EUID" ] || return 1
    mode_num=$((0$mode))
    [ $((mode_num & 022)) -eq 0 ] || return 1
    if [ "$EUID" -eq 0 ]; then
        case "$d" in
            /tmp|/tmp/*|/var/tmp|/var/tmp/*|"${TMPDIR:-/nonexistent}"|"${TMPDIR:-/nonexistent}"/*)
                [ $((mode_num & 077)) -eq 0 ] || return 1
                ;;
        esac
    fi
    return 0
}
setup_logging() {
    local candidate="$LOG_DIR/ocs-pkgmgr-brew-collector.log" mode mode_num
    if [ -e "$LOG_DIR" ] || [ -L "$LOG_DIR" ]; then
        secure_dir "$LOG_DIR" || return 1
    else
        mkdir -p "$LOG_DIR" 2>/dev/null || return 1
        secure_dir "$LOG_DIR" || return 1
    fi
    if [ ! -e "$candidate" ] && [ ! -L "$candidate" ]; then
        ( set -C; : >"$candidate" ) 2>/dev/null || :
    fi
    [ -f "$candidate" ] && [ ! -L "$candidate" ] && [ -O "$candidate" ] || return 1
    mode=$(path_mode "$candidate")
    case "$mode" in ''|*[!0-9]*) return 1 ;; esac
    mode_num=$((0$mode))
    [ $((mode_num & 022)) -eq 0 ] || return 1
    chmod 600 "$candidate" 2>/dev/null || return 1
    LOG_FILE="$candidate"
    exec 3>>"$LOG_FILE" 2>/dev/null || return 1
    exec 2>&3
    return 0
}

log_setup_failure() {
    exec 3>>/dev/null 2>/dev/null
    exec 2>&3
    printf '%s\n' '[{"id":"","name":"","version":"","available_version":"","is_upgradable":false,"source":"","manager":"brew","scope":"","pm_available":false,"pm_version":"","error":"secure logging unavailable; scan refused","manager_available":false,"manager_version":"","manager_error":"secure logging unavailable; scan refused"}]'
    exit 0
}
if ! setup_logging; then
    log_setup_failure
fi

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&3
}

usage() {
    printf '%s\n' \
        'usage: brew-collector.sh [--no-cache] [--timeout SECONDS]' \
        '  --no-cache          force a fresh scan (ignore the daily cache)' \
        '  --timeout SECONDS   per-command timeout for brew (default 120)' \
        'env: PKG_CACHE_DIR (default /var/tmp/ocs-pkgmgr/last-scan.json),' \
        '     PKG_LOG_DIR (default /var/tmp/ocs-pkgmgr/logs)' \
        >&3
}

while [ $# -gt 0 ]; do
    case "$1" in
        --no-cache)
            NO_CACHE=1
            ;;
        --timeout)
            if [ $# -lt 2 ]; then
                log "collector: --timeout requires a value"
                exit 1
            fi
            BREW_TIMEOUT_SECONDS="$2"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log "collector: ignoring unknown argument '$1'"
            ;;
    esac
    shift
done

case "$BREW_TIMEOUT_SECONDS" in
    ''|*[!0-9]*) BREW_TIMEOUT_SECONDS=120 ;;
esac
[ "$BREW_TIMEOUT_SECONDS" -lt 1 ] && BREW_TIMEOUT_SECONDS=120

# -------------------------------------------------------------- temp files --
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ocs-pkgmgr-collector.XXXXXX")
if [ -z "$TMP_DIR" ] || [ ! -d "$TMP_DIR" ] || ! secure_dir "$TMP_DIR"; then
    log "FATAL: cannot create a verified private temp dir"
    exit 1
fi
cleanup() {
    [ -z "$CACHE_TMP" ] || rm -f "$CACHE_TMP" 2>/dev/null
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ROWS_FILE="$TMP_DIR/rows.txt"          # installed rows: 6 SEP-separated fields
OUTDATED_FILE="$TMP_DIR/outdated.txt"  # "name<TAB>available" lookup table
VERSION_OUT="$TMP_DIR/version.out"
LIST_OUT="$TMP_DIR/list.out"
CASK_OUT="$TMP_DIR/cask.out"
OUTDATED_OUT="$TMP_DIR/outdated.out"
BREW_ERR="$TMP_DIR/brew.err"
FINAL_FILE="$TMP_DIR/final.txt"
TIMEOUT_FLAG="$TMP_DIR/timedout.flag"

SEP=$'\037'   # ASCII unit separator, never part of a brew package name

# ------------------------------------------------- portable timeout runner --
# run_timed SECS OUTFILE ERRFILE CMD ARGS...
#   Runs CMD with stdout -> OUTFILE and stderr -> ERRFILE, enforcing a
#   timeout. Returns the command's exit status, or 124 on timeout.
#   macOS ships no "timeout" command: prefer gtimeout (coreutils via brew)
#   when present; otherwise run the command as a background job under job
#   control (own process group) with a watchdog that, once the budget is
#   spent, flags the timeout and kills the child's whole process group -
#   the child AND its descendants. The watchdog approach lets fast commands
#   return immediately (no polling latency) while only needing POSIX sleep.
run_timed() {
    if command -v gtimeout >/dev/null 2>&1; then
        local secs="$1" outfile="$2" errfile="$3"
        shift 3
        gtimeout --kill-after=2 "$secs" "$@" >"$outfile" 2>"$errfile"
        return $?
    fi
    local secs="$1" outfile="$2" errfile="$3"
    shift 3
    local pid wdpid rc flag sleep_file spid src
    flag=$(mktemp "$TMP_DIR/timeout.XXXXXX" 2>/dev/null) || return 125
    rm -f "$flag"
    sleep_file="$flag.sleep"
    set -m                                   # new process group per job
    "$@" >"$outfile" 2>"$errfile" &
    pid=$!
    (
        spid=""
        trap '[ -n "$spid" ] && kill -KILL "$spid" 2>/dev/null; [ -n "$spid" ] && wait "$spid" 2>/dev/null; rm -f "$sleep_file"' EXIT
        trap 'exit 0' TERM INT
        sleep "$secs" </dev/null >/dev/null 2>&3 &
        spid=$!
        printf '%s\n' "$spid" >"$sleep_file"
        wait "$spid" 2>/dev/null
        src=$?
        spid=""
        [ "$src" -eq 0 ] || exit 0
        if kill -TERM -- "-$pid" 2>/dev/null; then
            : >"$flag"
            sleep 2 </dev/null >/dev/null 2>&3 &
            spid=$!
            printf '%s\n' "$spid" >"$sleep_file"
            wait "$spid" 2>/dev/null
            kill -KILL -- "-$pid" 2>/dev/null
        fi
    ) </dev/null >/dev/null 2>&3 &
    wdpid=$!
    set +m
    wait "$pid"
    rc=$?
    # Kill the timer's current sleep, its group and the watchdog, then reap
    # the watchdog before returning so no delayed PGID signal can escape.
    if [ -r "$sleep_file" ]; then
        read -r spid <"$sleep_file" 2>/dev/null || spid=""
        case "$spid" in ''|*[!0-9]*) ;; *) kill -KILL "$spid" 2>/dev/null ;; esac
    fi
    kill -TERM "$wdpid" 2>/dev/null
    kill -TERM -- "-$wdpid" 2>/dev/null
    kill -KILL -- "-$wdpid" 2>/dev/null
    pkill -KILL -P "$wdpid" 2>/dev/null
    kill -KILL "$wdpid" 2>/dev/null
    wait "$wdpid" 2>/dev/null
    if [ -r "$sleep_file" ]; then
        read -r spid <"$sleep_file" 2>/dev/null || spid=""
        case "$spid" in ''|*[!0-9]*) ;; *) kill -KILL "$spid" 2>/dev/null ;; esac
    fi
    if [ -e "$flag" ]; then
        rm -f "$flag" "$sleep_file"
        return 124
    fi
    rm -f "$flag" "$sleep_file"
    return "$rc"
}

# Console user detection: BSD stat first, GNU stat fallback. Feature-detect
# by validating the output looks like a username: GNU stat happily accepts
# "-f %Su" as "%S (fundamental block size)" + literal "u" and prints e.g.
# "4096u", so a plain success/failure check is not enough.
console_user() {
    local u=""
    u=$(stat -f %Su /dev/console 2>/dev/null)
    case "$u" in
        [a-zA-Z_]*[a-zA-Z0-9._-]*|[a-zA-Z_]) printf '%s' "$u"; return 0 ;;
    esac
    u=$(stat -c %U /dev/console 2>/dev/null)
    case "$u" in
        [a-zA-Z_]*[a-zA-Z0-9._-]*|[a-zA-Z_]) printf '%s' "$u"; return 0 ;;
    esac
    printf ''
}

# --------------------------------------------------------- brew invocation --
# Finds the brew binary; Homebrew lives off PATH in service contexts.
find_brew() {
    BREW_BIN=""
    if command -v brew >/dev/null 2>&1; then
        BREW_BIN=$(command -v brew)
    fi
    if [ -z "$BREW_BIN" ] && [ -x /opt/homebrew/bin/brew ]; then
        BREW_BIN=/opt/homebrew/bin/brew
        PATH="/opt/homebrew/bin:$PATH"
        export PATH
    fi
    if [ -z "$BREW_BIN" ] && [ -x /usr/local/bin/brew ]; then
        BREW_BIN=/usr/local/bin/brew
        PATH="/usr/local/bin:$PATH"
        export PATH
    fi
}

# Homebrew refuses root: when the agent runs us as root (LaunchDaemon),
# delegate every brew command to the console user. OCS_PKGMGR_BREW_USER
# overrides the console user detection (also used by the test suite to
# emulate root on non-macOS hosts). Sets BREW_USE_SUDO=1 and BREW_USER on
# success; returns 1 when no usable non-root user exists.
resolve_brew_user() {
    BREW_USER="${OCS_PKGMGR_BREW_USER:-}"
    BREW_USE_SUDO=0
    if [ "$(id -u)" -ne 0 ] && [ -z "$BREW_USER" ]; then
        return 0
    fi
    if [ -z "$BREW_USER" ]; then
        BREW_USER=$(console_user)
    fi
    if [ -z "$BREW_USER" ] || [ "$BREW_USER" = "root" ]; then
        BREW_USER=""
        return 1
    fi
    BREW_USE_SUDO=1
    return 0
}

# run_brew SECONDS OUTFILE ERRFILE BREWARGS...
#   Invokes brew (delegated via sudo -u when needed) through the portable
#   timeout wrapper.
run_brew() {
    local secs="$1" outfile="$2" errfile="$3"
    shift 3
    if [ "$BREW_USE_SUDO" -eq 1 ]; then
        log "running: sudo -u $BREW_USER -H $BREW_BIN $*"
        run_timed "$secs" "$outfile" "$errfile" sudo -u "$BREW_USER" -H "$BREW_BIN" "$@"
    else
        log "running: $BREW_BIN $*"
        run_timed "$secs" "$outfile" "$errfile" "$BREW_BIN" "$@"
    fi
    return $?
}

# Log stderr of a brew call (already captured to a file), then clear it.
log_stderr() {
    [ -s "$1" ] || return 0
    while IFS= read -r line; do
        log "brew stderr: $line"
    done < "$1"
    : > "$1"
}

# ------------------------------------------------------- JSON row assembly --
# Installed rows are accumulated as lines of 6 SEP-separated fields:
#   id SEP name SEP version SEP available_version SEP is_upgradable SEP source
valid_package_segment() {
    # Shared collector/runner package contract; service names never use this.
    case "$1" in
        ''|.|..|-*|~*|@*|*/*|*[!A-Za-z0-9._+:~@-]*) return 1 ;;
    esac
    return 0
}
valid_package_token() {
    local token=$1 rest scope package
    [ -n "$token" ] && [ ${#token} -le 255 ] || return 1
    case "$token" in
        */*)
            case "$token" in @*/*) ;; *) return 1 ;; esac
            rest=${token#@}
            scope=${rest%%/*}
            package=${rest#*/}
            case "$package" in */*) return 1 ;; esac
            valid_package_segment "$scope" && valid_package_segment "$package"
            return $?
            ;;
        *) valid_package_segment "$token" ;;
    esac
}

add_row() {
    # Empty IDs are reserved for the explicit state row.  Rejecting an unsafe
    # package ID marks the scan ambiguous so it can never be cached complete.
    if [ -n "$1" ] && ! valid_package_token "$1"; then
        log "brew returned an unsafe package id; row skipped"
        mark_ambiguous "brew returned an unsafe package id"
        return 1
    fi
    printf '%s%s%s%s%s%s%s%s%s%s%s\n' \
        "$1" "$SEP" "$2" "$SEP" "$3" "$SEP" "$4" "$SEP" "$5" "$SEP" "$6" \
        >>"$ROWS_FILE"
}

# json_escape STRING - manual escaping (quotes and backslashes) used when
# python3 is not available to assemble the JSON.
json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# emit_json PM_AVAILABLE PM_VERSION ERROR
#   Reads the accumulated rows and PRINTS the single-line JSON array on
#   stdout (the only stdout output of this script). python3 (when present)
#   provides correct escaping; the manual fallback escapes backslashes and
#   double quotes.
emit_json() {
    local pm_avail="$1" pm_version="$2" pm_error="$3" json=""
    if command -v python3 >/dev/null 2>&1; then
        json=$(python3 -c '
import sys, json
pm_avail = (sys.argv[1] == "true")
pm_version = sys.argv[2]
pm_error = sys.argv[3]
rows = []
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    f = line.split("\x1f")
    while len(f) < 6:
        f.append("")
    rows.append({
        "id": f[0],
        "name": f[1],
        "version": f[2],
        "available_version": f[3],
        "is_upgradable": (f[4] == "true"),
        "source": f[5],
        "manager": "brew",
        "scope": "machine",
        "pm_available": pm_avail,
        "pm_version": pm_version,
        "error": pm_error,
        "manager_available": pm_avail,
        "manager_version": pm_version,
        "manager_error": pm_error,
    })
sys.stdout.write(json.dumps(rows, separators=(",", ":")))
' "$pm_avail" "$pm_version" "$pm_error" <"$ROWS_FILE" 2>>"$LOG_FILE")
    fi
    if [ -z "$json" ]; then
        # manual fallback: one pre-escaped row per line, joined with commas
        local parts="$TMP_DIR/json-parts.txt" f1 f2 f3 f4 f5 f6
        : >"$parts"
        while IFS="$SEP" read -r f1 f2 f3 f4 f5 f6; do
            [ -n "$f1$f2$f3$f4$f5$f6" ] || continue
            printf '{"id":"%s","name":"%s","version":"%s","available_version":"%s","is_upgradable":%s,"source":"%s","manager":"brew","scope":"machine","pm_available":%s,"pm_version":"%s","error":"%s","manager_available":%s,"manager_version":"%s","manager_error":"%s"}\n' \
                "$(json_escape "$f1")" \
                "$(json_escape "$f2")" \
                "$(json_escape "$f3")" \
                "$(json_escape "$f4")" \
                "$(json_escape "$f5")" \
                "$(json_escape "$f6")" \
                "$pm_avail" \
                "$(json_escape "$pm_version")" \
                "$(json_escape "$pm_error")" \
                "$pm_avail" \
                "$(json_escape "$pm_version")" \
                "$(json_escape "$pm_error")" \
                >>"$parts"
        done <"$ROWS_FILE"
        json="[$(paste -sd, "$parts")]"
    fi
    # single-line JSON array on stdout - the ONLY stdout output
    printf '%s\n' "$json"
}

record_error() {
    if [ -n "$PM_ERROR" ]; then PM_ERROR="$PM_ERROR; $1"; else PM_ERROR="$1"; fi
    SCAN_CACHEABLE=0
    SCAN_PARTIAL=1
    log "error: $1"
}
mark_ambiguous() {
    SCAN_AMBIGUOUS=1
    SCAN_PARTIAL=1
    SCAN_CACHEABLE=0
    record_error "$1"
}

# emit_state_only PM_AVAILABLE PM_VERSION ERROR
#   Prints a single state-only row (empty id/name/version) as the JSON
#   array.  A SUCCESSFUL state (e.g. brew absent) is cached like a normal
#   scan; a state row carrying an ERROR is never cached (write_cache
#   refuses it), so the failure is re-evaluated on the next run.
#   The row keeps manager="brew" (hard schema requirement for this
#   provider) but an empty source, the convention of the Linux
#   collector's state-only row.
emit_state_only() {
    if [ -n "$3" ]; then
        PM_ERROR="$3"
        SCAN_CACHEABLE=0
        SCAN_PARTIAL=1
    fi
    printf '%s%s%s%s%s%s%s%s%s%s%s\n' \
        "" "$SEP" "" "$SEP" "" "$SEP" "" "$SEP" "false" "$SEP" "" \
        >"$ROWS_FILE"
    local j
    j=$(emit_json "$1" "$2" "$3")
    printf '%s\n' "$j"
    write_cache "$j"
}

# write_cache JSON - best effort; a cache failure must never break inventory
write_cache() {
    local dir
    if [ "$SCAN_CACHEABLE" -ne 1 ] || [ "$SCAN_PARTIAL" -ne 0 ] || [ "$SCAN_AMBIGUOUS" -ne 0 ] || [ -n "$PM_ERROR" ]; then
        log "scan failed, partial, or ambiguous - result intentionally not cached"
        return 0
    fi
    dir=$(dirname "$CACHE_FILE")
    if [ -e "$dir" ] || [ -L "$dir" ]; then
        secure_dir "$dir" || { log "unsafe cache dir $dir - scan not cached"; return 0; }
    else
        mkdir -p "$dir" 2>&3 && secure_dir "$dir" || { log "cannot create safe cache dir $dir"; return 0; }
    fi
    CACHE_TMP=$(mktemp "$dir/.last-scan.json.XXXXXX" 2>/dev/null) || CACHE_TMP=""
    if [ -n "$CACHE_TMP" ] && printf '%s\n' "$1" >"$CACHE_TMP" 2>&3 && mv -f "$CACHE_TMP" "$CACHE_FILE" 2>&3; then
        CACHE_TMP=""
        log "scan result cached to $CACHE_FILE"
    else
        [ -z "$CACHE_TMP" ] || rm -f "$CACHE_TMP" 2>/dev/null
        CACHE_TMP=""
        log "warning: cannot write cache file $CACHE_FILE"
    fi
    return 0
}

cache_is_usable() {
    [ -f "$CACHE_FILE" ] && [ ! -L "$CACHE_FILE" ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "$CACHE_FILE" <<'PY' 2>&3
import json, re, sys
PACKAGE_CHARS = re.compile(r'[A-Za-z0-9._+:~@-]+')
def package_segment(value):
    return (isinstance(value, str) and 1 <= len(value) <= 255 and
            value not in ('.', '..') and
            not value.startswith(('-', '~', '/', '@')) and
            PACKAGE_CHARS.fullmatch(value) is not None)
def package_token(value):
    if (not isinstance(value, str) or not 1 <= len(value) <= 255 or
            '\\' in value):
        return False
    if '/' not in value:
        return package_segment(value)
    if value.count('/') != 1 or not value.startswith('@'):
        return False
    scope, package = value[1:].split('/')
    return package_segment(scope) and package_segment(package)
try:
    rows = json.load(open(sys.argv[1]))
    assert isinstance(rows, list) and rows
    assert all(isinstance(r, dict) for r in rows)
    assert all(isinstance(r.get('id'), str) and
               (not r['id'] or package_token(r['id'])) for r in rows)
    assert all(not r.get('error') and not r.get('manager_error') for r in rows)
    represented = [r for r in rows if r.get('manager') == 'brew']
    assert represented and any(isinstance(r.get('manager_available'), bool) and
                               isinstance(r.get('manager_version'), str) and
                               isinstance(r.get('manager_error'), str) for r in represented)
except Exception:
    raise SystemExit(1)
PY
}

# ================================ main flow ==================================
log "=== brew collector start (pid $$) ==="
log "cache file: $CACHE_FILE (no-cache=$NO_CACHE)"

# ------------------------------------------------------------ cache lookup --
if [ "$NO_CACHE" -eq 0 ] && [ -f "$CACHE_FILE" ] && [ -s "$CACHE_FILE" ]; then
    # find -mtime -1: modified less than 24h ago (portable BSD/GNU find)
    if [ -n "$(find "$CACHE_FILE" -mtime -1 2>/dev/null)" ] &&
       [ "$(head -c 1 "$CACHE_FILE" 2>/dev/null)" = "[" ] && cache_is_usable; then
        log "cache hit: printing cached content verbatim"
        cat "$CACHE_FILE"
        exit 0
    fi
    log "cache stale or invalid: rescanning"
fi

# --------------------------------------------------------- brew detection ---
find_brew
if [ -z "$BREW_BIN" ]; then
    log "brew not found (PATH, /opt/homebrew/bin/brew, /usr/local/bin/brew)"
    emit_state_only false "" "brew is not installed on this machine"
    exit 0
fi

# Homebrew refuses root: resolve the delegating user before any brew call
if ! resolve_brew_user; then
    log "running as root and no usable non-root brew user found"
    emit_state_only false "" "brew requires a non-root user"
    exit 0
fi
if [ "$BREW_USE_SUDO" -eq 1 ]; then
    log "running as root: delegating brew commands to user '$BREW_USER'"
fi

run_brew "$BREW_TIMEOUT_SECONDS" "$VERSION_OUT" "$BREW_ERR" --version
rc=$?
log_stderr "$BREW_ERR"
if [ "$rc" -ne 0 ]; then
    log "brew --version failed (exit $rc)"
    emit_state_only false "" "brew not usable: brew --version failed (exit $rc)"
    exit 0
fi
PM_VERSION=$(head -n 1 "$VERSION_OUT")
if [ -z "$PM_VERSION" ]; then
    log "brew --version produced no output"
    emit_state_only false "" "brew not usable: brew --version produced no output"
    exit 0
fi
log "brew version: $PM_VERSION"

# ------------------------------------------------------------- scan phase ---
PM_ERROR=""

: >"$ROWS_FILE"
: >"$OUTDATED_FILE"

# installed formulae: "name version [version2 ...]" - use the FIRST version
run_brew "$BREW_TIMEOUT_SECONDS" "$LIST_OUT" "$BREW_ERR" list --versions
rc=$?
log_stderr "$BREW_ERR"
if [ "$rc" -ne 0 ]; then
    record_error "brew list --versions failed (exit $rc)"
fi
ROWS_BEFORE=$(awk 'END{print NR}' "$ROWS_FILE")
while read -r pkg_name pkg_version extra; do
    [ -n "$pkg_name" ] || continue
    add_row "$pkg_name" "$pkg_name" "$pkg_version" "" "false" "homebrew"
done <"$LIST_OUT"
if [ -s "$LIST_OUT" ] && [ "$(awk 'END{print NR}' "$ROWS_FILE")" -eq "$ROWS_BEFORE" ]; then
    mark_ambiguous "brew list --versions returned no parseable package rows"
fi

# installed casks: same "name version" format
run_brew "$BREW_TIMEOUT_SECONDS" "$CASK_OUT" "$BREW_ERR" list --cask --versions
rc=$?
log_stderr "$BREW_ERR"
if [ "$rc" -ne 0 ]; then
    record_error "brew list --cask --versions failed (exit $rc)"
fi
ROWS_BEFORE=$(awk 'END{print NR}' "$ROWS_FILE")
while read -r pkg_name pkg_version extra; do
    [ -n "$pkg_name" ] || continue
    add_row "$pkg_name" "$pkg_name" "$pkg_version" "" "false" "cask"
done <"$CASK_OUT"
if [ -s "$CASK_OUT" ] && [ "$(awk 'END{print NR}' "$ROWS_FILE")" -eq "$ROWS_BEFORE" ]; then
    mark_ambiguous "brew list --cask --versions returned no parseable package rows"
fi

# upgradable packages: "name (installed -> available)"
run_brew "$BREW_TIMEOUT_SECONDS" "$OUTDATED_OUT" "$BREW_ERR" outdated --verbose --greedy
rc=$?
log_stderr "$BREW_ERR"
if [ "$rc" -gt 1 ]; then
    record_error "brew outdated failed (exit $rc)"
fi
OUTDATED_BEFORE=$(awk 'END{print NR}' "$OUTDATED_FILE")
while read -r oud_name oud_rest; do
    [ -n "$oud_name" ] || continue
    oud_avail=$(printf '%s' "$oud_rest" | sed -n 's/.*->[[:space:]]*\([^)]*\).*/\1/p')
    [ -n "$oud_avail" ] || continue
    printf '%s\t%s\n' "$oud_name" "$oud_avail" >>"$OUTDATED_FILE"
done <"$OUTDATED_OUT"
if [ -s "$OUTDATED_OUT" ] && [ "$(awk 'END{print NR}' "$OUTDATED_FILE")" -eq "$OUTDATED_BEFORE" ]; then
    mark_ambiguous "brew outdated returned no parseable upgrade rows"
fi

log "scan: $(awk 'END{print NR}' "$ROWS_FILE") installed rows, $(awk 'END{print NR}' "$OUTDATED_FILE") outdated entries"

# ------------------------------------------- enrich rows with upgrade info --
if [ -s "$ROWS_FILE" ]; then
    : >"$FINAL_FILE"
    while IFS="$SEP" read -r rid rname rver ravail rupg rsrc; do
        ravail=$(awk -v id="$rid" '$1 == id {print $2; exit}' "$OUTDATED_FILE")
        if [ -n "$ravail" ]; then
            rupg="true"
        else
            rupg="false"
            ravail=""
        fi
        printf '%s%s%s%s%s%s%s%s%s%s%s\n' \
            "$rid" "$SEP" "$rname" "$SEP" "$rver" "$SEP" "$ravail" "$SEP" \
            "$rupg" "$SEP" "$rsrc" >>"$FINAL_FILE"
    done <"$ROWS_FILE"
    mv "$FINAL_FILE" "$ROWS_FILE"
fi

# Package rows already carry manager_* state.  Add an empty row only when
# brew has no package rows, so a complete scan still represents the provider
# without redundant state rows.  On a partial scan this reports the error.
if [ ! -s "$ROWS_FILE" ]; then
    add_row "" "" "" "" "false" ""
fi

# --------------------------------------------------------------- output -----
JSON_OUT=$(emit_json true "$PM_VERSION" "$PM_ERROR")
printf '%s\n' "$JSON_OUT"
write_cache "$JSON_OUT"
log "=== brew collector done ==="
exit 0
