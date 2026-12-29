#!/bin/bash
# runner.sh - package action runner for the OCS pkgmgr extension (Linux).
#
# Invoked by the OCS Inventory v3 agent (as root) via EXEC with an absolute
# path. Usage:
#
#   runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall
#             [-PackageId <id>]
#             [-Manager <apt|apk|pacman|flatpak|snap|nix|dnf|pkg|brew>]
#             [-StopServices <svc1,svc2>] [-TimeoutSeconds 1800]
#             [-LogRetentionDays 30] [-UpgradePolicyFile <path>]
#
# An UpgradeAll job may name a policy file holding one package identifier per
# line: those packages must never be upgraded.  The runner enforces that with
# each provider's native exclusion mechanism - apt-mark hold, pacman
# --ignore, flatpak mask, snap refresh --hold, dnf versionlock and brew pin -
# for the duration of the action, and releases every lock it created
# afterwards (also when the action fails).  A provider without a working
# exclusion mechanism refuses its upgrade instead of silently upgrading an
# excluded package.
#
# A final single-line summary is printed on stdout (the only stdout write):
#   "SUCCESS: ..." / "ALREADY-SATISFIED: <id>" / "ALREADY-UP-TO-DATE" /
#   "ALREADY-ABSENT: <id>" / "REBOOT-REQUIRED: ..." /
#   "FAILURE exit=N: <log tail>"
#
# Exit codes (hard contract):
#   0     success / already-satisfied
#   3010  reboot required (/var/run/reboot-required present, or for pacman:
#         the linux kernel package was in the upgraded set)
#   1     failure (log tail included in the summary)
#   2     no supported package manager / unsafe server-supplied token
#
# Unix exit statuses are only eight bits: requesting exit 3010 is observed by
# a Unix agent as 194 (3010 modulo 256), NOT as numeric 3010.  The bounded
# REBOOT-REQUIRED summary mirrored to stderr is therefore authoritative on
# Linux; direct callers also receive it on stdout.
#
# Manager resolution for Install/Upgrade: -Manager if given, else probe in the
# order apt, apk, dnf, pacman, flatpak, snap, nix, pkg, brew (apt-cache policy -> apt;
# apk search -x;
# dnf info; pacman -Si; flatpak remote-info on configured remotes; snap info;
# nix eval nixpkgs#<id> / nix-env -qa; pkg info; brew info).  An explicit
# -Manager nix resolves without an attribute probe: evaluating a nixpkgs
# attribute is expensive and the install itself is authoritative.
# UpgradeAll checks every available manager unless -Manager restricts it.
#
# Uninstall/Reinstall: -Manager if given, else the first manager (same probe
# order apt, apk, dnf, pacman, flatpak, snap, nix, pkg, brew) that has the package
# INSTALLED (dpkg-query / apk info -v / pacman -Qi / rpm -q / flatpak list / snap list /
# nix profile list / nix-env -q / pkg query / brew list --versions). Uninstall of a package that is not
# installed under the resolved manager prints "ALREADY-ABSENT: <id>" and
# exits 0; Reinstall of a not-installed package degrades to a plain Install.
# Per-manager operations:
#   apt      Uninstall: apt-get remove -y <id> (config files are kept, no
#            purge); Reinstall: apt-get install -y --reinstall <id>
#   apk      Install: apk add --no-interactive --no-progress <id>; Upgrade:
#            apk add --upgrade --no-interactive --no-progress <id> (a named
#            upgrade is deterministic); UpgradeAll: apk upgrade --available
#            --no-interactive --no-progress (only packages with a newer
#            repository version move); Uninstall: apk del --no-progress <id>;
#            Reinstall: apk fix <id> (apk has no reinstall verb - 'apk fix'
#            re-installs the package files from the repository)
#   pacman   Uninstall: pacman -R --noconfirm <id> (no -Rns: dependencies are
#            kept); Reinstall: pacman -S --noconfirm <id> (AUR via yay like
#            Install)
#   dnf      Uninstall: dnf -y remove <id>; Reinstall: dnf -y reinstall <id>
#   flatpak  Uninstall: flatpak uninstall -y --system <id>, retried with
#            --user when the system removal fails (user installs);
#            Reinstall: flatpak install -y --system --reinstall <id> with the
#            same --user retry
#   snap     Uninstall: snap remove <id>; Reinstall: snap refresh <id> (snap
#            has no reinstall operation - refresh re-deploys the snap from
#            its channel, the closest equivalent)
#   nix      Install: nix profile install nixpkgs#<id> (flakes), falling back
#            to nix-env -iA nixpkgs.<id> (classic CLI / flakes disabled);
#            Upgrade: nix profile upgrade <id>, falling back to nix-env -u
#            <id>; UpgradeAll: nix profile upgrade --all (retried as
#            nix profile upgrade '.*' on older CLIs), falling back to
#            nix-env -u; Uninstall: nix profile remove <id>, falling back to
#            nix-env -e <id>; Reinstall: nix profile upgrade <id> (nix has no
#            reinstall verb - the upgrade re-realises the package from its
#            flake, the same "closest equivalent" rule as snap)
#   pkg      Uninstall: pkg delete -y <id>; Reinstall: pkg install -fy <id>
#   brew     Uninstall: brew uninstall <id> (cask variant brew uninstall
#            --cask <id>, incl. the 'No available formula' retry like the
#            install path); Reinstall: brew reinstall <id> (cask variant
#            brew reinstall --cask <id>)
#
# Homebrew (brew, incl. Homebrew-on-Linux/Linuxbrew) REFUSES to run as root:
# every brew invocation is delegated to a non-root user
# ($OCS_PKGMGR_BREW_USER, else the owner of the brew executable) via
# "runuser -u <user> --"; without a usable user the runner exits 2.
#
# All package-manager operations run under `timeout <TimeoutSeconds>`.
# Logging: /var/lib/ocs-pkgmgr/logs/pkgmgr-action-YYYYmmdd-HHMMSS.log (env
# PKG_LOG_DIR overrides the directory), one log line per package-manager
# output line; logs older than LogRetentionDays (clamped to >= 1) are purged
# at start. Everything but the final summary line goes to the log file.

set -u
umask 077
# Package-manager output parsing must be locale-independent (apt translates
# the "Candidate:" label of apt-cache policy).  Force the C locale for every
# child process.
export LC_ALL=C LANG=C

# ------------------------------------------------------------------ defaults
MODE=""
PACKAGE_ID=""
MANAGER_ARG=""
STOP_SERVICES=""
TIMEOUT_SECONDS=1800
RETENTION_DAYS=30
UPGRADE_POLICY_FILE=""
REBOOT_FILE="${PKG_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"

usage() {
  printf '%s\n' \
    'usage: runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall [-PackageId <id>]' \
    '                [-Manager <apt|apk|pacman|flatpak|snap|nix|dnf|pkg|brew>]' \
    '                [-StopServices <svc1,svc2>] [-TimeoutSeconds 1800]' \
    '                [-LogRetentionDays 30]' \
    '                [-UpgradePolicyFile <path>]' >&2
}

# ------------------------------------------------------------- argument parse
while [ $# -gt 0 ]; do
  key=$1
  shift
  val=""
  case "$key" in
    -Mode|-PackageId|-Manager|-StopServices|-TimeoutSeconds|-LogRetentionDays|-UpgradePolicyFile)
      if [ $# -gt 0 ]; then val=$1; shift; fi
      ;;
  esac
  case "$key" in
    -Mode) MODE=$val ;;
    -PackageId) PACKAGE_ID=$val ;;
    -Manager) MANAGER_ARG=$val ;;
    -StopServices) STOP_SERVICES=$val ;;
    -TimeoutSeconds) TIMEOUT_SECONDS=$val ;;
    -LogRetentionDays) RETENTION_DAYS=$val ;;
    -UpgradePolicyFile) UPGRADE_POLICY_FILE=$val ;;
    -h|--help) usage; exit 0 ;;
    *) : ;;
  esac
done

case "$TIMEOUT_SECONDS" in ''|*[!0-9]*|0) TIMEOUT_SECONDS=1800 ;; esac
case "$RETENTION_DAYS" in ''|*[!0-9]*) RETENTION_DAYS=30 ;; esac
[ "$RETENTION_DAYS" -lt 1 ] && RETENTION_DAYS=1

# ------------------------------------------------------------------ logging
LOG_DIR="${PKG_LOG_DIR:-/var/lib/ocs-pkgmgr/logs}"
LOG_FILE=""
RUN_TMP_DIR=""
TIMEOUT_AVAILABLE=1

# Never use an attacker-controlled fallback directory.  The effective owner
# must match our UID (root-owned for a root agent), and no group/other write
# bit is accepted.  Root additionally requires a private directory when the
# path is in a temporary directory.
secure_dir() {
  local d=$1 private_check
  [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || return 1
  [ -z "$(find "$d" -maxdepth 0 -perm /022 -print 2>/dev/null)" ] || return 1
  if [ "$EUID" -eq 0 ]; then
    case "$d" in
      /tmp|/tmp/*|/var/tmp|/var/tmp/*|"${TMPDIR:-/nonexistent}"|"${TMPDIR:-/nonexistent}"/*)
        private_check=$(find "$d" -maxdepth 0 -perm /077 -print 2>/dev/null)
        [ -z "$private_check" ] || return 1
        ;;
    esac
  fi
  return 0
}

setup_logging() {
  if [ -e "$LOG_DIR" ] || [ -L "$LOG_DIR" ]; then
    secure_dir "$LOG_DIR" || return 1
  else
    mkdir -p "$LOG_DIR" 2>/dev/null || return 1
    secure_dir "$LOG_DIR" || return 1
  fi
  # Unique files prevent concurrent actions from sharing a log.  Retention
  # below bounds the number of files; mktemp also prevents symlink clobbering.
  LOG_FILE=$(mktemp "$LOG_DIR/pkgmgr-action-$(date +%Y%m%d-%H%M%S)-XXXXXX.log" 2>/dev/null) || return 1
  [ -f "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ] && [ -O "$LOG_FILE" ] || return 1
  exec 3>>"$LOG_FILE" 2>/dev/null || return 1
  exec 2>&3
  return 0
}

# This is deliberately before validation, probes, process stops, or changes.
exec 4>&2

if ! setup_logging; then
  printf 'FAILURE exit=1: secure logging unavailable; action refused\n'
  printf 'FAILURE exit=1: secure logging unavailable; action refused\n' >&4
  exit 1
fi

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&3; }

# purge action logs older than the retention window (only in the verified
# directory); the current unique log is never a predictable shared file.
if [ -w "$LOG_DIR" ]; then
  find "$LOG_DIR" -maxdepth 1 -type f -name 'pkgmgr-action-*.log' \
    -mtime +"$((RETENTION_DAYS - 1))" -delete 2>/dev/null
fi

log_tail() {
  local text
  text=$(tail -n 10 "$LOG_FILE" 2>/dev/null | tr '\n' ' ' | tr -s ' ')
  if [ ${#text} -gt 2000 ]; then printf '%s...' "${text:0:2000}"; else printf '%s' "$text"; fi
}

bounded_summary() {
  local text=$1
  text=$(printf '%s' "$text" | tr '\r\n' '  ')
  if [ ${#text} -gt 4000 ]; then printf '%s...' "${text:0:4000}"; else printf '%s' "$text"; fi
}

# Nonzero agent results consume stderr, while direct callers still receive
# the traditional stdout summary.  Success paths do not use this helper.
emit_result_summary() {
  local text
  text=$(bounded_summary "$1")
  printf '%s\n' "$text"
  printf '%s\n' "$text" >&4
}

finish_failure() {
  local label=$1 code=$2 summary
  log "action failed (exit $label)"
  summary=$(printf 'FAILURE exit=%s: %s' "$label" "$(log_tail)")
  emit_result_summary "$summary"
  exit "$code"
}

# The collector caches its payload for up to 24h; after a successful change
# that cache describes the machine as it was before, so the next inventory
# would keep reporting the old version. Drop it instead of waiting out the TTL.
invalidate_collector_cache() {
  _dir="${PKG_CACHE_DIR:-${CACHE_DIR:-/var/lib/ocs-pkgmgr}}"
  _file="$_dir/last-scan.json"
  if [ -f "$_file" ] && [ ! -L "$_file" ]; then
    if rm -f "$_file" 2>/dev/null; then
      log "invalidated the collector cache after $1 ($_file)"
    else
      log "warning: could not invalidate the collector cache $_file"
    fi
  fi
}

# Every execution is bounded.  coreutils timeout gets a kill-after grace
# period; the fallback uses a private watchdog directory and kills/reaps the
# complete process group.  There is intentionally no direct, untimed fallback.
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_AVAILABLE=1
else
  TIMEOUT_AVAILABLE=0
  RUN_TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ocs-pkgmgr-runner.XXXXXX" 2>/dev/null) || {
    log 'cannot create private timeout directory'
    finish_failure 1 1
  }
  if ! secure_dir "$RUN_TMP_DIR"; then
    rm -rf "$RUN_TMP_DIR" 2>/dev/null
    log 'unsafe timeout directory; action refused'
    finish_failure 1 1
  fi
  log "warning: coreutils timeout not found - using process-group watchdog"
fi

cleanup_runner() {
  # Release every blacklist lock this run created before the temp dir (and the
  # timeout helper it may need) disappears.
  release_exclusions 2>/dev/null || true
  [ -z "$RUN_TMP_DIR" ] || rm -rf "$RUN_TMP_DIR" 2>/dev/null
}
trap cleanup_runner EXIT

stop_watchdog() { # watchdog-pid sleep-pid-file
  local wdpid=$1 sleep_file=$2 spid=""
  if [ -r "$sleep_file" ]; then
    read -r spid <"$sleep_file" 2>/dev/null || spid=""
    case "$spid" in ''|*[!0-9]*) ;; *) kill -KILL "$spid" 2>/dev/null ;; esac
  fi
  kill -TERM "$wdpid" 2>/dev/null
  kill -TERM -- "-$wdpid" 2>/dev/null
  kill -KILL -- "-$wdpid" 2>/dev/null
  if command -v pkill >/dev/null 2>&1; then
    pkill -KILL -P "$wdpid" 2>/dev/null
  fi
  kill -KILL "$wdpid" 2>/dev/null
  wait "$wdpid" 2>/dev/null
  if [ -r "$sleep_file" ]; then
    read -r spid <"$sleep_file" 2>/dev/null || spid=""
    case "$spid" in ''|*[!0-9]*) ;; *) kill -KILL "$spid" 2>/dev/null ;; esac
  fi
}

# run_timed CAPTURE SECS CMD...; CAPTURE=1 combines stderr into stdout for
# op(), CAPTURE=0 sends stderr to the already-open log descriptor.
run_timed() {
  local capture=$1 secs=$2
  shift 2
  if [ "$TIMEOUT_AVAILABLE" -eq 1 ]; then
    if [ "$capture" -eq 1 ]; then
      timeout --kill-after=5 "$secs" "$@" 2>&1
    else
      timeout --kill-after=5 "$secs" "$@" 2>&3
    fi
    return $?
  fi
  [ -n "$RUN_TMP_DIR" ] || return 125
  local pid wdpid rc flag sleep_file spid src
  flag=$(mktemp "$RUN_TMP_DIR/flag.XXXXXX" 2>/dev/null) || return 125
  rm -f "$flag"
  sleep_file="$flag.sleep"
  set -m
  if [ "$capture" -eq 1 ]; then
    "$@" 2>&1 &
  else
    "$@" 2>&3 &
  fi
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
      spid=""
      kill -KILL -- "-$pid" 2>/dev/null
    fi
  ) </dev/null >/dev/null 2>&3 &
  wdpid=$!
  set +m
  wait "$pid"; rc=$?
  stop_watchdog "$wdpid" "$sleep_file"
  if [ -e "$flag" ]; then
    rm -f "$flag" "$sleep_file"
    return 124
  fi
  rm -f "$flag" "$sleep_file"
  return "$rc"
}

tmo() { # tmo <seconds> <command...>
  local secs=$1
  shift
  run_timed 0 "$secs" "$@"
}

tmo_capture() { # tmo_capture <seconds> <command...>
  local secs=$1
  shift
  run_timed 1 "$secs" "$@"
}

# run one package-manager operation; captures stdout AND stderr (errors like
# pacman's "target not found" must be parseable), logs one log line per
# package-manager output line
OP_RC=0 OP_OUT=""
op() {
  local out rc
  log "exec: $*"
  out=$(tmo_capture "$TIMEOUT_SECONDS" "$@")
  rc=$?
  if [ -n "$out" ]; then printf '%s\n' "$out" >&3; fi
  OP_RC=$rc
  OP_OUT=$out
  log "exit code: $rc"
  return "$rc"
}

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

# ---------------------------------------------------------------- validation
if ! validate_runner_tokens; then
  finish_failure 2 2
fi

MODE_LC=$(printf '%s' "$MODE" | tr '[:upper:]' '[:lower:]')
case "$MODE_LC" in
  install|upgrade|upgradeall|uninstall|reinstall) ;;
  *)
    log "invalid or missing -Mode '$MODE'"
    finish_failure 1 1
    ;;
esac

case "$MANAGER_ARG" in
  ""|apt|apk|dnf|pacman|flatpak|snap|nix|pkg|brew) ;;
  *)
    log "invalid -Manager '$MANAGER_ARG' (apt|apk|pacman|flatpak|snap|nix|dnf|pkg|brew)"
    finish_failure 1 1
    ;;
esac

PROBE_TIMEOUT=$TIMEOUT_SECONDS
[ "$PROBE_TIMEOUT" -gt 120 ] && PROBE_TIMEOUT=120

# Keep every apt transaction non-interactive and deterministic about locally
# modified conffiles.  These options are appended to each apt-get operation so
# existing callers and logs retain the operation prefix.
APT_DPKG_OPTS=(-o 'Dpkg::Options::=--force-confdef' -o 'Dpkg::Options::=--force-confold')

log "=== pkgmgr runner start (pid $$) ==="
log "mode=$MODE package_id=$PACKAGE_ID manager=${MANAGER_ARG:-auto} timeout=${TIMEOUT_SECONDS}s retention=${RETENTION_DAYS}d"

# --------------------------------------------------------- manager resolution
# Homebrew lives off PATH in service contexts; Linuxbrew's default prefix is
# probed when `command -v brew` finds nothing.
find_brew() {
  BREW_BIN=""
  if command -v brew >/dev/null 2>&1; then
    BREW_BIN=$(command -v brew)
  elif [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
    BREW_BIN=/home/linuxbrew/.linuxbrew/bin/brew
    PATH="/home/linuxbrew/.linuxbrew/bin:$PATH"
    export PATH
  fi
}

# Homebrew refuses root: resolve the delegating user ($OCS_PKGMGR_BREW_USER,
# else the owner of the brew executable) BEFORE any brew call. 0 = brew
# usable (as root: delegated), 1 = not usable (root + no user / no runuser).
ensure_brew_ready() {
  [ "$BREW_READY" -eq 1 ] && return 0
  find_brew
  if [ -z "$BREW_BIN" ]; then
    log "brew not found (PATH, /home/linuxbrew/.linuxbrew/bin/brew)"
    return 1
  fi
  BREW_USER="${OCS_PKGMGR_BREW_USER:-}"
  BREW_DELEGATE=0
  if [ "$(id -u)" -eq 0 ]; then
    if [ -z "$BREW_USER" ]; then
      BREW_USER=$(stat -c %U "$BREW_BIN" 2>/dev/null)
    fi
    if [ -z "$BREW_USER" ] || [ "$BREW_USER" = "root" ]; then
      log "FAILURE: running as root and no usable non-root brew user found (set OCS_PKGMGR_BREW_USER)"
      return 1
    fi
    if ! command -v runuser >/dev/null 2>&1; then
      log "FAILURE: runuser not found - cannot delegate brew to user '$BREW_USER' (set OCS_PKGMGR_BREW_USER)"
      return 1
    fi
    BREW_DELEGATE=1
    log "running as root: delegating brew commands to user '$BREW_USER'"
  fi
  BREW_READY=1
  return 0
}

brew_exec() { # brew_exec <seconds> <args...>: brew under timeout, stdout to caller
  local secs=$1
  shift
  if [ "$BREW_DELEGATE" -eq 1 ]; then
    tmo "$secs" runuser -u "$BREW_USER" -- "$BREW_BIN" "$@"
  else
    tmo "$secs" "$BREW_BIN" "$@"
  fi
}

brew_op() { # brew_op <args...>: one brew operation (as resolved user), op-style
  if [ "$BREW_DELEGATE" -eq 1 ]; then
    op runuser -u "$BREW_USER" -- "$BREW_BIN" "$@"
  else
    op "$BREW_BIN" "$@"
  fi
}

# --------------------------------------------------------------- nix CLI
# nix lives off PATH in service contexts: the multi-user default profile and
# the current user's profile are probed when `command -v nix` finds nothing.
# OCS_PKGMGR_NIX_PROFILE may name an explicit <prefix>/bin directory.
NIX_READY=0 NIX_BIN="" NIX_ENV_BIN=""
find_nix() {
  [ "$NIX_READY" -eq 1 ] && return 0
  if command -v nix >/dev/null 2>&1; then NIX_BIN=$(command -v nix); fi
  if command -v nix-env >/dev/null 2>&1; then NIX_ENV_BIN=$(command -v nix-env); fi
  if [ -z "$NIX_BIN$NIX_ENV_BIN" ]; then
    local candidate
    for candidate in "${OCS_PKGMGR_NIX_PROFILE:-}" /nix/var/nix/profiles/default/bin \
                     "${HOME:-/root}/.nix-profile/bin"; do
      [ -n "$candidate" ] || continue
      [ -x "$candidate/nix" ] || [ -x "$candidate/nix-env" ] || continue
      PATH="$candidate:$PATH"
      export PATH
      if command -v nix >/dev/null 2>&1; then NIX_BIN=$(command -v nix); fi
      if command -v nix-env >/dev/null 2>&1; then NIX_ENV_BIN=$(command -v nix-env); fi
      break
    done
  fi
  NIX_READY=1
  if [ -z "$NIX_BIN$NIX_ENV_BIN" ]; then
    log "nix not found (PATH, /nix/var/nix/profiles/default/bin, ~/.nix-profile/bin)"
    return 1
  fi
  log "nix: nix='${NIX_BIN:-none}' nix-env='${NIX_ENV_BIN:-none}'"
  return 0
}

nix_call() { # nix_call <seconds> <args...>: flakes CLI (nix), stdout to caller
  local secs=$1
  shift
  tmo "$secs" "$NIX_BIN" "$@"
}

nix_env_call() { # nix_env_call <seconds> <args...>: classic CLI (nix-env)
  local secs=$1
  shift
  tmo "$secs" "$NIX_ENV_BIN" "$@"
}

nix_op() { # op-style flakes invocation
  op "$NIX_BIN" "$@"
}

nix_env_op() { # op-style classic invocation
  op "$NIX_ENV_BIN" "$@"
}

# Nix's own name/version convention: the version starts at the FIRST hyphen
# that is followed by a digit ("linux-headers-6.1" -> linux-headers / 6.1).
nix_split_nv() { # <string> -> "name<TAB>version"
  printf '%s\n' "$1" | awk '{
    if (match($0, /-[0-9]/)) { print substr($0, 1, RSTART - 1) "\t" substr($0, RSTART + 1) }
    else { print $0 "\t" }
  }'
}

# The ids nix can act on (profile element names, else store-path names).
nix_installed_names() {
  local out rc
  find_nix || return 1
  if [ -n "$NIX_BIN" ]; then
    out=$(nix_call "$PROBE_TIMEOUT" profile list 2>/dev/null)
    rc=$?
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out" | awk '
        function storename(base,   n) {
          sub(/^[^-]*-/, "", base)
          if (match(base, /-[0-9]/)) base = substr(base, 1, RSTART - 1)
          return base
        }
        /^[ \t]*(Name|Index):/ {
          key = $0
          sub(/^[ \t]*(Name|Index):[ \t]*/, "", key)
          gsub(/[ \t]+$/, "", key)
          if (key != "" && key !~ /^[0-9]+$/ && key !~ /[^A-Za-z0-9._+:~@-]/ && !(key in seen)) {
            print key
            seen[key] = 1
          }
          next
        }
        /^[ \t]*Store paths?:/ {
          line = $0
          sub(/^[ \t]*Store paths?:[ \t]*/, "", line)
          n = split(line, parts, /[ \t]+/)
          for (i = 1; i <= n; i++) {
            if (parts[i] !~ /^\/nix\/store\//) continue
            base = parts[i]
            sub(/.*\//, "", base)
            base = storename(base)
            if (base != "" && base !~ /[^A-Za-z0-9._+:~@-]/ && !(base in seen)) {
              print base
              seen[base] = 1
            }
          }
          next
        }
      '
      return 0
    fi
  fi
  if [ -n "$NIX_ENV_BIN" ]; then
    out=$(nix_env_call "$PROBE_TIMEOUT" -q 2>/dev/null)
    rc=$?
    [ $rc -eq 0 ] || return 1
    printf '%s\n' "$out" | awk '{
      tok = $1
      if (tok == "") next
      if (match(tok, /-[0-9]/)) tok = substr(tok, 1, RSTART - 1)
      if (tok !~ /[^A-Za-z0-9._+:~@-]/) print tok
    }'
    return 0
  fi
  return 1
}

# The installed nix packages with their versions: "name<TAB>version" lines.
nix_installed_versions() {
  local out rc
  find_nix || return 1
  if [ -n "$NIX_BIN" ]; then
    out=$(nix_call "$PROBE_TIMEOUT" profile list 2>/dev/null)
    rc=$?
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out" | awk '
        function emit(base, key) {
          sub(/^[^-]*-/, "", base)
          if (match(base, /-[0-9]/)) {
            name = substr(base, 1, RSTART - 1)
            ver = substr(base, RSTART + 1)
          } else {
            name = base
            ver = ""
          }
          if (name == "" || name ~ /[^A-Za-z0-9._+:~@-]/) return
          if (name in seen) return
          seen[name] = 1
          print name "\t" ver
        }
        /^[ \t]*Store paths?:/ {
          line = $0
          sub(/^[ \t]*Store paths?:[ \t]*/, "", line)
          n = split(line, parts, /[ \t]+/)
          for (i = 1; i <= n; i++) {
            if (parts[i] !~ /^\/nix\/store\//) continue
            base = parts[i]
            sub(/.*\//, "", base)
            emit(base)
          }
          next
        }
      '
      return 0
    fi
  fi
  if [ -n "$NIX_ENV_BIN" ]; then
    out=$(nix_env_call "$PROBE_TIMEOUT" -q 2>/dev/null)
    rc=$?
    [ $rc -eq 0 ] || return 1
    printf '%s\n' "$out" | awk '{
      tok = $1
      if (tok == "") next
      if (match(tok, /-[0-9]/)) { name = substr(tok, 1, RSTART - 1); ver = substr(tok, RSTART + 1) }
      else { name = tok; ver = "" }
      if (name !~ /[^A-Za-z0-9._+:~@-]/) print name "\t" ver
    }'
    return 0
  fi
  return 1
}

# The upgrade dry run: the only trustworthy source of available versions.
# Neither CLI can print a candidate version, and a dry run realises nothing.
nix_dry_run_output() {
  local out rc
  find_nix || return 1
  if [ -n "$NIX_BIN" ]; then
    out=$(nix_call "$PROBE_TIMEOUT" profile upgrade --all --dry-run 2>/dev/null)
    rc=$?
    if [ $rc -ne 0 ]; then
      # older CLIs take a regex instead of --all
      out=$(nix_call "$PROBE_TIMEOUT" profile upgrade '.*' --dry-run 2>/dev/null)
      rc=$?
    fi
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  if [ -n "$NIX_ENV_BIN" ]; then
    out=$(nix_env_call "$PROBE_TIMEOUT" -u --dry-run 2>/dev/null)
    rc=$?
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  return 1
}

# Pending nix upgrades: "name<TAB>version" lines, one per package the dry run
# would realise at a DIFFERENT version than the installed one.
nix_pending() {
  local out installed rest nv name ver
  out=$(nix_dry_run_output) || return 1
  installed=$(nix_installed_versions) || return 2
  printf '%s\n' "$out" | grep -o '/nix/store/[A-Za-z0-9._+~-]*' | while IFS= read -r path; do
    rest=${path##*/}
    rest=${rest#*-}
    nv=$(nix_split_nv "$rest")
    name=${nv%%$'\t'*}
    ver=${nv#*$'\t'}
    [ -n "$name" ] && [ -n "$ver" ] || continue
    cur=$(printf '%s\n' "$installed" | awk -v id="$name" -F'\t' '$1 == id { print $2; exit }')
    [ -n "$cur" ] || continue
    [ "$cur" = "$ver" ] && continue
    printf '%s\t%s\n' "$name" "$ver"
  done
}

manager_available() { # command -v on the manager's main binary
  case "$1" in
    apt) command -v apt-get >/dev/null 2>&1 ;;
    apk) command -v apk >/dev/null 2>&1 ;;
    dnf) command -v dnf >/dev/null 2>&1 ;;
    pacman) command -v pacman >/dev/null 2>&1 ;;
    flatpak) command -v flatpak >/dev/null 2>&1 ;;
    snap) command -v snap >/dev/null 2>&1 ;;
    nix) find_nix ;;
    pkg) command -v pkg >/dev/null 2>&1 ;;
    brew) ensure_brew_ready ;;
    *) return 1 ;;
  esac
}

aur_call() { # run yay as the configured build user (NEVER as root)
  # AUR helpers honor the same server-supplied budget as every other action;
  # a hard-coded 120 second timeout could otherwise outlive the requested one.
  if [ "$(id -u)" -eq 0 ]; then
    if command -v runuser >/dev/null 2>&1; then
      tmo "$TIMEOUT_SECONDS" runuser -u "$OCS_PKGMGR_BUILD_USER" -- yay "$@"
    else
      log "runuser not found - cannot run yay as build user"
      return 1
    fi
  else
    tmo "$TIMEOUT_SECONDS" yay "$@"
  fi
}

FLATPAK_REMOTES_LOADED=0
FLATPAK_REMOTES=""
load_flatpak_remotes() {
  [ "$FLATPAK_REMOTES_LOADED" -eq 0 ] || return 0
  local out rc line
  out=$(tmo "$PROBE_TIMEOUT" flatpak remotes --columns=name); rc=$?
  FLATPAK_REMOTES=""
  if [ $rc -eq 0 ]; then
    while IFS= read -r line; do
      line=$(printf '%s' "$line" | awk '{print $1}')
      case "$line" in ''|Name|name|NAME) continue ;; esac
      if [ -z "$FLATPAK_REMOTES" ]; then FLATPAK_REMOTES=$line; else FLATPAK_REMOTES="$FLATPAK_REMOTES $line"; fi
    done <<<"$out"
  fi
  # Older flatpak versions may not support --columns=name.  An empty or
  # unreadable enumeration gets one logged compatibility fallback; when
  # remotes are listed, only those configured remotes are queried.
  if [ -z "$FLATPAK_REMOTES" ]; then
    FLATPAK_REMOTES="flathub"
    log "flatpak: remote enumeration unavailable/empty (exit $rc) - trying flathub as compatibility fallback"
  else
    log "flatpak: configured remotes: $FLATPAK_REMOTES"
  fi
  FLATPAK_REMOTES_LOADED=1
}

flatpak_remote_info() { # <id>: print the first successful configured-remote info
  local pid=$1 remote out rc
  load_flatpak_remotes
  for remote in $FLATPAK_REMOTES; do
    out=$(tmo "$PROBE_TIMEOUT" flatpak remote-info "$remote" "$pid"); rc=$?
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out"
      return 0
    fi
    log "flatpak: remote-info $remote $pid failed (exit $rc) - trying next configured remote"
  done
  return 1
}

probe_manager() { # probe_manager <manager> <id>: 0 if the manager knows <id>
  local m=$1 pid=$2 out rc=1
  case "$m" in
    apk)
      # apk search -x is an exact-name index query.  It exits 0 even without a
      # hit, so the OUTPUT decides (like apt's Candidate check).
      command -v apk >/dev/null 2>&1 || return 1
      out=$(tmo "$PROBE_TIMEOUT" apk search -x "$pid"); rc=$?
      if [ $rc -eq 0 ] && [ -n "$(printf '%s\n' "$out" | grep -v '^WARNING' | grep -v '^$' | head -n 1)" ]; then
        rc=0
      else
        rc=1
      fi
      ;;
    apt)
      command -v apt-cache >/dev/null 2>&1 || return 1
      out=$(tmo "$PROBE_TIMEOUT" apt-cache policy "$pid"); rc=$?
      # apt-cache policy exits 0 even for unknown ids - judge the OUTPUT,
      # not the exit code: the package is known only when a candidate is
      # listed (unknown ids print no "Candidate:" line at all)
      if [ $rc -eq 0 ]; then
        if printf '%s\n' "$out" | grep -q 'Candidate:'; then
          rc=0
        else
          rc=1
        fi
      fi
      ;;
    dnf)
      out=$(tmo "$PROBE_TIMEOUT" dnf info "$pid"); rc=$?
      ;;
    pacman)
      out=$(tmo "$PROBE_TIMEOUT" pacman -Si "$pid"); rc=$?
      if [ $rc -ne 0 ] && command -v yay >/dev/null 2>&1 \
        && [ -n "${OCS_PKGMGR_BUILD_USER:-}" ]; then
        # AUR packages are known to yay, not to pacman -Si.  yay -Si is an
        # exact-id info query; a search (-Ss) would match any AUR package
        # whose name merely CONTAINS the id and resolve the wrong manager.
        out=$(aur_call -Si "$pid"); rc=$?
      fi
      ;;
    flatpak)
      # `flatpak info` only knows INSTALLED apps, so Install could never
      # resolve; query every configured remote, not just flathub.
      out=$(flatpak_remote_info "$pid"); rc=$?
      ;;
    snap)
      out=$(tmo "$PROBE_TIMEOUT" snap info "$pid"); rc=$?
      ;;
    nix)
      # nix has no exact-id info query: evaluate the nixpkgs attribute (the
      # flakes CLI) or ask the channel (classic).  Both are read-only.
      find_nix || return 1
      if [ -n "$NIX_BIN" ]; then
        out=$(nix_call "$PROBE_TIMEOUT" eval --raw "nixpkgs#$pid.name"); rc=$?
        if [ $rc -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
          out=$(nix_env_call "$PROBE_TIMEOUT" -qa "nixpkgs.$pid" 2>/dev/null); rc=$?
        fi
      else
        out=$(nix_env_call "$PROBE_TIMEOUT" -qa "nixpkgs.$pid" 2>/dev/null); rc=$?
      fi
      ;;
    pkg)
      out=$(tmo "$PROBE_TIMEOUT" pkg info "$pid"); rc=$?
      ;;
    brew)
      ensure_brew_ready || return 1
      out=$(brew_exec "$PROBE_TIMEOUT" info "$pid"); rc=$?
      ;;
    *) return 1 ;;
  esac
  if [ $rc -eq 0 ]; then
    log "probe: $m knows package '$pid'"
    return 0
  fi
  log "probe: $m does not know package '$pid' (exit $rc)"
  return 1
}

RESOLVED=""
# Homebrew state (resolved lazily, before the first brew invocation)
BREW_BIN="" BREW_USER="" BREW_DELEGATE=0 BREW_READY=0 BREW_IS_CASK=0
# Reinstall: 1 when the package was NOT installed when the action started
# (reinstall of an absent package degrades to a plain install)
REINSTALL_FRESH=0
resolve_install_manager() { # <id> -> 0 resolved, 1 unknown package, 2 no manager
  local pid=$1 m any=0
  # nix has no cheap exact-id info query: evaluating a nixpkgs attribute
  # fetches the flake.  With an explicit -Manager nix the install itself is
  # the authoritative probe, so resolution skips the attribute evaluation
  # (a wrong attribute fails loudly in the operation instead).
  if [ "$MANAGER_ARG" = "nix" ]; then
    if manager_available nix; then
      log "probe: explicit -Manager nix - resolving without an attribute probe"
      RESOLVED=nix
      return 0
    fi
    return 2
  fi
  for m in apt apk dnf pacman flatpak snap nix pkg brew; do
    manager_available "$m" || continue
    any=1
    if [ -n "$MANAGER_ARG" ] && [ "$m" != "$MANAGER_ARG" ]; then continue; fi
    if probe_manager "$m" "$pid"; then RESOLVED=$m; return 0; fi
  done
  if [ $any -eq 1 ]; then return 1; fi
  return 2
}

resolve_uninstall_manager() { # <id> -> 0 installed (RESOLVED), 1 absent, 2 no manager
  # -Manager wins; else the first manager in the fixed probe order
  # (apt, apk, dnf, pacman, flatpak, snap, nix, pkg, brew) that has <id> INSTALLED
  local pid=$1 m any=0
  if [ -n "$MANAGER_ARG" ]; then
    if ! manager_available "$MANAGER_ARG"; then
      log "manager '$MANAGER_ARG' requested but not installed"
      return 2
    fi
    RESOLVED="$MANAGER_ARG"
    if is_installed "$RESOLVED" "$pid"; then return 0; fi
    return 1
  fi
  for m in apt apk dnf pacman flatpak snap nix pkg brew; do
    manager_available "$m" || continue
    any=1
    if is_installed "$m" "$pid"; then RESOLVED=$m; return 0; fi
  done
  if [ $any -eq 1 ]; then return 1; fi
  return 2
}

# -------------------------------------------------------------------- apk
apk_split_nv() { # "musl-1.2.4-r1" -> "name<TAB>version"
  printf '%s\n' "$1" | awk '{
    if (match($0, /-[0-9]/)) { print substr($0, 1, RSTART - 1) "\t" substr($0, RSTART + 1) }
    else { print $0 "\t" }
  }'
}

apk_index_present() {
  local candidate
  for candidate in /var/cache/apk/APKINDEX.tar.gz /etc/apk/cache/APKINDEX.tar.gz \
                   /var/cache/apk/APKINDEX.*.tar.gz; do
    [ -e "$candidate" ] && return 0
  done
  return 1
}

apk_pending() { # prints "name<TAB>newer-version" for pending apk upgrades
  # 'apk version -l <' compares the installed set against the local index and
  # never touches the network or the package cache.  rc 1 = unusable.
  local out rc
  command -v apk >/dev/null 2>&1 || return 1
  out=$(tmo "$PROBE_TIMEOUT" apk version -l '<'); rc=$?
  [ $rc -eq 0 ] || return 1
  printf '%s\n' "$out" | awk '
    /^[ \t]*(Installed|Available):/ { next }
    /^WARNING/ { next }
    {
      line = $0
      i = index(line, "<")
      if (i == 0) next
      left = substr(line, 1, i - 1)
      right = substr(line, i + 1)
      gsub(/^[ \t]+/, "", left); gsub(/[ \t]+$/, "", left)
      gsub(/^[ \t]+/, "", right); gsub(/[ \t]+$/, "", right)
      if (left == "" || right == "") next
      n = split(left, lparts, /[ \t]+/)
      key = lparts[n]
      m = split(right, rparts, /[ \t]+/)
      ver = rparts[1]
      if (key !~ /^[A-Za-z0-9._+:~@-]+$/) next
      if (ver !~ /^[A-Za-z0-9._+:~@-]+$/) next
      if (match(key, /-[0-9]/)) name = substr(key, 1, RSTART - 1); else name = key
      if (name == "" || name ~ /[^A-Za-z0-9._+:~@-]/) next
      print name "\t" ver
    }'
  return 0
}

# ------------------------------------------------------------ version helpers
ver_of() { # extract "Version" field from info output
  printf '%s\n' "$1" | awk -F':' '/Version[ \t]*:/ { v = $2; gsub(/^[ \t]+/, "", v); gsub(/[ \t]+$/, "", v); print v; exit }'
}

is_installed() { # is_installed <manager> <id>: 0 installed, 1 not installed
  # pre-check for Uninstall/Reinstall - same probes as installed_version,
  # except flatpak where the spec'd check is `flatpak list` (covers system
  # AND user installations)
  local m=$1 pid=$2 out
  case "$m" in
    flatpak)
      out=$(tmo 60 flatpak list)
      if [ -n "$out" ]; then
        # match the id in any whitespace/tab-separated column
        if printf '%s\n' "$out" | awk -v id="$pid" '{ for (i = 1; i <= NF; i++) if ($i == id) { found = 1; exit } } END { exit found ? 0 : 1 }'; then
          return 0
        fi
        return 1
      fi
      # unreadable list output: fall back to flatpak info
      tmo 60 flatpak info "$pid" >/dev/null 2>&1
      return $?
      ;;
    *)
      installed_version "$m" "$pid" >/dev/null 2>&1
      return $?
      ;;
  esac
}

installed_version() { # installed_version <manager> <id>: prints version, rc 1 if absent
  local m=$1 pid=$2 out
  case "$m" in
    apt)
      command -v dpkg-query >/dev/null 2>&1 || return 1
      out=$(tmo 60 dpkg-query -W -f='${Version}' "$pid") || return 1
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    apk)
      out=$(tmo 60 apk info -v "$pid") || return 1
      out=$(printf '%s\n' "$out" | grep -v '^WARNING' | head -n 1)
      out=${out%% *}
      [ -n "$out" ] || return 1
      out=$(apk_split_nv "$out")
      out=${out#*$'\t'}
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    pacman)
      out=$(tmo 60 pacman -Qi "$pid") || return 1
      out=$(ver_of "$out")
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    flatpak)
      out=$(tmo 60 flatpak info "$pid") || return 1
      out=$(ver_of "$out")
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    snap)
      out=$(tmo 60 snap list "$pid") || return 1
      out=$(printf '%s\n' "$out" | awk 'NR == 2 { print $2 }')
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    dnf)
      command -v rpm >/dev/null 2>&1 || return 1
      out=$(tmo 60 rpm -q --qf '%{VERSION}-%{RELEASE}\n' "$pid") || return 1
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    nix)
      out=$(nix_installed_versions 2>/dev/null) || return 1
      out=$(printf '%s\n' "$out" | awk -v id="$pid" -F'\t' '$1 == id { print $2; exit }')
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    pkg)
      out=$(tmo 60 pkg query '%v' "$pid") || return 1
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    brew)
      BREW_IS_CASK=0
      out=$(brew_exec 60 list --versions "$pid")
      out=$(printf '%s\n' "$out" | awk -v id="$pid" '$1 == id {print $2; exit}')
      if [ -z "$out" ]; then
        out=$(brew_exec 60 list --cask --versions "$pid")
        out=$(printf '%s\n' "$out" | awk -v id="$pid" '$1 == id {print $2; exit}')
        [ -n "$out" ] && BREW_IS_CASK=1
      fi
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    *) return 1 ;;
  esac
}

available_version() { # available_version <manager> <id>: prints version, rc 1 if unknown
  local m=$1 pid=$2 out
  case "$m" in
    apt)
      command -v apt-cache >/dev/null 2>&1 || return 1
      out=$(tmo 60 apt-cache policy "$pid") || return 1
      out=$(printf '%s\n' "$out" | awk '/Candidate:/ { print $2; exit }')
      [ -n "$out" ] || return 1
      [ "$out" = "(none)" ] && return 1
      printf '%s\n' "$out"
      ;;
    apk)
      out=$(apk_pending 2>/dev/null) || return 1
      out=$(printf '%s\n' "$out" | awk -v id="$pid" -F'\t' '$1 == id { print $2; exit }')
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    pacman)
      out=$(tmo 60 pacman -Si "$pid") || return 1
      out=$(ver_of "$out")
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    flatpak)
      out=$(flatpak_remote_info "$pid") || return 1
      out=$(ver_of "$out")
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    snap)
      return 1   # snap exposes no candidate version
      ;;
    brew)
      return 1   # brew exposes no candidate version (outdated needs the
      ;;         # installed version - is_pending covers it)
    dnf)
      out=$(tmo 60 dnf info "$pid") || return 1
      out=$(ver_of "$out")
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    nix)
      # only a dry run can tell which version nix would realise
      out=$(nix_pending 2>/dev/null) || return 1
      out=$(printf '%s\n' "$out" | awk -v id="$pid" -F'\t' '$1 == id { print $2; exit }')
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    pkg)
      out=$(tmo 60 pkg rquery '%v' "$pid") || return 1
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    *) return 1 ;;
  esac
}

# Compare numeric dotted release segments, printing 1 (a>b), 0 (equal), or
# -1 (a<b).  Missing segments are zero and leading zeroes are ignored.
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

version_ge() { # version_ge <manager> <a> <b>: 0 if a >= b
  local m=$1 a=$2 b=$3
  case "$m" in
    apt)
      if command -v dpkg >/dev/null 2>&1; then
        tmo 60 dpkg --compare-versions "$a" ge "$b"
      else
        [ "$a" = "$b" ]
      fi
      ;;
    pacman)
      if command -v vercmp >/dev/null 2>&1; then
        [ "$(tmo 60 vercmp "$a" "$b" 2>/dev/null)" -ge 0 ]
      else
        [ "$a" = "$b" ]
      fi
      ;;
    brew)
      brew_version_ge "$a" "$b"
      ;;
    nix)
      # nix-env ships a version comparator; without it fall back to equality
      find_nix >/dev/null 2>&1 || return 1
      if [ -n "$NIX_ENV_BIN" ]; then
        nix_env_call 60 --compare-versions ge "$a" "$b"
      else
        [ "$a" = "$b" ]
      fi
      ;;
    *)
      [ "$a" = "$b" ]
      ;;
  esac
}

is_pending() { # is_pending <manager> <id>: 0 pending, 1 not pending, 2 unknown
  local m=$1 pid=$2 out rc list="" tmp="" known=1 inst cand
  case "$m" in
    apt)
      command -v dpkg >/dev/null 2>&1 || return 2
      inst=$(installed_version apt "$pid") || return 2
      cand=$(available_version apt "$pid") || return 1
      if tmo 60 dpkg --compare-versions "$inst" lt "$cand" 2>/dev/null; then
        return 0
      fi
      return 1
      ;;
    apk)
      out=$(apk_pending 2>/dev/null) || return 2
      if printf '%s\n' "$out" | awk -v id="$pid" -F'\t' '$1 == id { found = 1; exit } END { exit found ? 0 : 1 }'; then
        return 0
      fi
      return 1
      ;;
    pacman)
      if command -v checkupdates >/dev/null 2>&1; then
        out=$(tmo 120 checkupdates); rc=$?
        case $rc in
          0)
            tmp=$(printf '%s\n' "$out" | awk 'NF { print $1 }')
            [ -n "$tmp" ] && list="$list$tmp"$'\n'
            known=0
            ;;
          2) known=0 ;;
          *) return 2 ;;
        esac
      fi
      if command -v yay >/dev/null 2>&1 && [ -n "${OCS_PKGMGR_BUILD_USER:-}" ]; then
        out=$(aur_call -Qua); rc=$?
        [ $rc -eq 0 ] || return 2
        tmp=$(printf '%s\n' "$out" | awk 'NF { print $1 }')
        [ -n "$tmp" ] && list="$list$tmp"$'\n'
        known=0
      fi
      [ $known -eq 1 ] && return 2
      [ -n "$list" ] || return 1
      printf '%s' "$list" | grep -qx "$pid" && return 0
      return 1
      ;;
    flatpak)
      # check-only invocation (like the collector); --dry-run was removed
      # in flatpak 1.16+.  -y auto-answers the "Proceed?" prompt so the
      # check can never block (--no-deploy keeps the confirm harmless);
      # stdin is /dev/null for the same reason.
      out=$(tmo 120 flatpak update --app --no-deploy --no-pull -y </dev/null); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk '{ for (i = 1; i < NF; i++) if ($i ~ /^[0-9]+\.\)$/) { print $(i+1); break } }' | grep -qx "$pid"; then
        return 0
      fi
      return 1
      ;;
    snap)
      out=$(tmo 120 snap refresh --list); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk '$1 != "Name" && NF >= 2 { print $1 }' | grep -qx "$pid"; then
        return 0
      fi
      return 1
      ;;
    dnf)
      out=$(tmo 120 dnf -q check-update); rc=$?
      case $rc in
        100)
          if printf '%s\n' "$out" | awk 'NF >= 2 { n = $1; sub(/\.[^.]*$/, "", n); print n }' | grep -qx "$pid"; then
            return 0
          fi
          return 1
          ;;
        0) return 1 ;;
        *) return 2 ;;
      esac
      ;;
    pkg)
      out=$(tmo 120 pkg upgrade -n); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk -F': ' '/ -> / { n = $1; gsub(/^[ \t]+/, "", n); print n }' | grep -qx "$pid"; then
        return 0
      fi
      return 1
      ;;
    nix)
      out=$(nix_pending 2>/dev/null)
      rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk -v id="$pid" -F'\t' '$1 == id { found = 1; exit } END { exit found ? 0 : 1 }'; then
        return 0
      fi
      return 1
      ;;
    brew)
      out=$(brew_exec 120 outdated --verbose --greedy "$pid"); rc=$?
      case $rc in 0|1) ;; *) return 2 ;; esac
      if printf '%s\n' "$out" | awk -v id="$pid" '$1 == id { found = 1; exit } END { exit found ? 0 : 1 }'; then
        return 0
      fi
      return 1
      ;;
    *) return 2 ;;
  esac
}

has_pending_updates() { # <manager>: 0 pending, 1 none, 2 unknown
  local m=$1 out rc known=1
  case "$m" in
    apt)
      out=$(tmo 120 apt list --upgradable); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | grep -v '^Listing' | grep -q '[^[:space:]]'; then
        return 0
      fi
      return 1
      ;;
    apk)
      out=$(apk_pending 2>/dev/null); rc=$?
      [ $rc -eq 0 ] || return 2
      printf '%s\n' "$out" | grep -q . && return 0
      return 1
      ;;
    pacman)
      if command -v checkupdates >/dev/null 2>&1; then
        out=$(tmo 120 checkupdates); rc=$?
        case $rc in
          0) case "$out" in *" -> "*) return 0 ;; esac; known=0 ;;
          2) known=0 ;;
          *) return 2 ;;
        esac
      fi
      if command -v yay >/dev/null 2>&1 && [ -n "${OCS_PKGMGR_BUILD_USER:-}" ]; then
        out=$(aur_call -Qua); rc=$?
        [ $rc -eq 0 ] || return 2
        case "$out" in *" -> "*) return 0 ;; esac
        known=0
      fi
      [ $known -eq 1 ] && return 2
      return 1
      ;;
    flatpak)
      # check-only invocation (like the collector); --dry-run was removed
      # in flatpak 1.16+.  -y auto-answers the "Proceed?" prompt so the
      # check can never block (--no-deploy keeps the confirm harmless);
      # stdin is /dev/null for the same reason.
      out=$(tmo 120 flatpak update --app --no-deploy --no-pull -y </dev/null); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk '{ for (i = 1; i < NF; i++) if ($i ~ /^[0-9]+\.\)$/) { found = 1; exit } } END { exit found ? 0 : 1 }'; then
        return 0
      fi
      return 1
      ;;
    snap)
      out=$(tmo 120 snap refresh --list); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk '$1 != "Name" && NF >= 2 { found = 1; exit } END { exit found ? 0 : 1 }'; then
        return 0
      fi
      return 1
      ;;
    dnf)
      out=$(tmo 120 dnf -q check-update); rc=$?
      [ $rc -eq 100 ] && return 0
      [ $rc -eq 0 ] && return 1
      return 2
      ;;
    pkg)
      out=$(tmo 120 pkg upgrade -n); rc=$?
      [ $rc -eq 0 ] || return 2
      case "$out" in *" -> "*) return 0 ;; esac
      return 1
      ;;
    nix)
      out=$(nix_pending 2>/dev/null); rc=$?
      case $rc in
        0) printf '%s\n' "$out" | grep -q . && return 0; return 1 ;;
        2) return 2 ;;
        *) return 2 ;;
      esac
      ;;
    brew)
      out=$(brew_exec 120 outdated --greedy); rc=$?
      case $rc in 0|1) ;; *) return 2 ;; esac
      if printf '%s\n' "$out" | grep -q '[^[:space:]]'; then
        return 0
      fi
      return 1
      ;;
    *) return 2 ;;
  esac
}

already_satisfied() { # installed at >= available version?
  local inst pend cand
  inst=$(installed_version "$RESOLVED" "$PACKAGE_ID") || return 1
  [ -n "$inst" ] || return 1
  is_pending "$RESOLVED" "$PACKAGE_ID"
  pend=$?
  [ $pend -eq 0 ] && return 1   # an upgrade is pending
  [ $pend -eq 1 ] && return 0   # definitely no pending upgrade
  # unknown - fall back to comparing installed vs available version
  cand=$(available_version "$RESOLVED" "$PACKAGE_ID") || return 1
  if version_ge "$RESOLVED" "$inst" "$cand"; then return 0; fi
  return 1
}

# ----------------------------------------------------------------- operations
stop_services() {
  [ -n "$STOP_SERVICES" ] || return 0
  if ! command -v systemctl >/dev/null 2>&1; then
    log "StopServices: systemctl not found - cannot verify requested stopped state"
    return 1
  fi
  local svc waited out rc final_rc kill_rc failed=0 old_ifs="$IFS"
  # Do not use printf | while: that loop runs in a subshell and its failure
  # status is lost.  This loop remains in the current shell.
  IFS=','
  for svc in $STOP_SERVICES; do
    IFS="$old_ifs"
    svc=$(printf '%s' "$svc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [ -n "$svc" ] || { IFS=','; continue; }
    log "StopServices: stopping '$svc'"
    out=$(tmo 30 systemctl stop "$svc"); rc=$?
    log "systemctl stop $svc -> exit $rc (subsequent state verification is authoritative)"
    waited=0
    while [ $waited -lt 30 ]; do
      tmo 10 systemctl is-active --quiet "$svc" >/dev/null 2>&1
      final_rc=$?
      case "$final_rc" in
        0) sleep 1; waited=$((waited + 1)) ;;
        *) break ;;
      esac
    done
    # Keep the traditional kill attempt for stuck services, but never treat
    # it as proof that the service stopped.
    tmo 10 systemctl kill "$svc" >/dev/null 2>&1; kill_rc=$?
    log "systemctl kill $svc -> exit $kill_rc"
    tmo 10 systemctl is-active --quiet "$svc" >/dev/null 2>&1
    final_rc=$?
    case "$final_rc" in
      0)
        log "StopServices: service '$svc' is still active after stop/kill"
        failed=1
        ;;
      3|4)
        # 3 = inactive, 4 = no such service.  A nonexistent/already stopped
        # service is idempotent, but an active one above is always an error.
        log "StopServices: service '$svc' verified stopped (waited ${waited}s)"
        ;;
      *)
        log "StopServices: cannot verify service '$svc' state (is-active exit $final_rc)"
        failed=1
        ;;
    esac
    IFS=','
  done
  IFS="$old_ifs"
  return "$failed"
}

require_stopped_services() {
  local rc
  stop_services
  rc=$?
  if [ $rc -ne 0 ]; then
    finish_failure "$rc" 1
  fi
}

aur_install() { # retry a failed pacman install via yay (NEVER as root)
  if [ -z "${OCS_PKGMGR_BUILD_USER:-}" ]; then
    log "FAILURE: AUR package '$PACKAGE_ID' but no build user configured (set OCS_PKGMGR_BUILD_USER)"
    return 1
  fi
  if ! command -v yay >/dev/null 2>&1; then
    log "FAILURE: AUR package '$PACKAGE_ID' but yay is not installed"
    return 1
  fi
  if [ "$(id -u)" -eq 0 ]; then
    if ! command -v runuser >/dev/null 2>&1; then
      log "FAILURE: runuser not found - cannot run yay as build user"
      return 1
    fi
    op runuser -u "$OCS_PKGMGR_BUILD_USER" -- yay -S --noconfirm --needed "$PACKAGE_ID"
  else
    op yay -S --noconfirm --needed "$PACKAGE_ID"
  fi
  return $?
}

run_operation() { # Install / Upgrade of PACKAGE_ID with RESOLVED manager
  local rc=0
  case "$RESOLVED" in
    apt)
      if [ "$MODE_LC" = "install" ]; then
        DEBIAN_FRONTEND=noninteractive op apt-get -y install "$PACKAGE_ID" "${APT_DPKG_OPTS[@]}"
      else
        DEBIAN_FRONTEND=noninteractive op apt-get install -y --only-upgrade "$PACKAGE_ID" "${APT_DPKG_OPTS[@]}"
      fi
      rc=$?   # apt-get exit 100 = failure, like any non-zero exit
      ;;
    apk)
      if [ "$MODE_LC" = "install" ]; then
        op apk add --no-interactive --no-progress "$PACKAGE_ID"
      else
        # 'apk add --upgrade' installs the repository version when it is newer
        op apk add --upgrade --no-interactive --no-progress "$PACKAGE_ID"
      fi
      rc=$?
      ;;
    pacman)
      op pacman -S --noconfirm --needed "$PACKAGE_ID"
      rc=$?
      if [ $rc -ne 0 ] && printf '%s\n' "$OP_OUT" | grep -qi 'target not found'; then
        aur_install
        rc=$?
      fi
      ;;
    flatpak)
      if [ "$MODE_LC" = "install" ]; then
        op flatpak install -y --noninteractive "$PACKAGE_ID"
      else
        op flatpak update -y --noninteractive "$PACKAGE_ID"
      fi
      rc=$?
      ;;
    snap)
      if [ "$MODE_LC" = "install" ]; then
        op snap install "$PACKAGE_ID"
      else
        op snap refresh "$PACKAGE_ID"
      fi
      rc=$?
      ;;
    dnf)
      if [ "$MODE_LC" = "install" ]; then
        op dnf -y install "$PACKAGE_ID"
      else
        op dnf -y upgrade "$PACKAGE_ID"
      fi
      rc=$?
      ;;
    nix)
      if [ "$MODE_LC" = "install" ]; then
        if [ -n "$NIX_BIN" ]; then
          nix_op profile install "nixpkgs#$PACKAGE_ID"
          rc=$?
        else
          rc=1
        fi
        if [ "$rc" -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
          log "nix: flakes install failed (exit $rc) - retrying with the classic CLI (nix-env -iA)"
          nix_env_op -iA "nixpkgs.$PACKAGE_ID"
          rc=$?
        fi
      else
        if [ -n "$NIX_BIN" ]; then
          nix_op profile upgrade "$PACKAGE_ID"
          rc=$?
        else
          rc=1
        fi
        if [ "$rc" -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
          log "nix: flakes upgrade failed (exit $rc) - retrying with the classic CLI (nix-env -u)"
          nix_env_op -u "$PACKAGE_ID"
          rc=$?
        fi
      fi
      ;;
    pkg)
      # pkg upgrade takes no package argument; `pkg install` upgrades in place
      op pkg install -y "$PACKAGE_ID"
      rc=$?
      ;;
    brew)
      if [ "$MODE_LC" = "install" ]; then
        brew_op install "$PACKAGE_ID"
        rc=$?
        if [ $rc -ne 0 ] && printf '%s\n' "$OP_OUT" | grep -qi 'no available formula'; then
          log "brew: formula install failed with 'No available formula' - retrying as cask"
          brew_op install --cask "$PACKAGE_ID"
          rc=$?
        fi
      elif [ "$BREW_IS_CASK" -eq 1 ]; then
        brew_op upgrade --cask "$PACKAGE_ID"
        rc=$?
      else
        brew_op upgrade "$PACKAGE_ID"
        rc=$?
        if [ $rc -ne 0 ] && printf '%s\n' "$OP_OUT" | grep -qi 'no available formula'; then
          log "brew: formula upgrade failed with 'No available formula' - retrying as cask"
          brew_op upgrade --cask "$PACKAGE_ID"
          rc=$?
        fi
      fi
      ;;
  esac
  return $rc
}

# --------------------------------------------------- UpgradeAll blacklist ----
# The staged policy file lists package identifiers which must never be
# upgraded (settings "UpgradeAll blacklist").  Enforcement uses the provider's
# own exclusion mechanism for the duration of this action; everything this run
# locked is released again on exit, including on failure.
BLACKLIST=()
LOCKED=()             # "<manager>|<id>" locks created by this run
PACMAN_IGNORE_ARGS=() # pacman has no lock: --ignore travels on the command
# nix has no lock either: the upgrade names every package that MAY move, so
# the blacklisted ones are simply not named.  NIX_NOTHING=1 means the list is
# empty because everything is blacklisted.
NIX_UPGRADE_IDS=() NIX_NOTHING=0
# apk has no per-run exclusion flag either: UpgradeAll names the upgradable
# packages that are NOT blacklisted, so a blacklisted package never moves.
APK_UPGRADE_IDS=() APK_NOTHING=0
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
  local content line
  content=$(cat "$UPGRADE_POLICY_FILE" 2>/dev/null) || {
    POLICY_ERROR="policy file is unreadable: $UPGRADE_POLICY_FILE"
    return 1
  }
  if [ "${#content}" -gt 65536 ]; then
    POLICY_ERROR="policy file is larger than 64 KiB"
    return 1
  fi
  while IFS= read -r line; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    BLACKLIST+=("$line")
  done <<<"$content"
  log "policy: ${#BLACKLIST[@]} blacklisted package id(s) from $UPGRADE_POLICY_FILE"
  return 0
}

blacklist_empty() { [ "${#BLACKLIST[@]}" -eq 0 ]; }

policy_ids_for() { # policy_ids_for <manager>: ids this provider actually has
  local m=$1 id
  for id in ${BLACKLIST[@]+"${BLACKLIST[@]}"}; do
    if is_installed "$m" "$id" >/dev/null 2>&1; then
      printf '%s\n' "$id"
    fi
  done
}

lock_add() { LOCKED+=("$1|$2"); }

list_has() { # list_has <id> <multiline list>
  local want=$1
  printf '%s\n' "$2" | awk -v id="$want" '
    { line = $0; gsub(/^[ \t]+|[ \t]+$/, "", line) }
    line == id { found = 1; exit }
    END { exit found ? 0 : 1 }'
}

apply_exclusions() { # apply_exclusions <manager>: 0 protected, 1 refuse upgrade
  local m=$1 id pre
  blacklist_empty && return 0
  case "$m" in
    apt)
      pre=$(tmo 60 apt-mark showhold 2>/dev/null)
      for id in $(policy_ids_for apt); do
        if list_has "$id" "$pre"; then
          log "blacklist: apt package $id is already held - leaving that hold in place"
          continue
        fi
        if ! tmo 120 apt-mark hold "$id" >/dev/null 2>&1; then
          log "blacklist: apt-mark hold $id failed - refusing the apt upgrade"
          return 1
        fi
        log "blacklist: apt-mark hold $id (released after this action)"
        lock_add apt "$id"
      done
      ;;
    pacman)
      # pacman keeps no lock file; --ignore on the upgrade line is the
      # provider's documented exclusion and leaves no trace behind.
      local ignore=""
      for id in $(policy_ids_for pacman); do
        if [ -n "$ignore" ]; then ignore="$ignore,$id"; else ignore=$id; fi
      done
      if [ -n "$ignore" ]; then
        PACMAN_IGNORE_ARGS=(--ignore "$ignore")
        log "blacklist: pacman --ignore $ignore"
      fi
      ;;
    flatpak)
      pre=$(tmo 60 flatpak mask 2>/dev/null)
      for id in $(policy_ids_for flatpak); do
        if list_has "$id" "$pre"; then
          log "blacklist: flatpak $id is already masked - leaving that mask in place"
          continue
        fi
        if ! tmo 120 flatpak mask "$id" >/dev/null 2>&1; then
          log "blacklist: flatpak mask $id failed - refusing the flatpak update"
          return 1
        fi
        log "blacklist: flatpak mask $id (unmasked after this action)"
        lock_add flatpak "$id"
      done
      ;;
    snap)
      for id in $(policy_ids_for snap); do
        if ! tmo 120 snap refresh --hold="$id" >/dev/null 2>&1; then
          log "blacklist: snap hold for $id is unsupported on this snapd - refusing the snap refresh"
          return 1
        fi
        log "blacklist: snap refresh --hold=$id (released after this action)"
        lock_add snap "$id"
      done
      ;;
    dnf)
      if ! tmo 60 dnf -q versionlock list >/dev/null 2>&1; then
        if [ -n "$(policy_ids_for dnf)" ]; then
          log "blacklist: the dnf versionlock plugin is missing - refusing the dnf upgrade"
          return 1
        fi
        return 0
      fi
      pre=$(tmo 60 dnf -q versionlock list 2>/dev/null)
      for id in $(policy_ids_for dnf); do
        if printf '%s\n' "$pre" | grep -q -- "$id"; then
          log "blacklist: dnf $id is already versionlocked - leaving that lock in place"
          continue
        fi
        if ! tmo 120 dnf -q versionlock add "$id" >/dev/null 2>&1; then
          log "blacklist: dnf versionlock add $id failed - refusing the dnf upgrade"
          return 1
        fi
        log "blacklist: dnf versionlock add $id (released after this action)"
        lock_add dnf "$id"
      done
      ;;
    nix)
      # nix applies no machine-visible lock, so instead of "upgrade all and
      # hope", UpgradeAll is narrowed to the installed packages that are NOT
      # blacklisted.  A blacklisted package is therefore never named and can
      # never move.  When the installed set cannot be read the run fails
      # closed rather than upgrading something it cannot protect.
      NIX_UPGRADE_IDS=()
      NIX_NOTHING=0
      local nix_installed nix_keep="" nix_id
      nix_installed=$(nix_installed_names) || {
        log "blacklist: cannot enumerate the installed nix packages - refusing the nix upgrade"
        return 1
      }
      [ -n "$nix_installed" ] || {
        log "blacklist: nix reports no installed package - nothing to protect"
        return 0
      }
      for nix_id in $nix_installed; do
        if list_has "$nix_id" "$(printf '%s\n' ${BLACKLIST[@]+"${BLACKLIST[@]}"})"; then
          log "blacklist: nix keeps $nix_id out of this upgrade (only the remaining packages are named)"
          continue
        fi
        nix_keep="$nix_keep $nix_id"
      done
      if [ -z "$nix_keep" ]; then
        NIX_NOTHING=1
        log "blacklist: every installed nix package is blacklisted - nothing will be upgraded"
        return 0
      fi
      # shellcheck disable=SC2206
      NIX_UPGRADE_IDS=($nix_keep)
      log "blacklist: nix upgrades ${#NIX_UPGRADE_IDS[@]} package(s) explicitly:$nix_keep"
      ;;
    apk)
      # apk offers no "ignore" switch, so UpgradeAll is narrowed to the
      # upgradable packages that are not blacklisted.  When the upgradable set
      # cannot be read the run fails closed.
      APK_UPGRADE_IDS=()
      APK_NOTHING=0
      local apk_pending_list apk_keep="" apk_id
      apk_pending_list=$(apk_pending) || {
        log "blacklist: cannot read the upgradable apk packages - refusing the apk upgrade"
        return 1
      }
      for apk_id in $(printf '%s\n' "$apk_pending_list" | awk -F'\t' 'NF { print $1 }'); do
        if list_has "$apk_id" "$(printf '%s\n' ${BLACKLIST[@]+"${BLACKLIST[@]}"})"; then
          log "blacklist: apk keeps $apk_id out of this upgrade (only the remaining packages are named)"
          continue
        fi
        apk_keep="$apk_keep $apk_id"
      done
      if [ -z "$apk_keep" ]; then
        APK_NOTHING=1
        log "blacklist: no upgradable apk package is left after the blacklist"
        return 0
      fi
      # shellcheck disable=SC2206
      APK_UPGRADE_IDS=($apk_keep)
      log "blacklist: apk upgrades ${#APK_UPGRADE_IDS[@]} package(s) explicitly:$apk_keep"
      ;;
    pkg)
      for id in $(policy_ids_for pkg); do
        log "blacklist: FreeBSD pkg offers no per-package exclusion; $id cannot be protected - refusing the pkg upgrade"
        return 1
      done
      ;;
    brew)
      pre=$(brew_op list --pinned 2>/dev/null || true)
      local casks
      casks=$(brew_op list --cask 2>/dev/null || true)
      for id in $(policy_ids_for brew); do
        if list_has "$id" "$casks"; then
          log "blacklist: brew cask $id cannot be pinned - refusing the brew upgrade"
          return 1
        fi
        if list_has "$id" "$pre"; then
          log "blacklist: brew formula $id is already pinned - leaving that pin in place"
          continue
        fi
        if ! brew_op pin "$id" >/dev/null 2>&1; then
          log "blacklist: brew pin $id failed - refusing the brew upgrade"
          return 1
        fi
        log "blacklist: brew pin $id (unpinned after this action)"
        lock_add brew "$id"
      done
      ;;
  esac
  return 0
}

release_exclusions() {
  local entry m id
  [ "${#LOCKED[@]}" -gt 0 ] || return 0
  for entry in "${LOCKED[@]}"; do
    m=${entry%%|*}
    id=${entry#*|}
    case "$m" in
      apt) tmo 120 apt-mark unhold "$id" >/dev/null 2>&1 ;;
      flatpak) tmo 120 flatpak unmask "$id" >/dev/null 2>&1 ;;
      snap) tmo 120 snap refresh --unhold="$id" >/dev/null 2>&1 ;;
      dnf) tmo 120 dnf -q versionlock delete "$id" >/dev/null 2>&1 ;;
      brew) brew_op unpin "$id" >/dev/null 2>&1 ;;
    esac
    if [ $? -eq 0 ]; then
      log "blacklist: released the $m lock on $id"
    else
      log "blacklist: warning - could not release the $m lock on $id; remove it manually"
    fi
  done
  LOCKED=()
  PACMAN_IGNORE_ARGS=()
  NIX_UPGRADE_IDS=()
  NIX_NOTHING=0
  APK_UPGRADE_IDS=()
  APK_NOTHING=0
}

run_upgrade_all() { # UpgradeAll with RESOLVED manager
  local rc=0 rcu
  case "$RESOLVED" in
    apt)
      # held packages are naturally protected by apt - never force them
      DEBIAN_FRONTEND=noninteractive op apt-get -y --no-remove upgrade "${APT_DPKG_OPTS[@]}"
      rc=$?
      ;;
    apk)
      # --available upgrades only packages whose repository version is newer,
      # which is what an operator expects from "upgrade all".
      if [ ${#APK_UPGRADE_IDS[@]} -gt 0 ]; then
        op apk add --upgrade --no-interactive --no-progress "${APK_UPGRADE_IDS[@]}"
        rc=$?
      elif [ "${APK_NOTHING:-0}" -eq 1 ]; then
        log "apk: every upgradable package is blacklisted - nothing to upgrade"
        rc=0
      else
        op apk upgrade --available --no-interactive --no-progress
        rc=$?
      fi
      ;;
    pacman) op pacman -Syu --noconfirm "${PACMAN_IGNORE_ARGS[@]}"; rc=$? ;;
    flatpak) op flatpak update -y --noninteractive; rc=$? ;;
    snap) op snap refresh; rc=$? ;;
    dnf) op dnf -y upgrade; rc=$? ;;
    nix)
      # A blacklist turns UpgradeAll into an explicit list of the packages
      # that may move; nix applies no machine-visible lock, so nothing is
      # left behind (and nothing has to be released).
      if [ "${NIX_NOTHING:-0}" -eq 1 ]; then
        log "nix: every installed package is blacklisted - nothing to upgrade"
        return 0
      fi
      if [ ${#NIX_UPGRADE_IDS[@]} -gt 0 ]; then
        if [ -n "$NIX_BIN" ]; then
          nix_op profile upgrade "${NIX_UPGRADE_IDS[@]}"
          rc=$?
        else
          rc=1
        fi
        if [ "$rc" -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
          log "nix: flakes upgrade of the selected packages failed (exit $rc) - retrying with the classic CLI"
          nix_env_op -u "${NIX_UPGRADE_IDS[@]}"
          rc=$?
        fi
        return $rc
      fi
      if [ -n "$NIX_BIN" ]; then
        nix_op profile upgrade --all
        rc=$?
        if [ "$rc" -ne 0 ]; then
          log "nix: 'profile upgrade --all' failed (exit $rc) - retrying with the '.*' selector"
          nix_op profile upgrade '.*'
          rc=$?
        fi
      else
        rc=1
      fi
      if [ "$rc" -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
        log "nix: flakes upgrade failed (exit $rc) - retrying with the classic CLI (nix-env -u)"
        nix_env_op -u
        rc=$?
      fi
      ;;
    pkg) op pkg upgrade -y; rc=$? ;;
    brew)
      # brew update is guarded: a failure is NOT fatal
      brew_op update
      rcu=$?
      if [ $rcu -ne 0 ]; then
        log "brew update failed (exit $rcu) - non-fatal, continuing"
      fi
      brew_op upgrade --greedy
      rc=$?
      ;;
  esac
  return $rc
}

run_uninstall() { # Uninstall of PACKAGE_ID with RESOLVED manager
  local rc=0
  case "$RESOLVED" in
    apt)
      # remove but KEEP config files (no purge)
      DEBIAN_FRONTEND=noninteractive op apt-get remove -y "$PACKAGE_ID" "${APT_DPKG_OPTS[@]}"
      rc=$?
      ;;
    apk)
      op apk del --no-progress "$PACKAGE_ID"
      rc=$?
      ;;
    pacman)
      # -R only (no -Rns): installed dependencies are kept
      op pacman -R --noconfirm "$PACKAGE_ID"
      rc=$?
      ;;
    dnf)
      op dnf -y remove "$PACKAGE_ID"
      rc=$?
      ;;
    flatpak)
      op flatpak uninstall -y --system "$PACKAGE_ID"
      rc=$?
      if [ $rc -ne 0 ]; then
        log "flatpak system uninstall failed (exit $rc) - retrying as user install"
        op flatpak uninstall -y --user "$PACKAGE_ID"
        rc=$?
      fi
      ;;
    snap)
      op snap remove "$PACKAGE_ID"
      rc=$?
      ;;
    nix)
      if [ -n "$NIX_BIN" ]; then
        nix_op profile remove "$PACKAGE_ID"
        rc=$?
      else
        rc=1
      fi
      if [ "$rc" -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
        log "nix: flakes removal failed (exit $rc) - retrying with the classic CLI (nix-env -e)"
        nix_env_op -e "$PACKAGE_ID"
        rc=$?
      fi
      ;;
    pkg)
      op pkg delete -y "$PACKAGE_ID"
      rc=$?
      ;;
    brew)
      if [ "$BREW_IS_CASK" -eq 1 ]; then
        brew_op uninstall --cask "$PACKAGE_ID"
      else
        brew_op uninstall "$PACKAGE_ID"
      fi
      rc=$?
      if [ $rc -ne 0 ] && [ "$BREW_IS_CASK" -ne 1 ] \
        && printf '%s\n' "$OP_OUT" | grep -qi 'no available formula'; then
        log "brew: formula uninstall failed with 'No available formula' - retrying as cask"
        brew_op uninstall --cask "$PACKAGE_ID"
        rc=$?
      fi
      ;;
  esac
  return $rc
}

run_reinstall() { # Reinstall of PACKAGE_ID with RESOLVED manager
  local rc=0
  if [ "$REINSTALL_FRESH" -eq 1 ]; then
    # reinstall of a package that is not installed is a plain install
    # (MODE_LC is only used for the operation dispatch below; the final
    # summary keeps the original $MODE)
    log "package '$PACKAGE_ID' is not installed - reinstall runs as a plain install"
    MODE_LC=install
    run_operation
    return $?
  fi
  case "$RESOLVED" in
    apt)
      DEBIAN_FRONTEND=noninteractive op apt-get install -y --reinstall "$PACKAGE_ID" "${APT_DPKG_OPTS[@]}"
      rc=$?
      ;;
    apk)
      # apk has no reinstall verb: 'apk fix' re-installs the package files from
      # the repository, the closest equivalent (like snap's refresh).
      op apk fix "$PACKAGE_ID"
      rc=$?
      ;;
    pacman)
      op pacman -S --noconfirm "$PACKAGE_ID"
      rc=$?
      if [ $rc -ne 0 ] && printf '%s\n' "$OP_OUT" | grep -qi 'target not found'; then
        aur_install
        rc=$?
      fi
      ;;
    dnf)
      op dnf -y reinstall "$PACKAGE_ID"
      rc=$?
      ;;
    flatpak)
      op flatpak install -y --system --reinstall "$PACKAGE_ID"
      rc=$?
      if [ $rc -ne 0 ]; then
        log "flatpak system reinstall failed (exit $rc) - retrying as user install"
        op flatpak install -y --user --reinstall "$PACKAGE_ID"
        rc=$?
      fi
      ;;
    snap)
      # snap has no reinstall operation: refresh re-deploys the snap from
      # its current channel, which is the closest equivalent
      op snap refresh "$PACKAGE_ID"
      rc=$?
      ;;
    nix)
      # nix has no reinstall verb: an upgrade re-realises the package from
      # its flake/channel, which is the closest equivalent (like snap's
      # refresh).  A not-installed package already degraded to a plain
      # install above.
      log "nix: no reinstall verb - re-realising '$PACKAGE_ID' with an upgrade"
      if [ -n "$NIX_BIN" ]; then
        nix_op profile upgrade "$PACKAGE_ID"
        rc=$?
      else
        rc=1
      fi
      if [ "$rc" -ne 0 ] && [ -n "$NIX_ENV_BIN" ]; then
        log "nix: flakes upgrade failed (exit $rc) - retrying with the classic CLI (nix-env -u)"
        nix_env_op -u "$PACKAGE_ID"
        rc=$?
      fi
      ;;
    pkg)
      op pkg install -fy "$PACKAGE_ID"
      rc=$?
      ;;
    brew)
      if [ "$BREW_IS_CASK" -eq 1 ]; then
        brew_op reinstall --cask "$PACKAGE_ID"
      else
        brew_op reinstall "$PACKAGE_ID"
      fi
      rc=$?
      if [ $rc -ne 0 ] && [ "$BREW_IS_CASK" -ne 1 ] \
        && printf '%s\n' "$OP_OUT" | grep -qi 'no available formula'; then
        log "brew: formula reinstall failed with 'No available formula' - retrying as cask"
        brew_op reinstall --cask "$PACKAGE_ID"
        rc=$?
      fi
      ;;
  esac
  return $rc
}

REBOOT_MSG=""
reboot_needed() {
  if [ -e "$REBOOT_FILE" ]; then
    REBOOT_MSG="/var/run/reboot-required present"
    return 0
  fi
  # a kernel package upgrade requires a reboot; match the kernel package
  # family ("linux", "linux-lts", "linux-zen", "linux-hardened", ...) - but
  # NOT linux-firmware, which does not require a reboot.  Line-scoped: the
  # firmware line is filtered out only where it occurs.
  if [ "$RESOLVED" = "pacman" ] && printf '%s\n' "$OP_OUT" \
      | grep -E 'upgrading linux[a-z0-9._-]* [0-9]' | grep -qv 'linux-firmware'; then
    REBOOT_MSG="linux kernel package was in the upgraded set"
    return 0
  fi
  # brew output must STATE that a reboot is required - not merely mention
  # the word (e.g. release notes chatter)
  if [ "$RESOLVED" = "brew" ] && printf '%s\n' "$OP_OUT" | grep -Eiq '(reboot|restart) required|please reboot'; then
    REBOOT_MSG="brew output mentions a reboot"
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------- main

# The UpgradeAll blacklist only applies to UpgradeAll.  A policy file that
# cannot be read must fail closed: without it a blacklisted package could be
# upgraded.
if [ -n "$UPGRADE_POLICY_FILE" ]; then
  if [ "$MODE_LC" != "upgradeall" ]; then
    log "ignoring -UpgradePolicyFile for mode $MODE_LC (UpgradeAll only)"
  elif ! policy_load; then
    log "policy: $POLICY_ERROR"
    finish_failure 1 1
  fi
fi

if [ "$MODE_LC" = "upgradeall" ]; then
  UA_MANAGERS=()
  if [ -n "$MANAGER_ARG" ]; then
    UA_MANAGERS=("$MANAGER_ARG")
  else
    UA_MANAGERS=(apt apk dnf pacman flatpak snap nix pkg brew)
  fi
  UA_AVAILABLE=0
  UA_UNUSABLE=0
  UA_FAILED=0
  UA_FAIL_CODE=0
  UA_REBOOT=0
  UA_REBOOT_MSG=""
  UA_RUNNING=""
  UA_PENDING=()

  # Phase 1: inspect every selected provider before making any changes.
  for UA_M in "${UA_MANAGERS[@]}"; do
    if ! manager_available "$UA_M"; then
      if [ -n "$MANAGER_ARG" ]; then
        log "manager '$MANAGER_ARG' requested but not installed or usable"
        finish_failure 2 2
      fi
      # brew can be present but unusable as root.  Do not silently discard
      # that provider on a multi-manager machine; report it after the other
      # providers have had their chance.
      if [ "$UA_M" = "brew" ] && [ -n "$BREW_BIN" ]; then
        UA_UNUSABLE=1
        UA_FAILED=1
        [ "$UA_FAIL_CODE" -ne 0 ] || UA_FAIL_CODE=1
        log "brew is installed but unusable; continuing with other managers"
      else
        log "manager $UA_M is not available - skipping"
      fi
      continue
    fi
    UA_AVAILABLE=$((UA_AVAILABLE + 1))
    RESOLVED=$UA_M
    log "UpgradeAll: checking $UA_M for pending updates"
    has_pending_updates "$UA_M"
    UA_PEND=$?
    case "$UA_PEND" in
      1)
        log "UpgradeAll: $UA_M has no pending updates"
        ;;
      0)
        log "UpgradeAll: $UA_M has pending updates"
        UA_PENDING+=("$UA_M")
        ;;
      *)
        log "UpgradeAll: cannot determine pending updates for $UA_M - running its upgrade anyway"
        UA_PENDING+=("$UA_M")
        ;;
    esac
  done

  if [ "$UA_AVAILABLE" -eq 0 ]; then
    log "FAILURE: no supported package manager found"
    finish_failure 2 2
  fi
  if [ "${#UA_PENDING[@]}" -eq 0 ] && [ "$UA_FAILED" -eq 0 ]; then
    log "all available managers report no pending updates"
    printf 'ALREADY-UP-TO-DATE\n'
    exit 0
  fi
  if [ "${#UA_PENDING[@]}" -eq 0 ]; then
    finish_failure "$UA_FAIL_CODE" 1
  fi

  # Phase 2: one verified stop, then every applicable provider.  A failure
  # in one provider must not prevent the remaining providers from running.
  require_stopped_services
  for UA_M in "${UA_PENDING[@]}"; do
    RESOLVED=$UA_M
    log "UpgradeAll: running $UA_M"
    if ! apply_exclusions "$UA_M"; then
      UA_FAILED=1
      [ "$UA_FAIL_CODE" -ne 0 ] || UA_FAIL_CODE=1
      log "UpgradeAll: $UA_M skipped - blacklisted packages cannot be protected"
      continue
    fi
    run_upgrade_all
    UA_RC=$?
    release_exclusions
    if [ "$UA_RC" -ne 0 ]; then
      UA_FAILED=1
      [ "$UA_FAIL_CODE" -ne 0 ] || UA_FAIL_CODE=$UA_RC
      log "UpgradeAll: $UA_M failed (exit $UA_RC); aggregating and continuing"
    else
      if [ -n "$UA_RUNNING" ]; then UA_RUNNING="$UA_RUNNING,$UA_M"; else UA_RUNNING=$UA_M; fi
    fi
    if reboot_needed; then
      UA_REBOOT=1
      if [ -n "$UA_REBOOT_MSG" ]; then
        UA_REBOOT_MSG="$UA_REBOOT_MSG; $UA_M: $REBOOT_MSG"
      else
        UA_REBOOT_MSG="$UA_M: $REBOOT_MSG"
      fi
    fi
  done

  if [ "$UA_FAILED" -eq 1 ]; then
    [ "$UA_REBOOT" -eq 0 ] || log "UpgradeAll: reboot also required ($UA_REBOOT_MSG)"
    finish_failure "$UA_FAIL_CODE" 1
  fi
  if [ "$UA_REBOOT" -eq 1 ]; then
    log "UpgradeAll: success, reboot required ($UA_REBOOT_MSG)"
    invalidate_collector_cache "${MODE_LC} ${PACKAGE_ID:-UpgradeAll}"
    emit_result_summary "REBOOT-REQUIRED: $UA_REBOOT_MSG"
    exit 3010
  fi
  log "UpgradeAll: success for $UA_RUNNING"
  invalidate_collector_cache "${MODE_LC} ${PACKAGE_ID:-UpgradeAll}"
  printf 'SUCCESS: %s UpgradeAll completed\n' "$UA_RUNNING"
  exit 0
elif [ "$MODE_LC" = "uninstall" ]; then
  if [ -z "$PACKAGE_ID" ]; then
    log "FAILURE: -PackageId is required for mode $MODE"
    finish_failure 1 1
  fi
  resolve_uninstall_manager "$PACKAGE_ID"
  case $? in
    0) ;;
    1)
      log "package '$PACKAGE_ID' is not installed - nothing to remove"
      printf 'ALREADY-ABSENT: %s\n' "$PACKAGE_ID"
      exit 0
      ;;
    2)
      log "FAILURE: no supported package manager found"
      finish_failure 2 2
      ;;
  esac
  log "resolved manager: $RESOLVED"
  require_stopped_services
  run_uninstall
  rc=$?
  if [ $rc -ne 0 ]; then finish_failure "$rc" 1; fi
else
  if [ -z "$PACKAGE_ID" ]; then
    log "FAILURE: -PackageId is required for mode $MODE"
    finish_failure 1 1
  fi
  if [ "$MODE_LC" = "reinstall" ]; then
    # resolve via the manager that has it installed; not installed anywhere
    # -> reinstall degrades to a plain install (repo probe like Install)
    resolve_uninstall_manager "$PACKAGE_ID"
    case $? in
      0) ;;
      1)
        REINSTALL_FRESH=1
        resolve_install_manager "$PACKAGE_ID"
        case $? in
          0) ;;
          1)
            log "FAILURE: no package manager knows package '$PACKAGE_ID'"
            finish_failure 1 1
            ;;
          2)
            log "FAILURE: no supported package manager found"
            finish_failure 2 2
            ;;
        esac
        ;;
      2)
        log "FAILURE: no supported package manager found"
        finish_failure 2 2
        ;;
    esac
  else
    resolve_install_manager "$PACKAGE_ID"
    case $? in
      0) ;;
      1)
        log "FAILURE: no package manager knows package '$PACKAGE_ID'"
        finish_failure 1 1
        ;;
      2)
        log "FAILURE: no supported package manager found"
        finish_failure 2 2
        ;;
    esac
  fi
  log "resolved manager: $RESOLVED"
  # apt-get --only-upgrade can exit 0 while saying that an uninstalled
  # package was not upgraded.  Never turn that into a false SUCCESS.
  if [ "$MODE_LC" = "upgrade" ] && [ "$RESOLVED" = "apt" ]; then
    if ! installed_version apt "$PACKAGE_ID" >/dev/null 2>&1; then
      log "FAILURE: apt package '$PACKAGE_ID' is not installed (or its status is unreadable)"
      finish_failure 1 1
    fi
  fi
  if [ "$MODE_LC" != "reinstall" ] && already_satisfied; then
    log "$PACKAGE_ID is already installed at >= available version - nothing to do"
    printf 'ALREADY-SATISFIED: %s\n' "$PACKAGE_ID"
    exit 0
  fi
  require_stopped_services
  if [ "$MODE_LC" = "reinstall" ]; then
    run_reinstall
  else
    run_operation
  fi
  rc=$?
  if [ $rc -ne 0 ]; then finish_failure "$rc" 1; fi
fi

if reboot_needed; then
  log "success, reboot required ($REBOOT_MSG)"
  invalidate_collector_cache "${MODE_LC} ${PACKAGE_ID:-UpgradeAll}"
  emit_result_summary "REBOOT-REQUIRED: $REBOOT_MSG"
  exit 3010
fi

log "success"
invalidate_collector_cache "${MODE_LC} ${PACKAGE_ID:-UpgradeAll}"
if [ "$MODE_LC" = "upgradeall" ]; then
  printf 'SUCCESS: %s UpgradeAll completed\n' "$RESOLVED"
else
  printf 'SUCCESS: %s %s %s completed\n' "$RESOLVED" "$MODE" "$PACKAGE_ID"
fi
exit 0
