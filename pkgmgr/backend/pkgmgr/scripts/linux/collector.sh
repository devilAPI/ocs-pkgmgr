#!/bin/bash
# collector.sh - Linux software inventory collector for the OCS pkgmgr
# extension.
#
# The OCS Inventory v3 agent invokes this script at every inventory cycle on
# Linux (as root, CWD = agent dir). STDOUT must carry ONLY a single-line JSON
# array (Template engine, "JSON" retrieval); every diagnostic goes to the log
# file (never stdout/stderr).
#
# Shared row schema (exact keys, exact order):
#   id, name, version, available_version, is_upgradable, source, manager,
#   scope, pm_available, pm_version, error
# pm_available / pm_version / error are machine-level and repeated on every
# row (the server reads them from the first row). A machine without any
# supported manager prints ONE state-only row. Rows from ALL detected
# managers are emitted; `manager` is the manager owning the package, and the
# machine-level pm_version comes from the PRIMARY manager
# (apt > apk > dnf > pacman > pkg > flatpak > snap > nix > brew).
#
# Supported managers: apt, apk (Alpine), pacman (incl. AUR builds via yay),
# flatpak, snap,
# nix (classic nix-env AND flakes/profiles), dnf, pkg, brew
# (Homebrew-on-Linux/Linuxbrew). A manager that
# is not installed contributes no rows and no error. Every package-manager invocation runs under coreutils
# `timeout 120`; a manager that times out or fails is noted in the row error
# field (accumulated with "; ") and the sweep continues - hence set -u but
# deliberately NO set -e.
#
# Homebrew refuses to run as root: when the collector runs as root, every
# brew invocation is delegated to a non-root user ($OCS_PKGMGR_BREW_USER,
# else the owner of the brew executable) via "runuser -u <user> --"; with
# no usable user the brew collection is skipped (error mentions the env var).
#
# nix (Linux): both CLIs are supported and picked at runtime.
#   * flakes / profiles: "nix profile list --json" (parsed with python3; the
#     text form "nix profile list" is the fallback without python3) gives the
#     installed elements plus their store paths; the package name and version
#     are read from the store path (<hash>-<name>-<version>).
#   * classic: "nix-env -q" lists "name-version" strings.
#   Pending upgrades come from ONE bounded dry run per mode
#   ("nix profile upgrade --all --dry-run", retried as
#   "nix profile upgrade '.*' --dry-run", or "nix-env -u --dry-run"). Nix has
#   no query that prints a candidate version, so the available version is read
#   from the /nix/store path the dry run would realise; a package is only
#   marked upgradable when that version DIFFERS from the installed one. When
#   the dry run is unavailable (old nix, flakes disabled, offline channel) the
#   rows stay is_upgradable=false and manager_error says so - no version is
#   ever invented. Every nix call is a read: nothing here needs root.
#   Only the profile the agent's own user can reach is visible (root's
#   default profile plus the multi-user default profile); a package installed
#   in another user's profile is not inventoried.
#
# Cache: /var/lib/ocs-pkgmgr/last-scan.json (env PKG_CACHE_DIR overrides the
# directory), refreshed at most once per day (file mtime); --no-cache forces
# a fresh scan. On a cache hit the cached content is printed verbatim.
# Log:  /var/log/ocs-pkgmgr-collector.log (env PKG_LOG_DIR overrides the
# directory); if the log cannot be opened, diagnostics are discarded.
#
# JSON assembly prefers python3 (safe escaping); without python3 a manual
# escaping fallback is used, so the managed machine does not need python3.

set -u
umask 077
# Package-manager output parsing must be locale-independent (apt translates
# "Candidate:", snapd localizes column headers).  Force the C locale for
# every child process.
export LC_ALL=C LANG=C

CACHE_DIR="${PKG_CACHE_DIR:-/var/lib/ocs-pkgmgr}"
LOG_DIR="${PKG_LOG_DIR:-/var/log}"
CACHE_FILE="$CACHE_DIR/last-scan.json"
LOG_FILE=""
SCAN_TIMEOUT="${OCS_PKGMGR_TIMEOUT:-120}"  # seconds per package-manager invocation
case "$SCAN_TIMEOUT" in ''|*[!0-9]*|0) SCAN_TIMEOUT=120 ;; esac
CACHE_MAX_AGE_MIN=1440   # minutes = 24h
SCAN_CACHEABLE=1
SCAN_AMBIGUOUS=0
SCAN_PARTIAL=0
CACHE_TMP=""

# ------------------------------------------------------------------ logging
# Do not follow an attacker-controlled log path, and never fall back to a
# predictable file in /tmp.  The directory must be owned by our effective
# user (root-owned when the agent runs as root) and must not be group/other
# writable.  Temporary-looking directories additionally have to be private.
# The log itself is created exclusively and is kept open on fd 3; stderr is
# folded into that same descriptor so diagnostics cannot contaminate JSON.
secure_dir() {
  local d=$1 private_check
  [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || return 1
  # -perm -022 catches group/other write bits without relying on stat (which
  # is not available in every minimal agent environment).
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
  local candidate="$LOG_DIR/ocs-pkgmgr-collector.log"
  if [ -e "$LOG_DIR" ] || [ -L "$LOG_DIR" ]; then
    secure_dir "$LOG_DIR" || return 1
  else
    mkdir -p "$LOG_DIR" 2>/dev/null || return 1
    secure_dir "$LOG_DIR" || return 1
  fi
  # If another collector won the exclusive create, revalidate and share the
  # fixed log rather than failing or creating a per-run file.
  if [ ! -e "$candidate" ] && [ ! -L "$candidate" ]; then
    ( set -C; : >"$candidate" ) 2>/dev/null || :
  fi
  [ -f "$candidate" ] && [ ! -L "$candidate" ] && [ -O "$candidate" ] || return 1
  [ -z "$(find "$candidate" -maxdepth 0 ! -links 1 -print 2>/dev/null)" ] || return 1
  [ -z "$(find "$candidate" -maxdepth 0 -perm /022 -print 2>/dev/null)" ] || return 1
  chmod 600 "$candidate" 2>/dev/null || return 1
  LOG_FILE=$candidate
  exec 3>>"$LOG_FILE" 2>/dev/null || return 1
  exec 2>&3
  return 0
}

log_setup_failure() {
  exec 3>>/dev/null 2>/dev/null
  exec 2>&3
  printf '%s\n' '[{"id":"","name":"","version":"","available_version":"","is_upgradable":false,"source":"","manager":"","scope":"","pm_available":false,"pm_version":"","error":"secure logging unavailable; scan refused","manager_available":false,"manager_version":"","manager_error":"secure logging unavailable; scan refused"}]'
  exit 0
}

if ! setup_logging; then
  log_setup_failure
fi

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&3; }

# Every package-manager call is bounded.  coreutils timeout uses kill-after;
# the small process-group watchdog is used only when timeout is unavailable,
# never as an untimed direct invocation.
TIMEOUT_CMD=(timeout --kill-after=5 "$SCAN_TIMEOUT")
TIMEOUT_AVAILABLE=1
WATCHDOG_DIR=""
if ! command -v timeout >/dev/null 2>&1; then
  TIMEOUT_AVAILABLE=0
  TIMEOUT_CMD=()
  log "warning: coreutils timeout not found - using process-group watchdog"
  WATCHDOG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ocs-pkgmgr-watchdog.XXXXXX" 2>/dev/null) || log_setup_failure
  if ! secure_dir "$WATCHDOG_DIR"; then
    rm -rf "$WATCHDOG_DIR" 2>/dev/null
    WATCHDOG_DIR=""
    log_setup_failure
  fi
  cleanup_watchdog() {
    [ -z "$WATCHDOG_DIR" ] || rm -rf "$WATCHDOG_DIR" 2>/dev/null
  }
  trap cleanup_watchdog EXIT
fi

pm_run() { # stdout captured by the caller, stderr -> log
  if [ "$TIMEOUT_AVAILABLE" -eq 1 ]; then
    "${TIMEOUT_CMD[@]}" "$@" 2>&3
    return $?
  fi
  [ -n "$WATCHDOG_DIR" ] || return 125
  local pid wdpid rc flag sleep_file spid src
  flag=$(mktemp "$WATCHDOG_DIR/flag.XXXXXX" 2>/dev/null) || return 125
  rm -f "$flag"
  sleep_file="$flag.sleep"
  set -m
  "$@" 2>&3 &
  pid=$!
  (
    spid=""
    trap '[ -n "$spid" ] && kill -KILL "$spid" 2>/dev/null; [ -n "$spid" ] && wait "$spid" 2>/dev/null; rm -f "$sleep_file"' EXIT
    trap 'exit 0' TERM INT
    sleep "$SCAN_TIMEOUT" </dev/null >/dev/null 2>&3 &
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
  # Kill the watchdog's current sleep, its process group and the watchdog
  # itself, then reap it.  No delayed timer can survive and signal a reused
  # PGID after this function returns.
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
  if [ -e "$flag" ]; then
    rm -f "$flag" "$sleep_file"
    return 124
  fi
  rm -f "$flag" "$sleep_file"
  return "$rc"
}

usage() {
  printf '%s\n' \
    'usage: collector.sh [--no-cache]' \
    '  --no-cache   force a fresh scan (ignore the daily cache)' \
    'env: PKG_CACHE_DIR (default /var/lib/ocs-pkgmgr), PKG_LOG_DIR (default /var/log)' \
    >&3
}

NO_CACHE=0
for arg in "$@"; do
  case "$arg" in
    --no-cache) NO_CACHE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) log "collector: ignoring unknown argument '$arg'" ;;
  esac
done

# -------------------------------------------------------------------- state
declare -a ROW_ID=() ROW_NAME=() ROW_VERSION=() ROW_AVAIL=() ROW_UPG=()
declare -a ROW_SOURCE=() ROW_MANAGER=() ROW_SCOPE=()
declare -A AVAIL=() HELD=() FOREIGN=() SEEN=()
declare -A PACREPO=() APT_ORIGIN=() BREW_TAP=()   # per-package origin maps
# Per-manager state is emitted alongside (not instead of) the legacy pm_*
# fields.  This lets a new backend consume precise state during a rolling
# upgrade while an old backend continues to read the first row's pm_* values.
declare -A MGR_AVAILABLE=() MGR_VERSION=() MGR_ERROR=() MGR_ROWS=() MGR_DETECTED=()
PM_AVAILABLE=0
PM_VERSION=""
PM_ERROR=""
DETECTED_APT=0 DETECTED_PACMAN=0 DETECTED_FLATPAK=0 DETECTED_SNAP=0
DETECTED_DNF=0 DETECTED_PKG=0 DETECTED_BREW=0 DETECTED_NIX=0 DETECTED_APK=0
BREW_BIN="" BREW_RUN_USER=""
NIX_BIN="" NIX_ENV_BIN=""

mark_detected() { # manager
  MGR_DETECTED[$1]=1
  MGR_AVAILABLE[$1]=1
  case "$1" in
    apt) DETECTED_APT=1 ;;
    apk) DETECTED_APK=1 ;;
    pacman) DETECTED_PACMAN=1 ;;
    flatpak) DETECTED_FLATPAK=1 ;;
    snap) DETECTED_SNAP=1 ;;
    nix) DETECTED_NIX=1 ;;
    dnf) DETECTED_DNF=1 ;;
    pkg) DETECTED_PKG=1 ;;
    brew) DETECTED_BREW=1 ;;
  esac
}

valid_package_segment() {
  # Shared collector/runner package contract; process names never use this.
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

add_row() { # id name version available_version is_upgradable source manager scope
  # Empty IDs are reserved for explicit state rows.  Any unsafe nonempty ID
  # makes the sweep partial/ambiguous and therefore ineligible for caching.
  if [ -n "$1" ] && ! valid_package_token "$1"; then
    log "manager $7 returned an unsafe package id; row skipped"
    mark_ambiguous "$7 returned an unsafe package id"
    return 1
  fi
  ROW_ID+=("$1"); ROW_NAME+=("$2"); ROW_VERSION+=("$3"); ROW_AVAIL+=("$4")
  ROW_UPG+=("$5"); ROW_SOURCE+=("$6"); ROW_MANAGER+=("$7"); ROW_SCOPE+=("$8")
  if [ -n "$1" ] && [ -n "$7" ]; then
    MGR_ROWS[$7]=$(( ${MGR_ROWS[$7]:-0} + 1 ))
  fi
}

add_state_row() { # manager -- explicit state-only row for a detected manager
  local m=$1
  ROW_ID+=(""); ROW_NAME+=(""); ROW_VERSION+=(""); ROW_AVAIL+=("")
  ROW_UPG+=("0"); ROW_SOURCE+=(""); ROW_MANAGER+=("$m"); ROW_SCOPE+=("")
}

rows_ambiguous_if_unparsed() { # manager rows-before raw-output
  local m=$1 before=$2 out=$3
  if [ -n "$out" ] && [ "${MGR_ROWS[$m]:-0}" -eq "$before" ]; then
    mark_ambiguous "$m returned output but no parseable package rows"
  fi
}

manager_for_error() {
  case "$1" in
    apt*|dpkg*) printf 'apt' ;;
    apk*|busybox*) printf 'apk' ;;
    pacman*|checkupdates*|yay*) printf 'pacman' ;;
    flatpak*) printf 'flatpak' ;;
    snap*) printf 'snap' ;;
    dnf*|rpm*) printf 'dnf' ;;
    pkg*) printf 'pkg' ;;
    nix*) printf 'nix' ;;
    brew*) printf 'brew' ;;
    *) printf '' ;;
  esac
}

add_manager_error() { # manager message
  local m=$1 msg=$2
  if [ -n "$m" ]; then
    if [ -n "${MGR_ERROR[$m]:-}" ]; then
      MGR_ERROR[$m]="${MGR_ERROR[$m]}; $msg"
    else
      MGR_ERROR[$m]=$msg
    fi
  fi
  if [ -n "$PM_ERROR" ]; then PM_ERROR="$PM_ERROR; $msg"; else PM_ERROR="$msg"; fi
  SCAN_CACHEABLE=0
  SCAN_PARTIAL=1
  log "error: $msg"
}

add_error() {
  local m
  m=$(manager_for_error "$1")
  add_manager_error "$m" "$1"
}

mark_ambiguous() { # reason -- do not claim that undetected managers are absent
  local m
  m=$(manager_for_error "$1")
  if [ -n "$m" ] && [ -z "${MGR_ERROR[$m]:-}" ]; then
    MGR_ERROR[$m]=$1
  fi
  if [ "$SCAN_AMBIGUOUS" -eq 0 ]; then
    SCAN_AMBIGUOUS=1
    SCAN_PARTIAL=1
    SCAN_CACHEABLE=0
    if [ -n "$PM_ERROR" ]; then PM_ERROR="$PM_ERROR; $1"; else PM_ERROR="$1"; fi
    log "ambiguous scan: $1"
  fi
}

extract_version() { # first version-like token of the first non-empty
                    # line ("Pacman v6.1.0 ..." -> "6.1.0"; pacman >= 7
                    # prints a blank line before the version banner)
  printf '%s\n' "$1" | awk '
    /^[[:space:]]*$/ { next }
    {
      for (i = 1; i <= NF; i++) {
        t = $i; sub(/^v/, "", t)
        # "apk-tools 2.14.0, compiled for ..." -> drop trailing punctuation
        gsub(/[,;:]+$/, "", t)
        if (t ~ /^[0-9]+\./) { print t; exit }
      }
      exit
    }
  '
}

# ----------------------------------------------------------------- managers

apt_origin_batch() { # apt-cache policy <names...> -> APT_ORIGIN name->origin
  # Parses the candidate-version origin line ("<pin> <uri> <suite/component>
  # <arch> Packages") for each requested package; anything unparseable simply
  # leaves the row at the generic "repo" source.
  local out rc pkg origin
  out=$(pm_run apt-cache policy "$@"); rc=$?
  if [ $rc -ne 0 ]; then
    log "apt: apt-cache policy failed (exit $rc) - rows keep source='repo'"
    return 0
  fi
  while IFS=$'\t' read -r pkg origin; do
    [ -n "$pkg" ] && [ -n "$origin" ] && APT_ORIGIN[$pkg]=$origin
  done <<<"$(printf '%s\n' "$out" | awk '
    /^[^ \t]/ { pkg = $1; sub(/:$/, "", pkg); cand = ""; grab = 0; next }
    $1 == "Candidate:" { cand = $2; next }
    cand != "" && $1 == "***" && $2 == cand { grab = 1; next }
    cand != "" && $1 != "***" && $1 == cand && $2 ~ /^[0-9]+$/ { grab = 1; next }
    grab == 1 && NF >= 5 && $1 ~ /^[0-9]+$/ && $NF ~ /^Packages/ {
      print pkg "\t" $3; grab = 0
    }
  ')"
  return 0
}

collect_apt() {
  command -v dpkg >/dev/null 2>&1 || return 0
  mark_detected apt
  log "apt: collecting installed packages (dpkg)"
  local out rc line pkg ver src avail upg p rows_before
  declare -a batch=()

  AVAIL=(); HELD=()

  # pending upgrades: "name/suite <new-version> [upgradable from: <old>]"
  if command -v apt >/dev/null 2>&1; then
    out=$(pm_run apt list --upgradable); rc=$?
    if [ $rc -ne 0 ]; then
      add_error "apt list --upgradable failed (exit $rc)"
    else
      while read -r line; do
        case "$line" in "Listing"*|"") continue ;; esac
        pkg=${line%%/*}
        ver=$(printf '%s\n' "$line" | awk '{print $2}')
        if [ -n "$pkg" ] && [ -n "$ver" ]; then AVAIL[$pkg]=$ver; fi
      done <<<"$out"
    fi
  else
    log "apt: 'apt' binary not found - upgrade detection skipped"
  fi

  # held packages are NEVER reported as upgradable
  if command -v apt-mark >/dev/null 2>&1; then
    out=$(pm_run apt-mark showhold); rc=$?
    if [ $rc -eq 0 ]; then
      while read -r pkg; do
        [ -n "$pkg" ] && HELD[$pkg]=1
      done <<<"$out"
    else
      log "apt: apt-mark showhold failed (exit $rc) - not filtering held packages"
    fi
  fi

  # True origin (suite/component, e.g. "trixie/main") for the UPGRADABLE set
  # only: apt-cache policy is a per-package call and far too slow for a full
  # ~2000-package sweep, but a handful of pending upgrades costs one extra
  # (chunked) invocation. Everything else keeps the generic "repo" source.
  APT_ORIGIN=()
  if command -v apt-cache >/dev/null 2>&1; then
    batch=()
    for p in "${!AVAIL[@]}"; do
      [ -n "${HELD[$p]:-}" ] && continue
      batch+=("$p")
      if [ ${#batch[@]} -ge 50 ]; then apt_origin_batch "${batch[@]}"; batch=(); fi
    done
    [ ${#batch[@]} -gt 0 ] && apt_origin_batch "${batch[@]}"
  fi

  # installed packages: tab-separated printf-style format string
  out=$(pm_run dpkg-query -W -f='${Package}\t${Version}\n'); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "dpkg-query failed (exit $rc)"
    return 1
  fi
  rows_before=${MGR_ROWS[apt]:-0}
  while IFS=$'\t' read -r pkg ver; do
    [ -n "$pkg" ] || continue
    [ -n "$ver" ] || continue
    avail=""; upg=0
    if [ -n "${HELD[$pkg]:-}" ]; then
      avail=""; upg=0
    elif [ -n "${AVAIL[$pkg]:-}" ]; then
      avail=${AVAIL[$pkg]}; upg=1
    fi
    src="repo"
    [ -n "$avail" ] && [ -n "${APT_ORIGIN[$pkg]:-}" ] && src=${APT_ORIGIN[$pkg]}
    add_row "$pkg" "$pkg" "$ver" "$avail" "$upg" "$src" "apt" "machine"
  done <<<"$out"
  rows_ambiguous_if_unparsed apt "$rows_before" "$out"
  return 0
}

apk_index_present() {
  # apk never refreshes its index during a scan (that writes the system cache
  # and may need root): the index that is already there is used, and its
  # absence is reported instead of pretending "no upgrades".
  local candidate
  for candidate in /var/cache/apk/APKINDEX.tar.gz /etc/apk/cache/APKINDEX.tar.gz \
                   /var/cache/apk/APKINDEX.*.tar.gz; do
    [ -e "$candidate" ] && return 0
  done
  return 1
}

apk_split_nv() { # "musl-1.2.4-r1" -> name \t version
  printf '%s\n' "$1" | awk '{
    if (match($0, /-[0-9]/)) { print substr($0, 1, RSTART - 1) "\t" substr($0, RSTART + 1) }
    else { print $0 "\t" }
  }'
}

collect_apk() {
  command -v apk >/dev/null 2>&1 || return 0
  mark_detected apk
  log "apk: collecting installed packages"
  local out rc line name ver src avail upg rows_before key nv

  AVAIL=()

  # --- pending upgrades: apk version -l '<' (read-only, uses the local index)
  if command -v apk >/dev/null 2>&1; then
    out=$(pm_run apk version -l '<'); rc=$?
    if [ $rc -ne 0 ]; then
      add_error "apk version -l '<' failed (exit $rc) - available versions unknown"
    else
      while IFS= read -r line; do
        case "$line" in
          ''|'Installed:'*|'Available:'*|WARNING*) continue ;;
        esac
        case "$line" in
          *'<'*)
            key=${line%%<*}
            ver=${line#*<}
            ;;
          *) continue ;;
        esac
        # trim both halves; the left side is a full name-version token
        key=$(printf '%s' "$key" | tr -s ' \t' ' ' | sed -e 's/^ //' -e 's/ $//')
        ver=$(printf '%s' "$ver" | tr -s ' \t' ' ' | sed -e 's/^ //' -e 's/ $//')
        key=${key##* }
        ver=${ver%% *}
        case "$key" in ''|*[!A-Za-z0-9._+:~@-]*) continue ;; esac
        case "$ver" in ''|*[!A-Za-z0-9._+:~@-]*) continue ;; esac
        nv=$(apk_split_nv "$key")
        name=${nv%%$'\t'*}
        [ -n "$name" ] || continue
        AVAIL[$name]=$ver
      done <<<"$out"
    fi
  fi

  # --- installed packages: apk list --installed (apk-tools >= 2.11) with the
  #     older "apk info -v" list as the fallback
  out=$(pm_run apk list --installed); rc=$?
  if [ $rc -eq 0 ] && [ -n "$(printf '%s\n' "$out" | grep -v '^WARNING' | head -n 1)" ]; then
    log "apk: installed list from 'apk list --installed'"
    rows_before=${MGR_ROWS[apk]:-0}
    while IFS= read -r line; do
      case "$line" in ''|WARNING*) continue ;; esac
      key=${line%% *}
      case "$key" in ''|*[!A-Za-z0-9._+:~@-]*) continue ;; esac
      nv=$(apk_split_nv "$key")
      name=${nv%%$'\t'*}
      ver=${nv#*$'\t'}
      [ -n "$name" ] || continue
      [ -n "${SEEN[$name]:-}" ] && continue
      SEEN[$name]=1
      avail=""; upg=0
      if [ -n "${AVAIL[$name]:-}" ]; then avail=${AVAIL[$name]}; upg=1; fi
      add_row "$name" "$name" "$ver" "$avail" "$upg" "apk" "apk" ""
    done < <(printf '%s\n' "$out" | grep -v '^WARNING')
    rows_ambiguous_if_unparsed apk "$rows_before" "$out"
  else
    log "apk: falling back to 'apk info -v' for the installed list"
    out=$(pm_run apk info -v); rc=$?
    if [ $rc -ne 0 ]; then
      add_error "apk info -v failed (exit $rc)"
      return 1
    fi
    rows_before=${MGR_ROWS[apk]:-0}
    while IFS= read -r line; do
      case "$line" in ''|WARNING*) continue ;; esac
      key=${line%% *}
      case "$key" in ''|*[!A-Za-z0-9._+:~@-]*) continue ;; esac
      nv=$(apk_split_nv "$key")
      name=${nv%%$'\t'*}
      ver=${nv#*$'\t'}
      [ -n "$name" ] || continue
      [ -n "${SEEN[$name]:-}" ] && continue
      SEEN[$name]=1
      avail=""; upg=0
      if [ -n "${AVAIL[$name]:-}" ]; then avail=${AVAIL[$name]}; upg=1; fi
      add_row "$name" "$name" "$ver" "$avail" "$upg" "apk" "apk" ""
    done <<<"$out"
    rows_ambiguous_if_unparsed apk "$rows_before" "$out"
  fi

  # No pending upgrade AND no local index: the answer is "unknown", not "up to
  # date".  Report the limitation instead of inventing an up-to-date machine.
  if [ ${#AVAIL[@]} -eq 0 ] && ! apk_index_present; then
    add_manager_error apk "apk package index missing (/var/cache/apk/APKINDEX): run 'apk update' outside the scan - available versions unknown"
  fi
  return 0
}

collect_pacman() {
  command -v pacman >/dev/null 2>&1 || return 0
  mark_detected pacman
  log "pacman: collecting installed packages"
  local out rc line pkg ver src repo avail upg aur_src="local" rows_before

  AVAIL=()

  # repo upgrades via checkupdates ("name old -> new"; exit 2 = no updates)
  if command -v checkupdates >/dev/null 2>&1; then
    out=$(pm_run checkupdates); rc=$?
    if [ $rc -eq 0 ] || [ $rc -eq 2 ]; then
      while read -r line; do
        case "$line" in *" -> "*) ;; *) continue ;; esac
        pkg=${line%% *}
        ver=${line##* -> }
        if [ -n "$pkg" ] && [ -n "$ver" ]; then AVAIL[$pkg]=$ver; fi
      done <<<"$out"
    else
      add_error "checkupdates failed (exit $rc)"
    fi
  else
    log "pacman: checkupdates not found - repo upgrade detection skipped"
  fi

  # AUR upgrades via yay -Qua: only when yay exists AND a non-root build user
  # is configured (unset -> skip silently, no error)
  if command -v yay >/dev/null 2>&1 && [ -n "${OCS_PKGMGR_BUILD_USER:-}" ]; then
    rc=1; out=""
    if [ "$(id -u)" -eq 0 ]; then
      if command -v runuser >/dev/null 2>&1; then
        out=$(pm_run runuser -u "$OCS_PKGMGR_BUILD_USER" -- yay -Qua); rc=$?
      else
        log "pacman: runuser not found - AUR upgrade detection skipped"
      fi
    else
      out=$(pm_run yay -Qua); rc=$?
    fi
    case $rc in
      0|1|2) ;; # yay exits non-zero when there is nothing to do
      *) add_error "yay -Qua failed (exit $rc)"; out="" ;;
    esac
    while read -r line; do
      case "$line" in *" -> "*) ;; *) continue ;; esac
      pkg=${line%% *}
      ver=${line##* -> }
      if [ -n "$pkg" ] && [ -n "$ver" ]; then AVAIL[$pkg]=$ver; fi
    done <<<"$out"
  else
    log "pacman: AUR upgrade detection skipped (needs yay + OCS_PKGMGR_BUILD_USER)"
  fi

  # foreign packages (AUR builds) mark the row source
  FOREIGN=()
  out=$(pm_run pacman -Qm); rc=$?
  [ $rc -eq 0 ] || log "pacman: pacman -Qm failed (exit $rc)"
  while read -r pkg ver; do
    [ -n "$pkg" ] && FOREIGN[$pkg]=1
  done <<<"$out"

  # name -> repository map built in ONE call so every row carries the real
  # repo name (core, extra, multilib, custom repos like cachyos or
  # chaotic-aur). expac is preferred (one call, all repo packages); without
  # it `pacman -Sl` ("repo name version" triples) is used. If both fail the
  # rows keep the generic "repo" source - never an error.
  PACREPO=()
  if command -v expac >/dev/null 2>&1; then
    out=$(pm_run expac -S '%n\t%r'); rc=$?
    if [ $rc -eq 0 ]; then
      while IFS=$'\t' read -r pkg repo; do
        [ -n "$pkg" ] && [ -n "$repo" ] && PACREPO[$pkg]=$repo
      done <<<"$out"
    else
      log "pacman: expac -S failed (exit $rc) - falling back to pacman -Sl"
    fi
  fi
  if [ ${#PACREPO[@]} -eq 0 ]; then
    out=$(pm_run pacman -Sl); rc=$?
    if [ $rc -eq 0 ]; then
      while read -r repo pkg ver; do
        [ -n "$pkg" ] && [ -n "$repo" ] && PACREPO[$pkg]=$repo
      done <<<"$out"
    else
      log "pacman: pacman -Sl failed (exit $rc) - rows keep source='repo'"
    fi
  fi

  # foreign (AUR) packages: "aur" when yay can manage them, else "local"
  command -v yay >/dev/null 2>&1 && aur_src="aur"

  out=$(pm_run pacman -Q); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "pacman -Q failed (exit $rc)"
    return 1
  fi
  rows_before=${MGR_ROWS[pacman]:-0}
  while read -r pkg ver; do
    [ -n "$pkg" ] || continue
    if [ -n "${FOREIGN[$pkg]:-}" ]; then
      src=$aur_src
    elif [ -n "${PACREPO[$pkg]:-}" ]; then
      src=${PACREPO[$pkg]}
    else
      src="repo"
    fi
    avail=""; upg=0
    if [ -n "${AVAIL[$pkg]:-}" ]; then avail=${AVAIL[$pkg]}; upg=1; fi
    add_row "$pkg" "$pkg" "$ver" "$avail" "$upg" "$src" "pacman" "machine"
  done <<<"$out"
  rows_ambiguous_if_unparsed pacman "$rows_before" "$out"
  return 0
}

flatpak_table() { # normalize flatpak --columns output to id\tname\tversion\torigin
  # Tab output is authoritative; the double-space fallback is only used when
  # the whole output carries no tab at all (ancient flatpak), because a name
  # containing a double space would otherwise shift the fields.
  if printf '%s\n' "$1" | grep -q $'\t'; then
    printf '%s\n' "$1" | awk -F'\t' 'NF >= 2 { print $1 "\t" $2 "\t" $3 "\t" $4 }'
  else
    printf '%s\n' "$1" | awk '{ n = split($0, f, / {2,}/); if (n >= 2) print f[1] "\t" f[2] "\t" f[3] "\t" f[4] }'
  fi
}

emit_flatpak_row() { # id name version origin scope
  local id=$1 name=$2 ver=$3 origin=$4 scope=$5 avail="" upg=0
  # the dry-run listing carries no target version
  if [ "${AVAIL[$id]:-}" = "?" ]; then upg=1; avail=""; fi
  [ -n "$origin" ] || origin="flatpak"
  add_row "$id" "$name" "$ver" "$avail" "$upg" "$origin" "flatpak" "$scope"
}

collect_flatpak() {
  command -v flatpak >/dev/null 2>&1 || return 0
  mark_detected flatpak
  log "flatpak: collecting installed apps"
  local out rc id name ver origin rows_before

  AVAIL=()

  # pending updates: lines like "  1.)  org.mozilla.firefox  x86_64 ..."
  # (--no-deploy --no-pull is a check-only invocation: it lists updates
  # without downloading or deploying anything; --dry-run was removed in
  # flatpak 1.16+).  -y auto-answers the "Proceed with these changes?"
  # confirmation so the check can never block on a prompt, and stdin is
  # /dev/null for the same reason; --no-deploy keeps the confirm harmless.
  out=$(pm_run flatpak update --app --no-deploy --no-pull -y </dev/null); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "flatpak update --app --no-deploy --no-pull failed (exit $rc)"
    AVAIL=()
  else
    while read -r line; do
      id=$(printf '%s\n' "$line" | awk '{ for (i = 1; i < NF; i++) if ($i ~ /^[0-9]+\.\)$/) { print $(i+1); exit } }')
      [ -n "$id" ] && AVAIL[$id]="?"
    done <<<"$out"
  fi

  # system installation first, then user; the same app in both is emitted once
  SEEN=()
  out=$(pm_run flatpak list --app --system --columns=application,name,version,origin); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "flatpak list --system failed (exit $rc)"
  else
    rows_before=${MGR_ROWS[flatpak]:-0}
    while IFS=$'\t' read -r id name ver origin; do
      [ -n "$id" ] || continue
      SEEN[$id]=1
      emit_flatpak_row "$id" "$name" "$ver" "$origin" "machine"
    done < <(flatpak_table "$out")
    rows_ambiguous_if_unparsed flatpak "$rows_before" "$out"
  fi
  out=$(pm_run flatpak list --app --user --columns=application,name,version,origin); rc=$?
  if [ $rc -ne 0 ]; then
    # no user installation is the normal case on servers - log only
    log "flatpak: no readable user installation (list --user exit $rc)"
  else
    while IFS=$'\t' read -r id name ver origin; do
      [ -n "$id" ] || continue
      [ -n "${SEEN[$id]:-}" ] && continue
      emit_flatpak_row "$id" "$name" "$ver" "$origin" "user"
    done < <(flatpak_table "$out")
  fi
  return 0
}

collect_snap() {
  command -v snap >/dev/null 2>&1 || return 0
  mark_detected snap
  log "snap: collecting installed snaps"
  local out rc name ver rev rest avail upg

  AVAIL=()

  # pending refreshes; newer snapd prints old + new version columns
  out=$(pm_run snap refresh --list); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "snap refresh --list failed (exit $rc)"
  else
    while IFS=$'\t' read -r name ver; do
      [ -n "$name" ] || continue
      [ -n "$ver" ] || continue
      AVAIL[$name]=$ver
    done <<<"$(printf '%s\n' "$out" | awk '
      NR == 1 {
        for (i = 1; i <= NF; i++) { if ($i == "Old") o = i; if ($i ~ /^New/) n = i }
        if (n == 0 && o > 0) n = o + 1
        next
      }
      $1 == "Name" { next }
      NF >= 2 { v = (n > 0 && n <= NF) ? $n : $2; if (v != "") print $1 "\t" v }
    ')"
  fi

  out=$(pm_run snap list); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "snap list failed (exit $rc)"
    return 1
  fi
  while read -r name ver rev rest; do
    [ -n "$name" ] || continue
    case "$name" in Name|-) continue ;; esac
    # rows carry a numeric revision; anything else is prose
    case "$rev" in ''|*[!0-9]*) continue ;; esac
    # Skip only the exact infrastructure names.  Patterns such as core* and
    # gnome-* also hide perfectly ordinary user applications (core20,
    # gnome-calculator, ...), so they must not be used here.
    case "$name" in
      core|bare|snapd)
        log "snap: skipping infrastructure snap '$name'"
        continue
        ;;
    esac
    avail=""; upg=0
    if [ -n "${AVAIL[$name]:-}" ]; then avail=${AVAIL[$name]}; upg=1; fi
    add_row "$name" "$name" "$ver" "$avail" "$upg" "snap" "snap" "machine"
  done <<<"$out"
  return 0
}

# nix lives off PATH in service contexts: the multi-user default profile and
# the current user's profile are probed when `command -v nix` finds nothing.
# OCS_PKGMGR_NIX_PROFILE may name an explicit <prefix>/bin directory.
find_nix() {
  NIX_BIN=""; NIX_ENV_BIN=""
  if command -v nix >/dev/null 2>&1; then NIX_BIN=$(command -v nix); fi
  if command -v nix-env >/dev/null 2>&1; then NIX_ENV_BIN=$(command -v nix-env); fi
  [ -z "$NIX_BIN$NIX_ENV_BIN" ] || return 0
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
}

nix_split_nv() { # "hello-2.12.1" / store "hash-hello-2.12.1" -> name \t version
  # Nix's own convention: the version starts at the FIRST hyphen that is
  # followed by a digit ("linux-headers-6.1" -> linux-headers / 6.1).
  printf '%s\n' "$1" | awk '{
    if (match($0, /-[0-9]/)) { print substr($0, 1, RSTART - 1) "\t" substr($0, RSTART + 1) }
    else { print $0 "\t" }
  }'
}

# python3 parser for "nix profile list --json": prints name \t store-path \t url.
# Both historical shapes are accepted: "elements" as an object keyed by element
# name (nix >= 2.19 profiles) and as a list of objects carrying "name".
NIX_PROFILE_PARSER='
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
elements = data.get("elements") if isinstance(data, dict) else None
items = []
if isinstance(elements, dict):
    items = list(elements.items())
elif isinstance(elements, list):
    items = [((value or {}).get("name") or "", value) for value in elements]
else:
    raise SystemExit(1)
for key, value in items:
    if not isinstance(value, dict):
        continue
    name = key if isinstance(key, str) and key.strip() else (value.get("name") or "")
    url = value.get("originalUrl") or value.get("url") or ""
    paths = value.get("storePaths") or []
    if isinstance(paths, str):
        paths = [paths]
    for path in paths:
        if isinstance(path, str) and path:
            sys.stdout.write("%s\t%s\t%s\n" % (name, path, url))
'

nix_profile_text_rows() { # text "nix profile list" -> name \t store-path \t url
  printf '%s\n' "$1" | awk '
    /^[ \t]*(Name|Index):/ {
      key = $0
      sub(/^[ \t]*(Name|Index):[ \t]*/, "", key)
      gsub(/[ \t]+$/, "", key)
      cur = key
      next
    }
    /^[ \t]*Original flake URL:/ {
      u = $0
      sub(/^[ \t]*Original flake URL:[ \t]*/, "", u)
      gsub(/[ \t]+$/, "", u)
      url = u
      next
    }
    /^[ \t]*Store paths?:/ {
      line = $0
      sub(/^[ \t]*Store paths?:[ \t]*/, "", line)
      n = split(line, parts, /[ \t]+/)
      for (i = 1; i <= n; i++) {
        if (parts[i] != "") print cur "\t" parts[i] "\t" url
      }
      next
    }
  '
}

nix_dry_run() { # prints the upgrade dry-run output; rc != 0 when unusable
  local out rc
  if [ -n "$NIX_BIN" ]; then
    out=$(pm_run "$NIX_BIN" profile upgrade --all --dry-run); rc=$?
    if [ $rc -ne 0 ]; then
      out=$(pm_run "$NIX_BIN" profile upgrade '.*' --dry-run); rc=$?
    fi
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  if [ -n "$NIX_ENV_BIN" ]; then
    out=$(pm_run "$NIX_ENV_BIN" -u --dry-run); rc=$?
    if [ $rc -eq 0 ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  return 1
}

collect_nix() {
  find_nix
  [ -n "$NIX_BIN$NIX_ENV_BIN" ] || return 0
  mark_detected nix
  log "nix: collecting installed packages"
  local out rc listing="" joined="" name ver src id path url base rest nv
  local key i
  local -a ids=() names=() vers=() srcs=()

  AVAIL=()
  SEEN=()

  # --- installed packages: flakes / profile mode (preferred) -------------
  if [ -n "$NIX_BIN" ]; then
    if command -v python3 >/dev/null 2>&1; then
      out=$(pm_run "$NIX_BIN" profile list --json); rc=$?
      if [ $rc -eq 0 ] && [ -n "$out" ]; then
        joined=$(printf '%s' "$out" | python3 -c "$NIX_PROFILE_PARSER" 2>&3)
        listing=$out
      fi
    fi
    if [ -z "$joined" ]; then
      # no python3, or a nix without --json: the human-readable form carries
      # the same element names and store paths
      out=$(pm_run "$NIX_BIN" profile list); rc=$?
      if [ $rc -ne 0 ]; then
        add_error "nix profile list failed (exit $rc)"
      else
        listing=$out
        joined=$(nix_profile_text_rows "$out")
      fi
    fi
    while IFS=$'\t' read -r key path url; do
      [ -n "$path" ] || continue
      base=${path##*/}
      rest=${base#*-}                  # drop the 32-char store hash
      [ -n "$rest" ] || rest=$base
      nv=$(nix_split_nv "$rest")
      name=${nv%%$'\t'*}
      ver=${nv#*$'\t'}
      [ -n "$name" ] || continue
      # The element name is what "nix profile upgrade/remove" accepts, so it
      # wins whenever it is a usable package token; a bare index ("Index: 0")
      # or an unusable key falls back to the store name.
      id=$key
      case "$id" in ''|*[!A-Za-z0-9._+:~@-]*) id=$name ;; esac
      case "$id" in *[!0-9]*) ;; *) id=$name ;; esac
      [ -n "${SEEN[$id]:-}" ] && continue
      SEEN[$id]=1
      src="flake"
      case "$url" in *nixpkgs*) src="nixpkgs" ;; esac
      ids+=("$id"); names+=("$name"); vers+=("$ver"); srcs+=("$src")
    done <<<"$joined"
  fi

  # --- installed packages: classic nix-env ------------------------------
  # Names already seen through the profile are skipped: on nix >= 2.16 the
  # profile listing contains the nix-env packages as well.
  if [ -n "$NIX_ENV_BIN" ]; then
    out=$(pm_run "$NIX_ENV_BIN" -q); rc=$?
    if [ $rc -ne 0 ]; then
      add_error "nix-env -q failed (exit $rc)"
    else
      listing="${listing}${out}"
      while read -r key; do
        [ -n "$key" ] || continue
        nv=$(nix_split_nv "$key")
        name=${nv%%$'\t'*}
        ver=${nv#*$'\t'}
        [ -n "$name" ] || continue
        [ -n "${SEEN[$name]:-}" ] && continue
        SEEN[$name]=1
        ids+=("$name"); names+=("$name"); vers+=("$ver"); srcs+=("nix-env")
      done <<<"$out"
    fi
  fi

  # --- pending upgrades: ONE bounded dry run ---------------------------
  # Neither CLI can print a candidate version; the dry run's store paths are
  # the only trustworthy source. A package counts as upgradable only when the
  # dry run would realise a DIFFERENT version for it.
  if ! out=$(nix_dry_run); then
    add_manager_error nix "nix upgrade dry run unavailable (nix profile upgrade --all --dry-run / nix-env -u --dry-run failed) - available versions unknown, rows stay is_upgradable=false"
    out=""
  else
    while read -r key; do
      case "$key" in ''|*[!A-Za-z0-9._+~-]*) continue ;; esac
      nv=$(nix_split_nv "$key")
      name=${nv%%$'\t'*}
      ver=${nv#*$'\t'}
      [ -n "$name" ] && [ -n "$ver" ] && AVAIL[$name]=$ver
    done <<<"$(printf '%s\n' "$out" | grep -o '/nix/store/[A-Za-z0-9._+~-]*' | sed 's|.*/||; s|^[^-]*-||')"
  fi

  for i in "${!ids[@]}"; do
    id=${ids[$i]}; name=${names[$i]}; ver=${vers[$i]}; src=${srcs[$i]}
    local avail="" upg=0
    if [ -n "${AVAIL[$name]:-}" ] && [ "${AVAIL[$name]}" != "$ver" ]; then
      avail=${AVAIL[$name]}
      upg=1
    fi
    add_row "$id" "$name" "$ver" "$avail" "$upg" "$src" "nix" "machine"
  done
  # The listings above produced text but no usable row: never let that look
  # like a complete, cacheable sweep.
  if [ -n "$listing" ] && [ "${MGR_ROWS[nix]:-0}" -eq 0 ]; then
    mark_ambiguous "nix returned output but no parseable package rows"
  fi
  return 0
}

collect_dnf() {
  command -v dnf >/dev/null 2>&1 || return 0
  mark_detected dnf
  log "dnf: collecting installed packages"
  local out rc name ver repo src avail upg rows_before

  if ! command -v rpm >/dev/null 2>&1; then
    add_error "dnf: rpm not found - installed-package scan skipped"
    return 1
  fi

  AVAIL=()
  # "name.arch version repo"; exit 100 = updates available, 0 = none
  out=$(pm_run dnf -q check-update); rc=$?
  case $rc in
    0) : ;;
    100)
      while read -r name ver rest; do
        [ -n "$ver" ] || continue
        case "$ver" in [0-9]*) ;; *) continue ;; esac   # skip prose lines
        name=${name%.*}                                 # strip the .arch suffix
        [ -n "$name" ] && AVAIL[$name]=$ver
      done <<<"$out"
      ;;
    *) add_error "dnf -q check-update failed (exit $rc)" ;;
  esac

  # single rpm call carrying the FROM_REPO tag: the true repo id (fedora,
  # updates, copr:..., custom repos). "@..." rows are dnf groups and
  # "(none)"/empty repos degrade to the generic "repo" source.
  out=$(pm_run rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{FROM_REPO}\n'); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "rpm -qa failed (exit $rc)"
    return 1
  fi
  rows_before=${MGR_ROWS[dnf]:-0}
  while IFS=$'\t' read -r name ver repo; do
    [ -n "$name" ] || continue
    [ -n "$ver" ] || continue
    src="repo"
    case "$name" in
      @*) ;;                                          # dnf groups: generic source
      *) if [ -n "$repo" ] && [ "$repo" != "(none)" ]; then src=$repo; fi ;;
    esac
    avail=""; upg=0
    if [ -n "${AVAIL[$name]:-}" ]; then avail=${AVAIL[$name]}; upg=1; fi
    add_row "$name" "$name" "$ver" "$avail" "$upg" "$src" "dnf" "machine"
  done <<<"$out"
  rows_ambiguous_if_unparsed dnf "$rows_before" "$out"
  return 0
}

collect_pkg() {
  command -v pkg >/dev/null 2>&1 || return 0
  mark_detected pkg
  log "pkg: collecting installed packages"
  local out rc line name ver origin src avail upg rows_before

  AVAIL=()
  # dry run lists upgrades as "	name: old -> new"
  out=$(pm_run pkg upgrade -n); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "pkg upgrade -n failed (exit $rc)"
  else
    while read -r line; do
      case "$line" in *" -> "*) ;; *) continue ;; esac
      line=${line#"${line%%[![:space:]]*}"}   # ltrim
      name=${line%%: *}
      ver=${line##* -> }
      case "$ver" in [0-9]*) ;; *) continue ;; esac
      if [ -n "$name" ] && [ -n "$ver" ]; then AVAIL[$name]=$ver; fi
    done <<<"$out"
  fi

  # %o = the ports origin (category/port, e.g. "www/firefox") - same single
  # query call, so rows carry the real origin instead of a generic "repo"
  out=$(pm_run pkg query '%n\t%v\t%o'); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "pkg query failed (exit $rc)"
    return 1
  fi
  rows_before=${MGR_ROWS[pkg]:-0}
  while IFS=$'\t' read -r name ver origin; do
    [ -n "$name" ] || continue
    [ -n "$ver" ] || continue
    src="repo"
    [ -n "$origin" ] && src=$origin
    avail=""; upg=0
    if [ -n "${AVAIL[$name]:-}" ]; then avail=${AVAIL[$name]}; upg=1; fi
    add_row "$name" "$name" "$ver" "$avail" "$upg" "$src" "pkg" "machine"
  done <<<"$out"
  rows_ambiguous_if_unparsed pkg "$rows_before" "$out"
  return 0
}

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

brew_call() { # brew args...: pm_run with root delegation when needed
  if [ -n "$BREW_RUN_USER" ]; then
    pm_run runuser -u "$BREW_RUN_USER" -- "$BREW_BIN" "$@"
  else
    pm_run "$BREW_BIN" "$@"
  fi
}

collect_brew() {
  find_brew
  [ -n "$BREW_BIN" ] || return 0
  mark_detected brew

  # Homebrew refuses to run as root: delegate every brew command to a
  # non-root user ($OCS_PKGMGR_BREW_USER, else the owner of the brew
  # executable). Without a usable user the collection is skipped.
  BREW_RUN_USER=""
  if [ "$(id -u)" -eq 0 ]; then
    local u="${OCS_PKGMGR_BREW_USER:-}"
    if [ -z "$u" ]; then
      u=$(stat -c %U "$BREW_BIN" 2>/dev/null)
    fi
    if [ -z "$u" ] || [ "$u" = "root" ]; then
      log "brew: running as root and no usable non-root user found (set OCS_PKGMGR_BREW_USER)"
      MGR_AVAILABLE[brew]=0
      add_error "brew requires a non-root user (set OCS_PKGMGR_BREW_USER) - collection skipped"
      return 1
    fi
    if ! command -v runuser >/dev/null 2>&1; then
      log "brew: runuser not found - cannot delegate to user '$u'"
      MGR_AVAILABLE[brew]=0
      add_error "brew: runuser not found - cannot delegate to user '$u' (set OCS_PKGMGR_BREW_USER)"
      return 1
    fi
    BREW_RUN_USER=$u
    log "brew: running as root - delegating brew commands to user '$u'"
  fi

  log "brew: collecting installed formulae and casks"
  local out rc line pkg ver src tap avail upg

  AVAIL=()

  # per-formula origin (tap): ONE extra brew info call, parsed with python3
  # (json). On any failure - no python3, bad JSON, non-zero exit - every
  # formula keeps the generic "homebrew" source; casks always keep "cask".
  BREW_TAP=()
  if command -v python3 >/dev/null 2>&1; then
    out=$(brew_call info --json=v2 --installed); rc=$?
    if [ $rc -eq 0 ] && [ -n "$out" ]; then
      while IFS=$'\t' read -r pkg tap; do
        [ -n "$pkg" ] && [ -n "$tap" ] && BREW_TAP[$pkg]=$tap
      done <<<"$(printf '%s' "$out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for f in data.get("formulae", []):
    names = f.get("name") or []
    tap = f.get("tap") or ""
    if names and tap:
        print(names[0] + "\t" + tap)
' 2>/dev/null)"
    else
      log "brew: brew info --json=v2 --installed unavailable - formulae keep source=homebrew"
    fi
  else
    log "brew: python3 not found - formula taps unavailable, source stays homebrew"
  fi

  # pending upgrades: "name (installed -> available)"
  out=$(brew_call outdated --verbose --greedy); rc=$?
  if [ $rc -gt 1 ]; then
    add_error "brew outdated failed (exit $rc)"
  else
    while read -r pkg line; do
      [ -n "$pkg" ] || continue
      avail=$(printf '%s' "$line" | sed -n 's/.*->[[:space:]]*\([^)]*\).*/\1/p')
      [ -n "$avail" ] || continue
      AVAIL[$pkg]=$avail
    done <<<"$out"
  fi

  # installed formulae: "name version [version2 ...]" - first version wins
  out=$(brew_call list --versions); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "brew list --versions failed (exit $rc)"
  else
    while read -r pkg ver; do
      [ -n "$pkg" ] || continue
      avail=""; upg=0
      if [ -n "${AVAIL[$pkg]:-}" ]; then avail=${AVAIL[$pkg]}; upg=1; fi
      src="homebrew"
      [ -n "${BREW_TAP[$pkg]:-}" ] && src=${BREW_TAP[$pkg]}   # tap, e.g. homebrew/core
      add_row "$pkg" "$pkg" "$ver" "$avail" "$upg" "$src" "brew" "machine"
    done <<<"$out"
  fi

  # installed casks: same "name version" format
  out=$(brew_call list --cask --versions); rc=$?
  if [ $rc -ne 0 ]; then
    add_error "brew list --cask --versions failed (exit $rc)"
  else
    while read -r pkg ver; do
      [ -n "$pkg" ] || continue
      avail=""; upg=0
      if [ -n "${AVAIL[$pkg]:-}" ]; then avail=${AVAIL[$pkg]}; upg=1; fi
      add_row "$pkg" "$pkg" "$ver" "$avail" "$upg" "cask" "brew" "machine"
    done <<<"$out"
  fi
  return 0
}

read_manager_version() { # manager; populates MGR_VERSION and reports real failures
  local m=$1 out rc v=""
  [ "${MGR_AVAILABLE[$m]:-0}" -eq 1 ] || return 0
  case "$m" in
    apt)
      command -v apt-get >/dev/null 2>&1 || return 0
      out=$(pm_run apt-get --version); rc=$?
      ;;
    apk) out=$(pm_run apk --version); rc=$? ;;
    dnf) out=$(pm_run dnf --version); rc=$? ;;
    pacman) out=$(pm_run pacman --version); rc=$? ;;
    pkg) out=$(pm_run pkg --version); rc=$? ;;
    flatpak) out=$(pm_run flatpak --version); rc=$? ;;
    snap) out=$(pm_run snap version); rc=$? ;;
    nix)
      if [ -n "$NIX_BIN" ]; then
        out=$(pm_run "$NIX_BIN" --version); rc=$?
      elif [ -n "$NIX_ENV_BIN" ]; then
        out=$(pm_run "$NIX_ENV_BIN" --version); rc=$?
      else
        return 0
      fi
      ;;
    brew)
      out=$(brew_call --version); rc=$?
      if [ $rc -eq 0 ]; then
        v=$(printf '%s\n' "$out" | head -n 1)
      fi
      ;;
    *) return 0 ;;
  esac
  if [ $rc -ne 0 ]; then
    add_manager_error "$m" "$m version query failed (exit $rc)"
    return 0
  fi
  if [ "$m" != "brew" ]; then
    v=$(extract_version "$out")
  fi
  MGR_VERSION[$m]=$v
}

resolve_pm_state() {
  local m primary=""
  PM_AVAILABLE=0
  PM_VERSION=""
  # Read each detected manager once.  The legacy pm_version still comes from
  # the primary manager (apt > apk > dnf > pacman > pkg > flatpak > snap > nix > brew),
  # while manager_version retains the per-provider value on every row.
  for m in apt apk dnf pacman pkg flatpak snap nix brew; do
    [ "${MGR_DETECTED[$m]:-0}" -eq 1 ] || continue
    [ "${MGR_AVAILABLE[$m]:-0}" -eq 1 ] && PM_AVAILABLE=1
    [ -n "$primary" ] || primary=$m
    read_manager_version "$m"
  done
  if [ -n "$primary" ]; then
    PM_VERSION="${MGR_VERSION[$primary]:-}"
  fi
  log "machine state: pm_available=$PM_AVAILABLE pm_version='$PM_VERSION' error='$PM_ERROR'"
}

emit_manager_state_rows() {
  local m
  if [ "$SCAN_AMBIGUOUS" -eq 0 ] && [ "$SCAN_PARTIAL" -eq 0 ]; then
    # A complete sweep represents every supported provider, but package rows
    # already carry manager_* state.  Add an empty row only when that provider
    # has no package rows; this avoids redundant states and still represents
    # removed providers with manager_available=false.
    for m in apt apk dnf pacman pkg flatpak snap nix brew; do
      if [ "${MGR_ROWS[$m]:-0}" -eq 0 ]; then
        add_state_row "$m"
      fi
    done
  else
    # On a partial/ambiguous sweep, report only providers actually detected;
    # never turn "not probed successfully" into "not installed".  Detected
    # providers with package rows already carry their precise manager_error.
    for m in apt apk dnf pacman pkg flatpak snap nix brew; do
      [ "${MGR_DETECTED[$m]:-0}" -eq 1 ] || continue
      if [ "${MGR_ROWS[$m]:-0}" -eq 0 ]; then
        add_state_row "$m"
      fi
    done
    if [ ${#ROW_ID[@]} -eq 0 ]; then
      add_state_row ""
    fi
  fi
}

# -------------------------------------------------------------- JSON output

json_escape() { # manual escaping fallback (no python3 on the machine)
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/ }
  s=${s//$'\n'/ }
  s=${s//$'\r'/ }
  printf '%s' "$s" | tr -d '\000-\037'
}

row_manager_available() {
  local m=$1
  if [ -n "$m" ]; then printf '%s' "${MGR_AVAILABLE[$m]:-0}"; else printf '0'; fi
}
row_manager_version() {
  local m=$1
  if [ -n "$m" ]; then printf '%s' "${MGR_VERSION[$m]:-}"; fi
}
row_manager_error() {
  local m=$1
  if [ -n "$m" ]; then printf '%s' "${MGR_ERROR[$m]:-}"; else printf '%s' "$PM_ERROR"; fi
}

OUT_JSON="[" JSON_ROW_SEEN=0
append_manual_row() { # id name version avail upg src mgr scope
  local id=$1 name=$2 ver=$3 avail=$4 upg=$5 src=$6 mgr=$7 scope=$8
  local bool_pma="false" bool_upg="false" bool_mma="false"
  local mversion merror
  mversion=$(row_manager_version "$mgr")
  merror=$(row_manager_error "$mgr")
  [ "$PM_AVAILABLE" -eq 1 ] && bool_pma="true"
  [ "$upg" = "1" ] && bool_upg="true"
  [ "$(row_manager_available "$mgr")" = "1" ] && bool_mma="true"
  if [ $JSON_ROW_SEEN -eq 1 ]; then OUT_JSON+=","; fi
  JSON_ROW_SEEN=1
  OUT_JSON+="{\"id\":\"$(json_escape "$id")\",\"name\":\"$(json_escape "$name")\""
  OUT_JSON+=",\"version\":\"$(json_escape "$ver")\",\"available_version\":\"$(json_escape "$avail")\""
  OUT_JSON+=",\"is_upgradable\":$bool_upg,\"source\":\"$(json_escape "$src")\""
  OUT_JSON+=",\"manager\":\"$(json_escape "$mgr")\",\"scope\":\"$(json_escape "$scope")\""
  OUT_JSON+=",\"pm_available\":$bool_pma,\"pm_version\":\"$(json_escape "$PM_VERSION")\""
  OUT_JSON+=",\"error\":\"$(json_escape "$PM_ERROR")\""
  OUT_JSON+=",\"manager_available\":$bool_mma,\"manager_version\":\"$(json_escape "$mversion")\""
  OUT_JSON+=",\"manager_error\":\"$(json_escape "$merror")\"}"
}

manual_emit() {
  OUT_JSON="[" JSON_ROW_SEEN=0
  local i
  if [ ${#ROW_ID[@]} -eq 0 ]; then
    append_manual_row "" "" "" "" "0" "" "" ""
  else
    for i in "${!ROW_ID[@]}"; do
      append_manual_row "${ROW_ID[$i]}" "${ROW_NAME[$i]}" "${ROW_VERSION[$i]}" \
        "${ROW_AVAIL[$i]}" "${ROW_UPG[$i]}" "${ROW_SOURCE[$i]}" \
        "${ROW_MANAGER[$i]}" "${ROW_SCOPE[$i]}"
    done
  fi
  printf '%s]\n' "$OUT_JSON"
}

python3_emit() { # rows are fed as TSV; first line = machine state
  local feed=("$PM_AVAILABLE"$'\t'"$PM_VERSION"$'\t'"$PM_ERROR")
  local i m
  for i in "${!ROW_ID[@]}"; do
    m=${ROW_MANAGER[$i]}
    feed+=("${ROW_ID[$i]}"$'\t'"${ROW_NAME[$i]}"$'\t'"${ROW_VERSION[$i]}"$'\t'\
"${ROW_AVAIL[$i]}"$'\t'"${ROW_UPG[$i]}"$'\t'"${ROW_SOURCE[$i]}"$'\t'\
"${ROW_MANAGER[$i]}"$'\t'"${ROW_SCOPE[$i]}"$'\t'\
"$(row_manager_available "$m")"$'\t'"$(row_manager_version "$m")"$'\t'"$(row_manager_error "$m")")
  done
  printf '%s\n' "${feed[@]}" | python3 -c '
import json, sys

lines = sys.stdin.read().splitlines()
head = (lines[0].split("\t") + ["", ""])[:3] if lines else ["0", "", ""]
pm_available = head[0] == "1"
pm_version = head[1]
pm_error = head[2]

def make_row(fields):
    fields = (fields + [""] * 11)[:11]
    if not fields[6] and not fields[10]:
        fields[10] = pm_error
    return {
        "id": fields[0],
        "name": fields[1],
        "version": fields[2],
        "available_version": fields[3],
        "is_upgradable": fields[4] == "1",
        "source": fields[5],
        "manager": fields[6],
        "scope": fields[7],
        "pm_available": pm_available,
        "pm_version": pm_version,
        "error": pm_error,
        "manager_available": fields[8] == "1",
        "manager_version": fields[9],
        "manager_error": fields[10],
    }

rows = [make_row([])] if len(lines) < 2 else [make_row(l.split("\t")) for l in lines[1:]]
sys.stdout.write(json.dumps(rows, separators=(",", ":")) + "\n")
' 2>&3
}

build_json() {
  local j
  if command -v python3 >/dev/null 2>&1; then
    if j=$(python3_emit); then
      printf '%s\n' "$j"
      return 0
    fi
    log "warning: python3 JSON assembly failed - falling back to manual escaping"
  fi
  manual_emit
}

# --------------------------------------------------------------- cache safety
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
    # Only caches written by the complete-scan schema are authoritative.
    # A provider may be represented by package rows or by one state-only row;
    # either way at least one row must carry valid manager_* fields.
    managers = {'apt', 'apk', 'dnf', 'pacman', 'pkg', 'flatpak', 'snap', 'nix', 'brew'}
    for manager in managers:
        represented = [r for r in rows if r.get('manager') == manager]
        assert represented
        assert any(isinstance(r.get('manager_available'), bool) and
                   isinstance(r.get('manager_version'), str) and
                   isinstance(r.get('manager_error'), str) for r in represented)
except Exception:
    raise SystemExit(1)
PY
}

json_is_valid() {
  command -v python3 >/dev/null 2>&1 || return 1
  printf '%s\n' "$1" | python3 -c 'import json,sys; r=json.load(sys.stdin); assert isinstance(r,list) and r' 2>&3
}

cleanup_collector() {
  [ -z "$CACHE_TMP" ] || rm -f "$CACHE_TMP" 2>/dev/null
  [ -z "$WATCHDOG_DIR" ] || rm -rf "$WATCHDOG_DIR" 2>/dev/null
}
trap cleanup_collector EXIT

# --------------------------------------------------------------------- main

log "=== pkgmgr collector start (pid $$) ==="

# cache hit? (file mtime younger than 24h)
if [ "$NO_CACHE" -eq 0 ] && [ -f "$CACHE_FILE" ]; then
  if [ -n "$(find "$CACHE_FILE" -mmin -"$CACHE_MAX_AGE_MIN" -print 2>/dev/null)" ] && cache_is_usable; then
    log "cache hit: $CACHE_FILE (age < 24h)"
    cat "$CACHE_FILE"
    exit 0
  fi
  log "cache stale, invalid, or non-authoritative: $CACHE_FILE"
fi

collect_apt
collect_apk
collect_pacman
collect_flatpak
collect_snap
collect_nix
collect_dnf
collect_pkg
collect_brew
resolve_pm_state
emit_manager_state_rows

JSON="$(build_json)"

# Cache only a complete, unambiguous, successful scan.  The temporary file is
# unique and lives beside the destination, so concurrent collectors never
# share a temp name and mv(3) remains an atomic same-filesystem replacement.
if [ "$SCAN_CACHEABLE" -eq 1 ] && [ "$SCAN_AMBIGUOUS" -eq 0 ] && [ "$SCAN_PARTIAL" -eq 0 ] && [ -z "$PM_ERROR" ] && json_is_valid "$JSON"; then
  if [ -e "$CACHE_DIR" ] || [ -L "$CACHE_DIR" ]; then
    secure_dir "$CACHE_DIR" || log "warning: unsafe cache dir $CACHE_DIR - scan not cached"
  else
    mkdir -p "$CACHE_DIR" 2>/dev/null && secure_dir "$CACHE_DIR" || log "warning: cannot create safe cache dir $CACHE_DIR - scan not cached"
  fi
  if secure_dir "$CACHE_DIR" 2>/dev/null; then
    CACHE_TMP=$(mktemp "$CACHE_DIR/.last-scan.json.XXXXXX" 2>/dev/null) || CACHE_TMP=""
    if [ -n "$CACHE_TMP" ] && printf '%s\n' "$JSON" >"$CACHE_TMP" 2>/dev/null && mv -f "$CACHE_TMP" "$CACHE_FILE" 2>/dev/null; then
      CACHE_TMP=""
      log "scan cached to $CACHE_FILE"
    else
      [ -z "$CACHE_TMP" ] || rm -f "$CACHE_TMP" 2>/dev/null
      CACHE_TMP=""
      log "warning: cannot write cache file $CACHE_FILE"
    fi
  fi
else
  log "scan failed, ambiguous, or invalid - result intentionally not cached"
fi

# single-line JSON array on stdout - the only stdout write of this script
printf '%s\n' "$JSON"
exit 0
