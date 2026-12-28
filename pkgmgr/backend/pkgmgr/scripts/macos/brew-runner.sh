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
#   2     brew unavailable / no usable non-root user / unsafe token
#
# Unix exit statuses are only eight bits: requesting exit 3010 is observed by
# a Unix agent as 194 (3010 modulo 256), NOT as numeric 3010.  The bounded
# REBOOT-REQUIRED summary mirrored to stderr is therefore authoritative on
# macOS; direct callers also receive it on stdout.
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
umask 077
# Keep every child process in the C locale so version comparisons
# ([[ "$a" > "$b" ]] collation) and any parsed output are deterministic.
export LC_ALL=C LANG=C

# --------------------------------------------------------------- parameters --
MODE=""
PACKAGE_ID=""
STOP_SERVICES=""
TIMEOUT_SECONDS=1800
LOG_RETENTION_DAYS=30
LOG_DIR="${PKG_LOG_DIR:-/var/tmp/ocs-pkgmgr/logs}"
UPGRADE_POLICY_FILE=""

usage() {
    printf '%s\n' \
        'usage: brew-runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall [-PackageId <id>]' \
        '                      [-StopServices <svc1,svc2>]' \
        '                      [-TimeoutSeconds 1800] [-LogRetentionDays 30]' \
        '                      [-UpgradePolicyFile <path>]' \
        >&2
}

while [ $# -gt 0 ]; do
    key="$1"
    shift
    val=""
    case "$key" in
        -Mode|-PackageId|-StopServices|-TimeoutSeconds|-LogRetentionDays|-UpgradePolicyFile)
            if [ $# -gt 0 ]; then val="$1"; shift; fi
            ;;
    esac
    case "$key" in
        -Mode)              MODE="$val" ;;
        -PackageId)         PACKAGE_ID="$val" ;;
        -StopServices)      STOP_SERVICES="$val" ;;
        -TimeoutSeconds)    TIMEOUT_SECONDS="$val" ;;
        -LogRetentionDays)  LOG_RETENTION_DAYS="$val" ;;
        -UpgradePolicyFile) UPGRADE_POLICY_FILE="$val" ;;
        -h|--help)          usage; exit 0 ;;
        *)                  : ;;
    esac
done

case "$TIMEOUT_SECONDS" in ''|*[!0-9]*|0) TIMEOUT_SECONDS=1800 ;; esac
# clamp retention below 1 day to 1 day
case "$LOG_RETENTION_DAYS" in ''|*[!0-9]*) LOG_RETENTION_DAYS=30 ;; esac
[ "$LOG_RETENTION_DAYS" -lt 1 ] && LOG_RETENTION_DAYS=1

# --------------------------------------------------------------- log setup --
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
    local n=0
    if [ -e "$LOG_DIR" ] || [ -L "$LOG_DIR" ]; then
        secure_dir "$LOG_DIR" || return 1
    else
        mkdir -p "$LOG_DIR" 2>/dev/null || return 1
        secure_dir "$LOG_DIR" || return 1
    fi
    # PID + random + exclusive creation gives concurrent actions distinct
    # logs without following a pre-positioned symlink.
    while [ "$n" -lt 10 ]; do
        LOG_FILE="$LOG_DIR/pkgmgr-action-$(date +%Y%m%d-%H%M%S)-$$-$RANDOM.log"
        if ( set -C; : >"$LOG_FILE" ) 2>/dev/null; then
            break
        fi
        LOG_FILE=""
        n=$((n + 1))
    done
    [ -n "$LOG_FILE" ] || return 1
    exec 3>>"$LOG_FILE" 2>/dev/null || return 1
    exec 2>&3
    return 0
}
exec 4>&2

if ! setup_logging; then
    printf 'FAILURE exit=1: secure logging unavailable; action refused\n'
    printf 'FAILURE exit=1: secure logging unavailable; action refused\n' >&4
    exit 1
fi

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&3
}

# Log tail (single line) for the FAILURE summary - same shape as the Linux
# runner: last 10 lines, newlines folded into spaces.
log_tail() {
    local text
    text=$(tail -n 10 "$LOG_FILE" 2>/dev/null | tr '\n' ' ' | tr -s ' ')
    if [ ${#text} -gt 2000 ]; then printf '%s...' "${text:0:2000}"; else printf '%s' "$text"; fi
}

bounded_summary() {
    local text="$1"
    text=$(printf '%s' "$text" | tr '\r\n' '  ')
    if [ ${#text} -gt 4000 ]; then printf '%s...' "${text:0:4000}"; else printf '%s' "$text"; fi
}

# Nonzero agent results consume stderr; direct callers retain stdout.
emit_result_summary() {
    local text
    text=$(bounded_summary "$1")
    printf '%s\n' "$text"
    printf '%s\n' "$text" >&4
}

# finish_failure LABEL EXITCODE: final FAILURE summary (with log tail)
finish_failure() {
    local summary
    log "action failed (exit $1)"
    summary=$(printf 'FAILURE exit=%s: %s' "$1" "$(log_tail)")
    emit_result_summary "$summary"
    exit "$2"
}

# Purge action logs older than the retention window; failures are ignored.
purge_old_logs() {
    find "$LOG_DIR" -name 'pkgmgr-action-*.log' -type f \
         -mtime +"$((LOG_RETENTION_DAYS - 1))" -exec rm -f {} + 2>&3
    return 0
}

purge_old_logs
log "=== brew action start: mode=$MODE package=$PACKAGE_ID pid $$ ==="

valid_package_segment() {
  # Package segments use [A-Za-z0-9._+:~@-]+, but leading @ is reserved for
  # the scoped form's delimiter and option/tilde/path prefixes are forbidden.
  case "$1" in
    ''|.|..|-*|~*|@*|*/*|*[!A-Za-z0-9._+:~@-]*) return 1 ;;
  esac
  return 0
}
valid_package_token() {
  local token=$1 rest scope package
  [ -n "$token" ] && [ ${#token} -le 255 ] || return 1
  # Two forms only: an ordinary slash-free token, or @scope/package with
  # exactly one slash and two nonempty safe segments.  Backslashes, dot
  # segments, arbitrary paths and leading @ in any segment are rejected.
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
valid_service_token() {
  # Deliberately independent of the broader package validator: the common
  # process/service subset is only [A-Za-z0-9_.-]+, max 255, with no leading
  # dot, dash or tilde.  Whitespace, slashes, backslashes and @ + : ~ fail.
  local token=$1
  [ -n "$token" ] && [ ${#token} -le 255 ] || return 1
  case "$token" in
    .*|-*|~*|*[!A-Za-z0-9_.-]*) return 1 ;;
  esac
  return 0
}
validate_runner_tokens() {
  local svc old_ifs="$IFS"
  if [ -n "$PACKAGE_ID" ] && ! valid_package_token "$PACKAGE_ID"; then
    log 'FAILURE: unsafe PackageId token'
    return 1
  fi
  if [ -n "$STOP_SERVICES" ]; then
    IFS=','
    for svc in $STOP_SERVICES; do
      IFS="$old_ifs"
      svc=$(printf '%s' "$svc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
      if [ -n "$svc" ] && ! valid_service_token "$svc"; then
        log 'FAILURE: unsafe StopServices token'
        IFS="$old_ifs"
        return 1
      fi
      IFS=','
    done
    IFS="$old_ifs"
  fi
  return 0
}

# ------------------------------------------------------------- validation ----
if ! validate_runner_tokens; then
    finish_failure 2 2
fi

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
if [ -z "$TMP_DIR" ] || [ ! -d "$TMP_DIR" ] || ! secure_dir "$TMP_DIR"; then
    log "FATAL: cannot create verified private temp dir"
    finish_failure 1 1
fi
cleanup() {
    # Release every blacklist pin this run created before the temp dir (and
    # the timeout helper it may need) disappears.
    release_exclusions 2>/dev/null || true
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
brew_numeric_compare() {
  local a=${1//_/.} b=${2//_/.} sa sb na nb nonnumeric
  while :; do
    [ -n "$a" ] || [ -n "$b" ] || { printf '0\n'; return 0; }
    sa=${a%%.*}; sb=${b%%.*}
    [ -n "$a" ] || sa=0
    [ -n "$b" ] || sb=0
    nonnumeric=0
    case "$sa" in ''|*[!0-9]*) nonnumeric=1 ;; esac
    case "$sb" in ''|*[!0-9]*) nonnumeric=1 ;; esac
    if [ "$nonnumeric" -eq 1 ]; then
      # Release prefixes are numeric for normal brew versions.  For an
      # unusual nonnumeric version, compare the complete remaining strings
      # rather than dropping their suffixes or comparing unset variables.
      if [ "$a" = "$b" ]; then printf '0\n'
      elif [[ "$a" > "$b" ]]; then printf '1\n'
      else printf '%s\n' '-1'
      fi
      return 0
    fi
    na=$sa; nb=$sb
    while [ ${#na} -gt 1 ] && [ "${na#0}" != "$na" ]; do na=${na#0}; done
    while [ ${#nb} -gt 1 ] && [ "${nb#0}" != "$nb" ]; do nb=${nb#0}; done
    if [ ${#na} -gt ${#nb} ]; then printf '1\n'; return 0; fi
    if [ ${#nb} -gt ${#na} ]; then printf '%s\n' '-1'; return 0; fi
    if [ "$na" != "$nb" ]; then
      if [[ "$na" > "$nb" ]]; then printf '1\n'; else printf '%s\n' '-1'; fi
      return 0
    fi
    case "$a" in *.*) a=${a#*.} ;; *) a="" ;; esac
    case "$b" in *.*) b=${b#*.} ;; *) b="" ;; esac
  done
}

brew_version_ge() { # brew_version_ge A B: true when A >= B, including prereleases
  local a=${1//_/.} b=${2//_/.} a_base b_base a_pre b_pre cmp first
  # A numeric dotted prefix is the release; a suffix such as -beta, ~rc1,
  # or rc1 is a prerelease.  '+' build metadata does not affect precedence.
  a=${a%%+*}; b=${b%%+*}
  a_base=$(printf '%s' "$a" | sed -n 's/^\([0-9][0-9.]*\).*$/\1/p')
  b_base=$(printf '%s' "$b" | sed -n 's/^\([0-9][0-9.]*\).*$/\1/p')
  if [ -z "$a_base" ]; then a_base=$a; a_pre=""; else a_pre=${a#"$a_base"}; fi
  if [ -z "$b_base" ]; then b_base=$b; b_pre=""; else b_pre=${b#"$b_base"}; fi
  a_pre=$(printf '%s' "$a_pre" | sed 's/^[._~+-]*//')
  b_pre=$(printf '%s' "$b_pre" | sed 's/^[._~+-]*//')
  cmp=$(brew_numeric_compare "$a_base" "$b_base")
  case "$cmp" in
    1) return 0 ;;
    -1) return 1 ;;
  esac
  # Same release: a final release is newer than any prerelease.
  if [ -z "$a_pre" ] && [ -z "$b_pre" ]; then return 0; fi
  if [ -z "$a_pre" ]; then return 0; fi
  if [ -z "$b_pre" ]; then return 1; fi
  # Natural/version ordering for two prerelease tags; fall back to lexical
  # ordering on platforms whose sort lacks -V.
  first=$(printf '%s\n%s\n' "$a_pre" "$b_pre" | sort -V 2>/dev/null | head -n 1)
  if [ -z "$first" ]; then
    [[ "$a_pre" > "$b_pre" || "$a_pre" = "$b_pre" ]]
    return $?
  fi
  [ "$first" = "$b_pre" ]
}


version_ge() { # version_ge V1 V2 -- brew release/prerelease ordering
    brew_version_ge "$1" "$2"
}

# ------------------------------------------------------------- finalization --
finish() {
    # finish EXITCODE SUMMARY
    log "=== brew action done: $2 ==="
    printf '%s\n' "$2"
    exit "$1"
}

stop_services() {
    [ -n "$STOP_SERVICES" ] || return 0
    local old_ifs="$IFS" svc rc waited started unknown line failed=0
    # Stop requests are followed by an authoritative services list check.
    IFS=','
    for svc in $STOP_SERVICES; do
        IFS="$old_ifs"
        svc=$(printf '%s' "$svc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ -n "$svc" ]; then
            log "stopping service: $svc"
            run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" services stop "$svc"
            rc=$?
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            [ "$rc" -eq 0 ] || log "brew services stop $svc returned $rc - verifying actual state"
        fi
        IFS=','
    done
    IFS="$old_ifs"

    waited=0
    unknown=0
    while [ "$waited" -lt 30 ]; do
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" services list
        rc=$?
        log_brew_output "$BREW_OUT"
        log_brew_output "$BREW_ERR"
        if [ "$rc" -ne 0 ]; then
            log "cannot verify brew services state (services list exit $rc)"
            return 1
        fi
        started=0
        IFS=','
        for svc in $STOP_SERVICES; do
            IFS="$old_ifs"
            svc=$(printf '%s' "$svc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            [ -n "$svc" ] || { IFS=','; continue; }
            line=$(awk -v s="$svc" '$1 == s {print; exit}' "$BREW_OUT" 2>/dev/null)
            if [ -n "$line" ]; then
                if printf '%s\n' "$line" | grep -qi 'started'; then
                    started=1
                elif ! printf '%s\n' "$line" | grep -qi 'stopped'; then
                    unknown=1
                fi
            fi
            IFS=','
        done
        IFS="$old_ifs"
        [ "$started" -eq 0 ] && break
        sleep 2
        waited=$((waited + 2))
    done

    # The last services list is the verification snapshot.  A listed service
    # must be explicitly stopped; an absent service is already absent.
    IFS=','
    for svc in $STOP_SERVICES; do
        IFS="$old_ifs"
        svc=$(printf '%s' "$svc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        [ -n "$svc" ] || { IFS=','; continue; }
        line=$(awk -v s="$svc" '$1 == s {print; exit}' "$BREW_OUT" 2>/dev/null)
        if [ -n "$line" ] && ! printf '%s\n' "$line" | grep -qi 'stopped'; then
            log "service '$svc' is not verified stopped: $line"
            failed=1
        fi
        IFS=','
    done
    IFS="$old_ifs"
    [ "$unknown" -eq 0 ] || failed=1
    return "$failed"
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
stop_services
rc=$?
if [ "$rc" -ne 0 ]; then
    finish_failure "$rc" 1
fi

# --------------------------------------------- UpgradeAll blacklist --------
# The staged policy file lists formula/cask names which must never be upgraded
# (settings "UpgradeAll blacklist").  brew can pin formulae, so they are pinned
# for the duration of this action and unpinned again on exit - also on
# failure.  Casks cannot be pinned; a blacklisted cask refuses the upgrade
# instead of being upgraded silently.
BLACKLIST_IDS="$TMP_DIR/blacklist.ids"
PINS_ADDED="$TMP_DIR/pins.added"
: >"$BLACKLIST_IDS"
: >"$PINS_ADDED"
POLICY_ERROR=""

policy_load() {
    [ -n "$UPGRADE_POLICY_FILE" ] || return 0
    case "$UPGRADE_POLICY_FILE" in
        /*) ;;
        *) POLICY_ERROR="policy file path is not absolute"; return 1 ;;
    esac
    case "$UPGRADE_POLICY_FILE" in
        *..*) POLICY_ERROR="policy file path contains .."; return 1 ;;
    esac
    if [ -L "$UPGRADE_POLICY_FILE" ] || [ ! -f "$UPGRADE_POLICY_FILE" ]; then
        POLICY_ERROR="policy file is not a regular file: $UPGRADE_POLICY_FILE"
        return 1
    fi
    if [ ! -r "$UPGRADE_POLICY_FILE" ]; then
        POLICY_ERROR="policy file is unreadable: $UPGRADE_POLICY_FILE"
        return 1
    fi
    # one identifier per line; strip CR and surrounding whitespace
    tr -d '\r' <"$UPGRADE_POLICY_FILE" 2>/dev/null | while IFS= read -r line; do
        line=$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        [ -n "$line" ] || continue
        printf '%s\n' "$line"
    done >"$BLACKLIST_IDS"
    log "policy: $(wc -l <"$BLACKLIST_IDS" | tr -d ' ') blacklisted package id(s) from $UPGRADE_POLICY_FILE"
    return 0
}

policy_count() { wc -l <"$BLACKLIST_IDS" | tr -d ' '; }

# is_formula <id>: 0 when brew has that formula installed
is_formula() {
    run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" list --versions "$1"
    local rc=$?
    log_brew_output "$BREW_OUT"
    log_brew_output "$BREW_ERR"
    [ "$rc" -eq 0 ] || return 1
    awk -v id="$1" '$1 == id { found = 1; exit } END { exit found ? 0 : 1 }' "$BREW_OUT"
}

# is_cask <id>: 0 when brew has that cask installed
is_cask() {
    run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" list --cask --versions "$1"
    local rc=$?
    log_brew_output "$BREW_OUT"
    log_brew_output "$BREW_ERR"
    [ "$rc" -eq 0 ] || return 1
    awk -v id="$1" '$1 == id { found = 1; exit } END { exit found ? 0 : 1 }' "$BREW_OUT"
}

apply_exclusions() {
    [ "$(policy_count)" -gt 0 ] || return 0
    local pinned_file="$TMP_DIR/pinned.now" id
    run_brew "$TIMEOUT_SECONDS" "$pinned_file" "$BREW_ERR" list --pinned
    log_brew_output "$pinned_file"
    log_brew_output "$BREW_ERR"
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        if is_cask "$id"; then
            log "blacklist: brew cask '$id' cannot be pinned - refusing the brew upgrade"
            return 1
        fi
        if ! is_formula "$id"; then
            log "blacklist: '$id' is not an installed formula - nothing to protect"
            continue
        fi
        if awk -v id="$id" '$1 == id { found = 1; exit } END { exit found ? 0 : 1 }' "$pinned_file"; then
            log "blacklist: formula '$id' is already pinned - leaving that pin in place"
            continue
        fi
        run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" pin "$id"
        if [ $? -ne 0 ]; then
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            log "blacklist: brew pin '$id' failed - refusing the brew upgrade"
            return 1
        fi
        log "blacklist: pinned formula '$id' for this action"
        printf '%s\n' "$id" >>"$PINS_ADDED"
    done <"$BLACKLIST_IDS"
    return 0
}

release_exclusions() {
    local id
    [ -s "$PINS_ADDED" ] || return 0
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        if run_brew "$TIMEOUT_SECONDS" "$BREW_OUT" "$BREW_ERR" unpin "$id"; then
            log "blacklist: unpinned formula '$id'"
        else
            log_brew_output "$BREW_OUT"
            log_brew_output "$BREW_ERR"
            log "blacklist: warning - could not unpin '$id'; run 'brew unpin $id' manually"
        fi
    done <"$PINS_ADDED"
    : >"$PINS_ADDED"
}

# A policy file that cannot be read must fail closed: without it a blacklisted
# package could be upgraded.
if [ -n "$UPGRADE_POLICY_FILE" ]; then
    if [ "$MODE_L" != "upgradeall" ]; then
        log "ignoring -UpgradePolicyFile for mode $MODE_L (UpgradeAll only)"
    elif ! policy_load; then
        log "policy: $POLICY_ERROR"
        finish_failure 1 1
    fi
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
            if [ "$rc" -ne 0 ]; then
                # A failing outdated probe must NEVER become a false
                # ALREADY-SATISFIED: log it and run the upgrade itself,
                # which is the authoritative check.
                log "brew outdated probe for '$PACKAGE_ID' failed (exit $rc) - cannot verify, proceeding with the upgrade"
            else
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
        # Blacklisted formulae must be pinned before brew touches anything.
        if ! apply_exclusions; then
            finish_failure 1 1
        fi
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
        release_exclusions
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
    # The collector caches its payload for up to 24h; after a successful change
    # it describes the machine as it was before, so the next inventory would
    # keep reporting the old version. Drop it instead of waiting out the TTL -
    # also on the reboot-pending path, where the change did happen.
    _cache="${PKG_CACHE_DIR:-/var/tmp/ocs-pkgmgr/last-scan.json}"
    # PKG_CACHE_DIR may name the cache file or its directory (see the collector)
    if [ -d "$_cache" ]; then
        _cache="$_cache/last-scan.json"
    fi
    if [ -f "$_cache" ] && [ ! -L "$_cache" ]; then
        if rm -f "$_cache" 2>/dev/null; then
            log "invalidated the collector cache after $MODE_L ${PACKAGE_ID:-UpgradeAll} ($_cache)"
        else
            log "warning: could not invalidate the collector cache $_cache"
        fi
    fi
    # the brew output must STATE that a reboot is required - a mere
    # occurrence of the word "reboot" (release notes chatter etc.) is
    # not a reboot signal
    if grep -Eqi '(reboot|restart) required|please reboot' "$BREW_OUT" "$BREW_ERR" 2>/dev/null; then
        log "success, reboot required (brew output states a reboot is required)"
        emit_result_summary "REBOOT-REQUIRED: brew output states a reboot is required"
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
