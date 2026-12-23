#!/bin/bash
# runner.sh - package action runner for the OCS pkgmgr extension (Linux).
#
# Invoked by the OCS Inventory v3 agent (as root) via EXEC with an absolute
# path. Usage:
#
#   runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall
#             [-PackageId <id>]
#             [-Manager <apt|pacman|flatpak|snap|dnf|pkg|brew>]
#             [-StopServices <svc1,svc2>] [-TimeoutSeconds 1800]
#             [-LogRetentionDays 30]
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
#   2     no supported package manager
#
# Manager resolution for Install/Upgrade: -Manager if given, else probe in the
# order apt, dnf, pacman, flatpak, snap, pkg, brew (apt-cache policy -> apt;
# dnf info; pacman -Si; flatpak remote-info flathub; snap info; pkg info;
# brew info). For UpgradeAll the first installed manager in the same order wins.
#
# Uninstall/Reinstall: -Manager if given, else the first manager (same probe
# order apt, dnf, pacman, flatpak, snap, pkg, brew) that has the package
# INSTALLED (dpkg-query / pacman -Qi / rpm -q / flatpak list / snap list /
# pkg query / brew list --versions). Uninstall of a package that is not
# installed under the resolved manager prints "ALREADY-ABSENT: <id>" and
# exits 0; Reinstall of a not-installed package degrades to a plain Install.
# Per-manager operations:
#   apt      Uninstall: apt-get remove -y <id> (config files are kept, no
#            purge); Reinstall: apt-get install -y --reinstall <id>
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

# ------------------------------------------------------------------ defaults
MODE=""
PACKAGE_ID=""
MANAGER_ARG=""
STOP_SERVICES=""
TIMEOUT_SECONDS=1800
RETENTION_DAYS=30
REBOOT_FILE="${PKG_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"

usage() {
  printf '%s\n' \
    'usage: runner.sh -Mode Install|Upgrade|UpgradeAll|Uninstall|Reinstall [-PackageId <id>]' \
    '                [-Manager <apt|pacman|flatpak|snap|dnf|pkg|brew>]' \
    '                [-StopServices <svc1,svc2>] [-TimeoutSeconds 1800]' \
    '                [-LogRetentionDays 30]' >&2
}

# ------------------------------------------------------------- argument parse
while [ $# -gt 0 ]; do
  key=$1
  shift
  val=""
  case "$key" in
    -Mode|-PackageId|-Manager|-StopServices|-TimeoutSeconds|-LogRetentionDays)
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
    -h|--help) usage; exit 0 ;;
    *) : ;;
  esac
done

case "$TIMEOUT_SECONDS" in ''|*[!0-9]*|0) TIMEOUT_SECONDS=1800 ;; esac
case "$RETENTION_DAYS" in ''|*[!0-9]*) RETENTION_DAYS=30 ;; esac
[ "$RETENTION_DAYS" -lt 1 ] && RETENTION_DAYS=1

# ------------------------------------------------------------------ logging
LOG_DIR="${PKG_LOG_DIR:-/var/lib/ocs-pkgmgr/logs}"
if ! mkdir -p "$LOG_DIR" 2>/dev/null; then
  LOG_DIR="/tmp"
fi
LOG_FILE="$LOG_DIR/pkgmgr-action-$(date +%Y%m%d-%H%M%S).log"

# stray stderr goes to the log, never to the agent
exec 2>>"$LOG_FILE"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE"; }

# purge action logs older than the retention window (only when the log
# directory is actually writable - the purge needs write access to delete)
if [ -w "$LOG_DIR" ]; then
  find "$LOG_DIR" -maxdepth 1 -type f -name 'pkgmgr-action-*.log' \
    -mtime +"$((RETENTION_DAYS - 1))" -delete 2>/dev/null
fi

log_tail() { tail -n 10 "$LOG_FILE" 2>/dev/null | tr '\n' ' ' | tr -s ' '; }

# finish_failure <label> <exit-code>: final FAILURE summary (with log tail)
finish_failure() {
  local label=$1 code=$2
  log "action failed (exit $label)"
  printf 'FAILURE exit=%s: %s\n' "$label" "$(log_tail)"
  exit "$code"
}

# run under timeout; stderr -> log, stdout to the caller
tmo() { # tmo <seconds> <command...>
  local secs=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" 2>>"$LOG_FILE"
  else
    "$@" 2>>"$LOG_FILE"
  fi
}

# run one package-manager operation; captures stdout AND stderr (errors like
# pacman's "target not found" must be parseable), logs one log line per
# package-manager output line
OP_RC=0 OP_OUT=""
op() {
  local out rc
  log "exec: $*"
  if command -v timeout >/dev/null 2>&1; then
    out=$(timeout "$TIMEOUT_SECONDS" "$@" 2>&1)
  else
    out=$("$@" 2>&1)
  fi
  rc=$?
  if [ -n "$out" ]; then printf '%s\n' "$out" >>"$LOG_FILE"; fi
  OP_RC=$rc
  OP_OUT=$out
  log "exit code: $rc"
  return $rc
}

# ---------------------------------------------------------------- validation
MODE_LC=$(printf '%s' "$MODE" | tr '[:upper:]' '[:lower:]')
case "$MODE_LC" in
  install|upgrade|upgradeall|uninstall|reinstall) ;;
  *)
    log "invalid or missing -Mode '$MODE'"
    finish_failure 1 1
    ;;
esac

case "$MANAGER_ARG" in
  ""|apt|dnf|pacman|flatpak|snap|pkg|brew) ;;
  *)
    log "invalid -Manager '$MANAGER_ARG' (apt|pacman|flatpak|snap|dnf|pkg|brew)"
    finish_failure 1 1
    ;;
esac

PROBE_TIMEOUT=$TIMEOUT_SECONDS
[ "$PROBE_TIMEOUT" -gt 120 ] && PROBE_TIMEOUT=120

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

manager_available() { # command -v on the manager's main binary
  case "$1" in
    apt) command -v apt-get >/dev/null 2>&1 ;;
    dnf) command -v dnf >/dev/null 2>&1 ;;
    pacman) command -v pacman >/dev/null 2>&1 ;;
    flatpak) command -v flatpak >/dev/null 2>&1 ;;
    snap) command -v snap >/dev/null 2>&1 ;;
    pkg) command -v pkg >/dev/null 2>&1 ;;
    brew) ensure_brew_ready ;;
    *) return 1 ;;
  esac
}

aur_call() { # run yay as the configured build user (NEVER as root)
  if [ "$(id -u)" -eq 0 ]; then
    if command -v runuser >/dev/null 2>&1; then
      tmo 120 runuser -u "$OCS_PKGMGR_BUILD_USER" -- yay "$@"
    else
      log "runuser not found - cannot run yay as build user"
      return 1
    fi
  else
    tmo 120 yay "$@"
  fi
}

probe_manager() { # probe_manager <manager> <id>: 0 if the manager knows <id>
  local m=$1 pid=$2 out rc=1
  case "$m" in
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
        # AUR packages are known to yay, not to pacman -Si
        out=$(aur_call -Ss "$pid"); rc=$?
      fi
      ;;
    flatpak)
      # `flatpak info` only knows INSTALLED apps, so Install could never
      # resolve; remote-info checks availability in the remote (same probe
      # as available_version below)
      out=$(tmo "$PROBE_TIMEOUT" flatpak remote-info flathub "$pid"); rc=$?
      ;;
    snap)
      out=$(tmo "$PROBE_TIMEOUT" snap info "$pid"); rc=$?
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
  for m in apt dnf pacman flatpak snap pkg brew; do
    manager_available "$m" || continue
    any=1
    if [ -n "$MANAGER_ARG" ] && [ "$m" != "$MANAGER_ARG" ]; then continue; fi
    if probe_manager "$m" "$pid"; then RESOLVED=$m; return 0; fi
  done
  if [ $any -eq 1 ]; then return 1; fi
  return 2
}

resolve_upgrade_all_manager() { # -> 0 resolved, 2 no manager
  local m
  if [ -n "$MANAGER_ARG" ]; then
    if manager_available "$MANAGER_ARG"; then RESOLVED="$MANAGER_ARG"; return 0; fi
    log "manager '$MANAGER_ARG' requested but not installed"
    return 2
  fi
  for m in apt dnf pacman flatpak snap pkg brew; do
    if manager_available "$m"; then RESOLVED=$m; return 0; fi
  done
  return 2
}

resolve_uninstall_manager() { # <id> -> 0 installed (RESOLVED), 1 absent, 2 no manager
  # -Manager wins; else the first manager in the fixed probe order
  # (apt, dnf, pacman, flatpak, snap, pkg, brew) that has <id> INSTALLED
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
  for m in apt dnf pacman flatpak snap pkg brew; do
    manager_available "$m" || continue
    any=1
    if is_installed "$m" "$pid"; then RESOLVED=$m; return 0; fi
  done
  if [ $any -eq 1 ]; then return 1; fi
  return 2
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
    pacman)
      out=$(tmo 60 pacman -Si "$pid") || return 1
      out=$(ver_of "$out")
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    flatpak)
      out=$(tmo 60 flatpak remote-info flathub "$pid") || return 1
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
    pkg)
      out=$(tmo 60 pkg rquery '%v' "$pid") || return 1
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    *) return 1 ;;
  esac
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
      # in flatpak 1.16+
      out=$(tmo 120 flatpak update --app --no-deploy --no-pull); rc=$?
      [ $rc -eq 0 ] || return 2
      if printf '%s\n' "$out" | awk '{ for (i = 1; i < NF; i++) if ($i ~ /^[0-9]+\.\)$/) { print $(i+1); exit } }' | grep -qx "$pid"; then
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
      # in flatpak 1.16+
      out=$(tmo 120 flatpak update --app --no-deploy --no-pull); rc=$?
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
    log "StopServices: systemctl not found - skipping"
    return 0
  fi
  local svc waited out rc
  printf '%s\n' "$STOP_SERVICES" | tr ',' '\n' | while IFS= read -r svc; do
    svc=$(printf '%s' "$svc" | tr -d ' ')
    [ -n "$svc" ] || continue
    log "StopServices: stopping '$svc'"
    out=$(tmo 30 systemctl stop "$svc"); rc=$?
    log "systemctl stop $svc -> exit $rc (a nonexistent service is never an error)"
    waited=0
    while [ $waited -lt 30 ]; do
      if ! tmo 10 systemctl is-active --quiet "$svc" >/dev/null 2>&1; then
        break
      fi
      sleep 1
      waited=$((waited + 1))
    done
    tmo 10 systemctl kill "$svc" >/dev/null 2>&1
    log "StopServices: service '$svc' stopped (waited ${waited}s)"
  done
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
        DEBIAN_FRONTEND=noninteractive op apt-get -y install "$PACKAGE_ID"
      else
        DEBIAN_FRONTEND=noninteractive op apt-get install -y --only-upgrade "$PACKAGE_ID"
      fi
      rc=$?   # apt-get exit 100 = failure, like any non-zero exit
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

run_upgrade_all() { # UpgradeAll with RESOLVED manager
  local rc=0 rcu
  case "$RESOLVED" in
    apt)
      # held packages are naturally protected by apt - never force them
      DEBIAN_FRONTEND=noninteractive op apt-get -y dist-upgrade
      rc=$?
      ;;
    pacman) op pacman -Syu --noconfirm; rc=$? ;;
    flatpak) op flatpak update -y --noninteractive; rc=$? ;;
    snap) op snap refresh; rc=$? ;;
    dnf) op dnf -y upgrade; rc=$? ;;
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
      DEBIAN_FRONTEND=noninteractive op apt-get remove -y "$PACKAGE_ID"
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
      DEBIAN_FRONTEND=noninteractive op apt-get install -y --reinstall "$PACKAGE_ID"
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
  # ("linux <version>") specifically, not every "linux*" package
  # (linux-firmware etc. do not require a reboot)
  if [ "$RESOLVED" = "pacman" ] && printf '%s\n' "$OP_OUT" | grep -Eq 'upgrading linux [0-9]'; then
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

if [ "$MODE_LC" = "upgradeall" ]; then
  resolve_upgrade_all_manager
  if [ $? -ne 0 ]; then
    log "FAILURE: no supported package manager found"
    finish_failure 2 2
  fi
  log "resolved manager: $RESOLVED"
  has_pending_updates "$RESOLVED"
  pend=$?
  if [ "$pend" = "1" ]; then
    log "no pending updates reported by $RESOLVED - machine is up to date"
    printf 'ALREADY-UP-TO-DATE\n'
    exit 0
  fi
  [ "$pend" = "2" ] && log "cannot determine pending updates for $RESOLVED - running upgrade anyway"
  stop_services
  run_upgrade_all
  rc=$?
  if [ $rc -ne 0 ]; then finish_failure "$rc" 1; fi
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
  stop_services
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
  if [ "$MODE_LC" != "reinstall" ] && already_satisfied; then
    log "$PACKAGE_ID is already installed at >= available version - nothing to do"
    printf 'ALREADY-SATISFIED: %s\n' "$PACKAGE_ID"
    exit 0
  fi
  stop_services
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
  printf 'REBOOT-REQUIRED: %s\n' "$REBOOT_MSG"
  exit 3010
fi

log "success"
if [ "$MODE_LC" = "upgradeall" ]; then
  printf 'SUCCESS: %s UpgradeAll completed\n' "$RESOLVED"
else
  printf 'SUCCESS: %s %s %s completed\n' "$RESOLVED" "$MODE" "$PACKAGE_ID"
fi
exit 0
