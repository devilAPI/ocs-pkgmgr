#!/bin/bash
#
# brew-runner.sh - Homebrew action runner for the OCS Inventory v3 pkgmgr
#                  extension (macOS), executed by OCS deployment packages.
#
# Usage:
#   brew-runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall
#                  [-PackageId <id>] [-StopServices <svc1,svc2>]
#                  [-TimeoutSeconds 1800] [-LogRetentionDays 30]
#
# This provider only handles brew (no -Manager parameter).
#
# Operations:
#   Install      brew install <id>; if that fails with "No available formula"
#                the id is retried as a cask: brew install --cask <id>
#   Upgrade      brew upgrade <id> (casks: brew upgrade --cask <id>)
#   UpgradeAll   brew update (guarded - a failure is NOT fatal, log only)
#                then brew upgrade --greedy
#   Uninstall    brew uninstall <id> (installed casks: brew uninstall --cask
#                <id>; also retried as a cask when the formula removal fails
#                with "No available formula", like the install path)
#   Reinstall    brew reinstall <id> (brew has a native reinstall; installed
#                casks: brew reinstall --cask <id>, plus the same "No
#                available formula" retry). A package that is not installed
#                is simply installed (same as Install).
#
# Idempotency pre-checks:
#   Install/Upgrade  already installed at >= available version ->
#                     prints "ALREADY-SATISFIED: <id>", exit 0
#   UpgradeAll       nothing outdated -> prints "ALREADY-UP-TO-DATE", exit 0
#   Uninstall        not installed -> prints "ALREADY-ABSENT: <id>", exit 0
#   Reinstall        not installed -> falls through to a plain brew install
#
# Exit codes (hard contract):
#   0     success / already satisfied
#   3010  reboot required (only when the brew output states a reboot/
#         restart is required - not on a mere occurrence of "reboot")
#   1     failure (summary line carries the log tail)
#   2     brew unavailable / no usable non-root user
#
# The OCS agent may run this script as root via a LaunchDaemon, and Homebrew
# REFUSES to run as root: every brew invocation is delegated to the console
# user (or $OCS_PKGMGR_BREW_USER when set) via "sudo -u <user> brew ...".
# Without a usable non-root user the runner exits 2.
#
# There is no "timeout" command on stock macOS: a portable timeout wrapper
# (gtimeout if installed via coreutils, otherwise a background + poll +
# process-group kill implementation) bounds every brew invocation
# (-TimeoutSeconds, default 1800).
#
# Logging: one file per action under $PKG_LOG_DIR (default
# /var/tmp/ocs-pkgmgr/logs), one log line per brew output line; logs older
# than -LogRetentionDays are purged at start. The final single-line summary
# goes to stdout: "SUCCESS: brew <Mode> <id> completed" /
# "ALREADY-SATISFIED: <id>" / "ALREADY-UP-TO-DATE" / "ALREADY-ABSENT: <id>"
# / "REBOOT-REQUIRED: ..." / "FAILURE exit=N: <log tail>" - the same summary
# vocabulary as the Linux and Windows runners.
#
# Bash 3.2 compatible (no mapfile, no associative arrays, no ${var,,}).

set -u

# --------------------------------------------------------------- parameters --
MODE=""
PACKAGE_ID=""
STOP_SERVICES=""
TIMEOUT_SECONDS=1800
LOG_RETENTION_DAYS=30
LOG_DIR="${PKG_LOG_DIR:-/var/tmp/ocs-pkgmgr/logs}"

usage() {
    printf '%s\n' \
        'usage: brew-runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall [-PackageId <id>]' \
        '                      [-StopServices <svc1,svc2>]' \
        '                      [-TimeoutSeconds 1800] [-LogRetentionDays 30]' \
        >&2
}

while [ $# -gt 0 ]; do
    key="$1"
    shift
    val=""
    case "$key" in
        -Mode|-PackageId|-StopServices|-TimeoutSeconds|-LogRetentionDays)
            if [ $# -gt 0 ]; then val="$1"; shift; fi
            ;;
    esac
    case "$key" in
        -Mode)             MODE="$val" ;;
        -PackageId)        PACKAGE_ID="$val" ;;
        -StopServices)     STOP_SERVICES="$val" ;;
        -TimeoutSeconds)   TIMEOUT_SECONDS="$val" ;;
        -LogRetentionDays) LOG_RETENTION_DAYS="$val" ;;
        -h|--help)         usage; exit 0 ;;
        *)                 : ;;
    esac
done

case "$TIMEOUT_SECONDS" in ''|*[!0-9]*|0) TIMEOUT_SECONDS=1800 ;; esac
# clamp retention below 1 day to 1 day
case "$LOG_RETENTION_DAYS" in ''|*[!0-9]*) LOG_RETENTION_DAYS=30 ;; esac
[ "$LOG_RETENTION_DAYS" -lt 1 ] && LOG_RETENTION_DAYS=1

# --------------------------------------------------------------- log setup --
mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR="${TMPDIR:-/tmp}/ocs-pkgmgr-logs"
mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR="${TMPDIR:-/tmp}"
LOG_FILE="$LOG_DIR/pkgmgr-action-$(date +%Y%m%d-%H%M%S).log"

# diagnostics never go to stdout (the agent reads the summary line there)
exec 2>>"$LOG_FILE"

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE"
}

# Log tail (single line) for the FAILURE summary - same shape as the Linux
# runner: last 10 lines, newlines folded into spaces.
log_tail() {
    tail -n 10 "$LOG_FILE" 2>/dev/null | tr '\n' ' ' | tr -s ' '
}

# finish_failure LABEL EXITCODE: final FAILURE summary (with log tail)
finish_failure() {
    log "action failed (exit $1)"
    printf 'FAILURE exit=%s: %s\n' "$1" "$(log_tail)"
    exit "$2"
}

# Purge action logs older than the retention window; failures are ignored.
purge_old_logs() {
    find "$LOG_DIR" -name 'pkgmgr-action-*.log' -type f \
         -mtime +"$((LOG_RETENTION_DAYS - 1))" -exec rm -f {} + 2>>"$LOG_FILE"
    return 0
}

purge_old_logs
log "=== brew action start: mode=$MODE package=$PACKAGE_ID pid $$ ==="

# ------------------------------------------------------------- validation ----
MODE_L=$(printf '%s' "$MODE" | tr '[:upper:]' '[:lower:]')
case "$MODE_L" in
    install|upgrade|upgradeall|uninstall|reinstall) ;;
    *)
        log "invalid or missing -Mode '$MODE' (Install|Upgrade|UpgradeAll|Uninstall|Reinstall)"
        finish_failure 1 1
        ;;
esac
if [ "$MODE_L" != "upgradeall" ] && [ -z "$PACKAGE_ID" ]; then
    log "FAILURE: -PackageId is required for mode $MODE"
    finish_failure 1 1
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ocs-pkgmgr-action.XXXXXX")
if [ -z "$TMP_DIR" ] || [ ! -d "$TMP_DIR" ]; then
    log "FATAL: cannot create temp dir"
    printf '%s\n' "FAILURE exit=1: cannot create temp dir"
    exit 1
fi
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

BREW_OUT="$TMP_DIR/brew.out"
BREW_ERR="$TMP_DIR/brew.err"
TIMEOUT_FLAG="$TMP_DIR/timedout.flag"

# ------------------------------------------------- portable timeout runner --
# run_timed SECS OUTFILE ERRFILE CMD ARGS...
#   Same contract as in brew-collector.sh: stock macOS has no "timeout"
#   command, so prefer gtimeout (coreutils via brew) and otherwise enforce
#   the budget with a watchdog that kills the child's whole process group
#   (the child AND its descendants) once the budget is spent. Returns the
#   command's exit status, or 124 on timeout.
run_timed() {
    if command -v gtimeout >/dev/null 2>&1; then
        local secs="$1" outfile="$2" errfile="$3"
        shift 3
        gtimeout "$secs" "$@" >"$outfile" 2>"$errfile"
        return $?
    fi
    local secs="$1" outfile="$2" errfile="$3"
    shift 3
    local pid wdpid rc
    rm -f "$TIMEOUT_FLAG"
    set -m                                   # new process group per job
    "$@" >"$outfile" 2>"$errfile" &
    pid=$!
    (
        sleep "$secs"
        # kill first, flag second - and only when the target group was
        # actually still there to kill: a command finishing exactly at the
        # deadline must not be misreported as a timeout (124)
        if kill -TERM -- "-$pid" 2>/dev/null; then
            : >"$TIMEOUT_FLAG"
        fi
        sleep 1
        kill -KILL -- "-$pid" 2>/dev/null
    ) &
    wdpid=$!
    set +m
    wait "$pid"
    rc=$?
    # stop the watchdog (and its sleep) before it can fire: kill its whole
    # process group AND pkill -P its children (belt and braces - the sleep
    # child must never be left orphaned when the group kill does not apply)
    kill -KILL -- "-$wdpid" 2>/dev/null
    pkill -KILL -P "$wdpid" 2>/dev/null
    wait "$wdpid" 2>/dev/null
    if [ -e "$TIMEOUT_FLAG" ]; then
        rm -f "$TIMEOUT_FLAG"
        return 124
    fi
    return "$rc"
}

# --------------------------------------------------------- brew invocation --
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

# Homebrew refuses root: when run as root (LaunchDaemon), delegate every
# brew command to the console user (OCS_PKGMGR_BREW_USER overrides; the
# test suite also uses it to emulate root on non-macOS hosts).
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

# Log one log line per brew output line (stdout and stderr).
log_brew_output() {
    local f="$1" line
    [ -s "$f" ] || return 0
    while IFS= read -r line; do
        log "brew: $line"
    done <"$f"
}

# Grep the last brew call's output (stdout + stderr) for a pattern.
brew_output_matches() {
    grep -qi "$1" "$BREW_OUT" "$BREW_ERR" 2>/dev/null
}

# version_ge V1 V2 - pure-bash segment-wise numeric comparison, true when
# V1 >= V2 (brew revisions "1.2.3_1" are treated like "1.2.3.1").
version_ge() {
    local a="$1" b="$2" sa sb na nb
    a=$(printf '%s' "$a" | tr '_' '.' | tr -d ' ')
    b=$(printf '%s' "$b" | tr '_' '.' | tr -d ' ')
    while :; do
        sa=${a%%.*}
        sb=${b%%.*}
        na=$(printf '%s' "$sa" | tr -cd '0-9')
        nb=$(printf '%s' "$sb" | tr -cd '0-9')
        [ -z "$na" ] && na=0
        [ -z "$nb" ] && nb=0
        while [ ${#na} -gt 1 ] && [ "${na#0}" != "$na" ]; do na=${na#0}; done
        while [ ${#nb} -gt 1 ] && [ "${nb#0}" != "$nb" ]; do nb=${nb#0}; done
        if [ ${#na} -gt ${#nb} ]; then return 0; fi
        if [ ${#nb} -gt ${#na} ]; then return 1; fi
        if [ "$na" != "$nb" ]; then
            if [ "$na" \> "$nb" ]; then return 0; fi
            return 1
        fi
        case "$a" in *.*) a=${a#*.} ;; *) a="" ;; esac
        case "$b" in *.*) b=${b#*.} ;; *) b="" ;; esac
        if [ -z "$a" ] && [ -z "$b" ]; then return 0; fi
    done
}

# ------------------------------------------------------------- finalization --
finish() {
    # finish EXITCODE SUMMARY
    log "=== brew action done: $2 ==="
    printf '%s\n' "$2"
    exit "$1"
}

# ================================ main flow ==================================
find_brew
if [ -z "$BREW_BIN" ]; then
    log "FAILURE: brew not found (PATH, /opt/homebrew/bin/brew, /usr/local/bin/brew)"
    finish_failure 2 2
fi

if ! resolve_brew_user; then
    log "FAILURE: running as root and no usable non-root brew user found"
    finish_failure 2 2
fi
if [ "$BREW_USE_SUDO" -eq 1 ]; then
    log "running as root: delegating brew commands to user '$BREW_USER'"
fi

# sanity check that brew is actually usable (also warms up under sudo)
run_brew "$TIMEOUT_SECONDS" "$TMP_DIR/version.out" "$TMP_DIR/version.err" --version
rc=$?
log_brew_output "$TMP_DIR/version.out"
log_brew_output "$TMP_DIR/version.err"
if [ "$rc" -ne 0 ]; then
    log "FAILURE: brew not usable (brew --version exit $rc)"
    finish_failure 2 2
fi
log "brew version: $(head -n 1 "$TMP_DIR/version.out")"

# ----------------------------------------------------- -StopServices ------
if [ -n "$STOP_SERVICES" ]; then
    OIFS="$IFS"
    IFS=","
    for svc in $STOP_SERVICES; do
        IFS="$OIFS"
        svc=$(printf '%s' "$svc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ -n "$svc" ]; then
            log "stopping service: $svc"
            # a nonexistent/stopped service is never an error
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" services stop "$svc"
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
        fi
        IFS=","
    done
    IFS="$OIFS"
    # wait up to 30s until none of the listed services is "started" anymore
    waited=0
    while [ "$waited" -lt 30 ]; do
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" services list
        if [ $? -ne 0 ]; then break; fi
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        started=0
        OIFS="$IFS"
        IFS=","
        for svc in $STOP_SERVICES; do
            IFS="$OIFS"
            [ -n "$svc" ] || continue
            # match the service name in the FIRST column exactly - a
            # substring grep would also catch longer names that merely
            # contain $svc as a prefix
            if awk -v s="$svc" '$1 == s' "$BREW_OUT" 2>/dev/null | grep -qi "started"; then
                started=1
            fi
            IFS=","
        done
        IFS="$OIFS"
        if [ "$started" -eq 0 ]; then break; fi
        sleep 2
        waited=$((waited + 2))
    done
fi

# ---------------------------------------------- idempotency pre-checks ----
IS_CASK=0
INSTALLED_VER=""
if [ "$MODE_L" = "upgradeall" ]; then
    run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" outdated --greedy
    rc=$?
    log_brew_output "$BREW_OUT"
    log_brew_output "$BREW_ERR"
    if [ "$rc" -eq 0 ] && [ ! -s "$BREW_OUT" ]; then
        log "nothing outdated - machine already up to date"
        finish 0 "ALREADY-UP-TO-DATE"
    fi
elif [ "$MODE_L" = "install" ] || [ "$MODE_L" = "upgrade" ] \
  || [ "$MODE_L" = "uninstall" ] || [ "$MODE_L" = "reinstall" ]; then
    # installed formula? "brew list --versions <id>"
    run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" list --versions "$PACKAGE_ID"
    rc=$?
    log_brew_output "$BREW_OUT"
    log_brew_output "$BREW_ERR"
    if [ "$rc" -eq 0 ]; then
        INSTALLED_VER=$(awk -v id="$PACKAGE_ID" '$1 == id {print $2; exit}' "$BREW_OUT")
    fi
    if [ -z "$INSTALLED_VER" ]; then
        # installed cask? "brew list --cask --versions <id>"
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" list --cask --versions "$PACKAGE_ID"
        rc=$?
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        if [ "$rc" -eq 0 ]; then
            INSTALLED_VER=$(awk -v id="$PACKAGE_ID" '$1 == id {print $2; exit}' "$BREW_OUT")
            [ -n "$INSTALLED_VER" ] && IS_CASK=1
        fi
    fi
    if [ "$MODE_L" = "install" ]; then
        if [ -n "$INSTALLED_VER" ]; then
            log "package '$PACKAGE_ID' already installed ($INSTALLED_VER) - nothing to do"
            finish 0 "ALREADY-SATISFIED: $PACKAGE_ID"
        fi
    elif [ "$MODE_L" = "uninstall" ]; then
        if [ -z "$INSTALLED_VER" ]; then
            log "package '$PACKAGE_ID' is not installed - nothing to remove"
            finish 0 "ALREADY-ABSENT: $PACKAGE_ID"
        fi
    elif [ "$MODE_L" = "reinstall" ]; then
        if [ -z "$INSTALLED_VER" ]; then
            log "package '$PACKAGE_ID' is not installed - reinstall runs as a plain install"
        fi
    else
        # Upgrade: already at >= available version -> nothing to do
        if [ -n "$INSTALLED_VER" ]; then
            if [ "$IS_CASK" -eq 1 ]; then
                run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" outdated --verbose --cask "$PACKAGE_ID"
            else
                run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" outdated --verbose "$PACKAGE_ID"
            fi
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            avail=$(sed -n 's/.*->[[:space:]]*\([^)]*\).*/\1/p' "$BREW_OUT" | head -n 1)
            if [ -z "$avail" ]; then
                log "package '$PACKAGE_ID' ($INSTALLED_VER) has no available upgrade"
                finish 0 "ALREADY-SATISFIED: $PACKAGE_ID"
            fi
            if version_ge "$INSTALLED_VER" "$avail"; then
                log "package '$PACKAGE_ID' ($INSTALLED_VER) already at available version $avail"
                finish 0 "ALREADY-SATISFIED: $PACKAGE_ID"
            fi
        fi
    fi
fi

# -------------------------------------------------------------- operations --
case "$MODE_L" in
    install)
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" install "$PACKAGE_ID"
        rc=$?
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        if [ "$rc" -ne 0 ] && brew_output_matches "no available formula"; then
            log "formula install failed with 'No available formula', retrying as cask"
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" install --cask "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
        fi
        ;;
    upgrade)
        if [ "$IS_CASK" -eq 1 ]; then
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" upgrade --cask "$PACKAGE_ID"
        else
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" upgrade "$PACKAGE_ID"
        fi
        rc=$?
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        if [ "$rc" -ne 0 ] && brew_output_matches "no available formula"; then
            log "formula upgrade failed with 'No available formula', retrying as cask"
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" upgrade --cask "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
        fi
        ;;
    upgradeall)
        # brew update is guarded: a failure here is NOT fatal
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" update
        rcu=$?
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        if [ "$rcu" -ne 0 ]; then
            log "brew update failed (exit $rcu) - non-fatal, continuing"
        fi
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" upgrade --greedy
        rc=$?
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        ;;
    uninstall)
        if [ "$IS_CASK" -eq 1 ]; then
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" uninstall --cask "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
        else
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" uninstall "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            if [ "$rc" -ne 0 ] && brew_output_matches "no available formula"; then
                log "formula uninstall failed with 'No available formula', retrying as cask"
                run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" uninstall --cask "$PACKAGE_ID"
                rc=$?
                log_brew_output "$BREW_OUT"
                log_brew_output "$BREW_ERR"
            fi
        fi
        ;;
    reinstall)
        if [ -z "$INSTALLED_VER" ]; then
            # not installed: reinstall is a plain install (same as Install)
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" install "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            if [ "$rc" -ne 0 ] && brew_output_matches "no available formula"; then
                log "formula install failed with 'No available formula', retrying as cask"
                run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" install --cask "$PACKAGE_ID"
                rc=$?
                log_brew_output "$BREW_OUT"
                log_brew_output "$BREW_ERR"
            fi
        elif [ "$IS_CASK" -eq 1 ]; then
            # brew has a native reinstall; casks need the --cask variant
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" reinstall --cask "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
        else
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" reinstall "$PACKAGE_ID"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            if [ "$rc" -ne 0 ] && brew_output_matches "no available formula"; then
                log "formula reinstall failed with 'No available formula', retrying as cask"
                run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" reinstall --cask "$PACKAGE_ID"
                rc=$?
                log_brew_output "$BREW_OUT"
                log_brew_output "$BREW_ERR"
            fi
        fi
        ;;
esac

# --------------------------------------------------------------- summary ----
if [ "$rc" -eq 0 ]; then
    # the brew output must STATE that a reboot is required - a mere
    # occurrence of the word "reboot" (release notes chatter etc.) is
    # not a reboot signal
    if grep -Eqi '(reboot|restart) required|please reboot' "$BREW_OUT" "$BREW_ERR" 2>/dev/null; then
        log "success, reboot required (brew output states a reboot is required)"
        printf 'REBOOT-REQUIRED: %s\n' "brew output states a reboot is required"
        exit 3010
    fi
    log "success"
    if [ "$MODE_L" = "upgradeall" ]; then
        printf 'SUCCESS: brew UpgradeAll completed\n'
    else
        printf 'SUCCESS: brew %s %s completed\n' "$MODE" "$PACKAGE_ID"
    fi
    exit 0
fi
finish_failure "$rc" 1
