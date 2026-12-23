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
# (apt > dnf > pacman > pkg > flatpak > snap > brew).
#
# Supported managers: apt, pacman (incl. AUR builds via yay), flatpak, snap,
# dnf (beta), pkg (beta), brew (Homebrew-on-Linux/Linuxbrew). A manager that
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
# Cache: /var/lib/ocs-pkgmgr/last-scan.json (env PKG_CACHE_DIR overrides the
# directory), refreshed at most once per day (file mtime); --no-cache forces
# a fresh scan. On a cache hit the cached content is printed verbatim.
# Log:  /var/log/ocs-pkgmgr-collector.log (env PKG_LOG_DIR overrides the
# directory); if the log cannot be opened, diagnostics are discarded.
#
# JSON assembly prefers python3 (safe escaping); without python3 a manual
# escaping fallback is used, so the managed machine does not need python3.

set -u

CACHE_DIR="${PKG_CACHE_DIR:-/var/lib/ocs-pkgmgr}"
LOG_DIR="${PKG_LOG_DIR:-/var/log}"
CACHE_FILE="$CACHE_DIR/last-scan.json"
LOG_FILE="$LOG_DIR/ocs-pkgmgr-collector.log"
SCAN_TIMEOUT=120         # seconds per package-manager invocation
CACHE_MAX_AGE_MIN=1440   # minutes = 24h

# ------------------------------------------------------------------ logging
# fd 3 = log file (or /dev/null); fd 2 is silenced so nothing can ever leak
# to the agent.
if ! exec 3>>"$LOG_FILE" 2>/dev/null; then
  exec 3>>/dev/null 2>/dev/null
fi

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&3; }

# every package-manager call goes through coreutils `timeout`
TIMEOUT_CMD=(timeout "$SCAN_TIMEOUT")
if ! command -v timeout >/dev/null 2>&1; then
  TIMEOUT_CMD=()
  log "warning: coreutils timeout not found - running package managers without a timeout"
fi

pm_run() { # stdout captured by the caller, stderr -> log
  if [ ${#TIMEOUT_CMD[@]} -gt 0 ]; then
    "${TIMEOUT_CMD[@]}" "$@" 2>&3
  else
    "$@" 2>&3
  fi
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
PM_AVAILABLE=0
PM_VERSION=""
PM_ERROR=""
DETECTED_APT=0 DETECTED_PACMAN=0 DETECTED_FLATPAK=0 DETECTED_SNAP=0
DETECTED_DNF=0 DETECTED_PKG=0 DETECTED_BREW=0
BREW_BIN="" BREW_RUN_USER=""

add_row() { # id name version available_version is_upgradable source manager scope
  ROW_ID+=("$1"); ROW_NAME+=("$2"); ROW_VERSION+=("$3"); ROW_AVAIL+=("$4")
  ROW_UPG+=("$5"); ROW_SOURCE+=("$6"); ROW_MANAGER+=("$7"); ROW_SCOPE+=("$8")
}

add_error() {
  if [ -n "$PM_ERROR" ]; then PM_ERROR="$PM_ERROR; $1"; else PM_ERROR="$1"; fi
  log "error: $1"
}

extract_version() { # first version-like token of the first non-empty
                    # line ("Pacman v6.1.0 ..." -> "6.1.0"; pacman >= 7
                    # prints a blank line before the version banner)
  printf '%s\n' "$1" | awk '
    /^[[:space:]]*$/ { next }
    {
      for (i = 1; i <= NF; i++) {
        t = $i; sub(/^v/, "", t)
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
  DETECTED_APT=1
  log "apt: collecting installed packages (dpkg)"
  local out rc line pkg ver src avail upg p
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
  return 0
}

collect_pacman() {
  command -v pacman >/dev/null 2>&1 || return 0
  DETECTED_PACMAN=1
  log "pacman: collecting installed packages"
  local out rc line pkg ver src repo avail upg aur_src="local"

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
  return 0
}

flatpak_table() { # normalize flatpak --columns output to id\tname\tversion\torigin
  printf '%s\n' "$1" | awk -F'\t' '
    NF >= 2 { print $1 "\t" $2 "\t" $3 "\t" $4; next }
    { n = split($0, f, / {2,}/); if (n >= 2) print f[1] "\t" f[2] "\t" f[3] "\t" f[4] }
  '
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
  DETECTED_FLATPAK=1
  log "flatpak: collecting installed apps"
  local out rc id name ver origin

  AVAIL=()

  # pending updates: lines like "  1.)  org.mozilla.firefox  x86_64 ..."
  # (--no-deploy --no-pull is a check-only invocation: it lists updates
  # without downloading or deploying anything; --dry-run was removed in
  # flatpak 1.16+)
  out=$(pm_run flatpak update --app --no-deploy --no-pull); rc=$?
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
    while IFS=$'\t' read -r id name ver origin; do
      [ -n "$id" ] || continue
      SEEN[$id]=1
      emit_flatpak_row "$id" "$name" "$ver" "$origin" "machine"
    done < <(flatpak_table "$out")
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
  DETECTED_SNAP=1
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
    # skip the snapd infrastructure snaps
    case "$name" in
      core|core*|bare|snapd|snapd*|gnome-*)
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

collect_dnf() {
  command -v dnf >/dev/null 2>&1 || return 0
  DETECTED_DNF=1
  log "dnf (beta): collecting installed packages"
  local out rc name ver repo src avail upg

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
  return 0
}

collect_pkg() {
  command -v pkg >/dev/null 2>&1 || return 0
  DETECTED_PKG=1
  log "pkg (beta): collecting installed packages"
  local out rc line name ver origin src avail upg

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
  while IFS=$'\t' read -r name ver origin; do
    [ -n "$name" ] || continue
    [ -n "$ver" ] || continue
    src="repo"
    [ -n "$origin" ] && src=$origin
    avail=""; upg=0
    if [ -n "${AVAIL[$name]:-}" ]; then avail=${AVAIL[$name]}; upg=1; fi
    add_row "$name" "$name" "$ver" "$avail" "$upg" "$src" "pkg" "machine"
  done <<<"$out"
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
      add_error "brew requires a non-root user (set OCS_PKGMGR_BREW_USER) - collection skipped"
      return 1
    fi
    if ! command -v runuser >/dev/null 2>&1; then
      log "brew: runuser not found - cannot delegate to user '$u'"
      add_error "brew: runuser not found - cannot delegate to user '$u' (set OCS_PKGMGR_BREW_USER)"
      return 1
    fi
    BREW_RUN_USER=$u
    log "brew: running as root - delegating brew commands to user '$u'"
  fi

  DETECTED_BREW=1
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
      case "$pkg" in *[!a-zA-Z0-9@._+-]*) continue ;; esac   # noise, not rows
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
      case "$pkg" in *[!a-zA-Z0-9@._+-]*) continue ;; esac
      avail=""; upg=0
      if [ -n "${AVAIL[$pkg]:-}" ]; then avail=${AVAIL[$pkg]}; upg=1; fi
      add_row "$pkg" "$pkg" "$ver" "$avail" "$upg" "cask" "brew" "machine"
    done <<<"$out"
  fi
  return 0
}

resolve_pm_state() {
  PM_AVAILABLE=0
  [ $DETECTED_APT -eq 1 ] && PM_AVAILABLE=1
  [ $DETECTED_PACMAN -eq 1 ] && PM_AVAILABLE=1
  [ $DETECTED_FLATPAK -eq 1 ] && PM_AVAILABLE=1
  [ $DETECTED_SNAP -eq 1 ] && PM_AVAILABLE=1
  [ $DETECTED_DNF -eq 1 ] && PM_AVAILABLE=1
  [ $DETECTED_PKG -eq 1 ] && PM_AVAILABLE=1
  [ $DETECTED_BREW -eq 1 ] && PM_AVAILABLE=1

  # pm_version from the PRIMARY manager:
  # apt > dnf > pacman > pkg > flatpak > snap > brew
  local out
  PM_VERSION=""
  if [ $DETECTED_APT -eq 1 ]; then
    command -v apt-get >/dev/null 2>&1 && out=$(pm_run apt-get --version) \
      && PM_VERSION=$(extract_version "$out")
  elif [ $DETECTED_DNF -eq 1 ]; then
    out=$(pm_run dnf --version) && PM_VERSION=$(extract_version "$out")
  elif [ $DETECTED_PACMAN -eq 1 ]; then
    out=$(pm_run pacman --version) && PM_VERSION=$(extract_version "$out")
  elif [ $DETECTED_PKG -eq 1 ]; then
    out=$(pm_run pkg --version) && PM_VERSION=$(extract_version "$out")
  elif [ $DETECTED_FLATPAK -eq 1 ]; then
    out=$(pm_run flatpak --version) && PM_VERSION=$(extract_version "$out")
  elif [ $DETECTED_SNAP -eq 1 ]; then
    out=$(pm_run snap version) && PM_VERSION=$(extract_version "$out")
  elif [ $DETECTED_BREW -eq 1 ]; then
    # first line of brew --version, e.g. "Homebrew 4.2.21"
    out=$(brew_call --version) && PM_VERSION=$(printf '%s\n' "$out" | head -n 1)
  fi
  log "machine state: pm_available=$PM_AVAILABLE pm_version='$PM_VERSION' error='$PM_ERROR'"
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

OUT_JSON="[" JSON_ROW_SEEN=0
append_manual_row() { # id name version avail upg src mgr scope
  local id=$1 name=$2 ver=$3 avail=$4 upg=$5 src=$6 mgr=$7 scope=$8
  local bool_pma="false" bool_upg="false"
  [ $PM_AVAILABLE -eq 1 ] && bool_pma="true"
  [ "$upg" = "1" ] && bool_upg="true"
  if [ $JSON_ROW_SEEN -eq 1 ]; then OUT_JSON+=","; fi
  JSON_ROW_SEEN=1
  OUT_JSON+="{\"id\":\"$(json_escape "$id")\",\"name\":\"$(json_escape "$name")\""
  OUT_JSON+=",\"version\":\"$(json_escape "$ver")\",\"available_version\":\"$(json_escape "$avail")\""
  OUT_JSON+=",\"is_upgradable\":$bool_upg,\"source\":\"$(json_escape "$src")\""
  OUT_JSON+=",\"manager\":\"$(json_escape "$mgr")\",\"scope\":\"$(json_escape "$scope")\""
  OUT_JSON+=",\"pm_available\":$bool_pma,\"pm_version\":\"$(json_escape "$PM_VERSION")\""
  OUT_JSON+=",\"error\":\"$(json_escape "$PM_ERROR")\"}"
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
  local i
  for i in "${!ROW_ID[@]}"; do
    feed+=("${ROW_ID[$i]}"$'\t'"${ROW_NAME[$i]}"$'\t'"${ROW_VERSION[$i]}"$'\t'\
"${ROW_AVAIL[$i]}"$'\t'"${ROW_UPG[$i]}"$'\t'"${ROW_SOURCE[$i]}"$'\t'\
"${ROW_MANAGER[$i]}"$'\t'"${ROW_SCOPE[$i]}")
  done
  printf '%s\n' "${feed[@]}" | python3 -c '
import json, sys

lines = sys.stdin.read().splitlines()
head = (lines[0].split("\t") + ["", ""])[:3] if lines else ["0", "", ""]
pm_available = head[0] == "1"
pm_version = head[1]
pm_error = head[2]

def make_row(fields):
    fields = (fields + [""] * 8)[:8]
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

# --------------------------------------------------------------------- main

log "=== pkgmgr collector start (pid $$) ==="

# cache hit? (file mtime younger than 24h)
if [ "$NO_CACHE" -eq 0 ] && [ -f "$CACHE_FILE" ]; then
  if [ -n "$(find "$CACHE_FILE" -mmin -"$CACHE_MAX_AGE_MIN" -print 2>/dev/null)" ]; then
    log "cache hit: $CACHE_FILE (age < 24h)"
    cat "$CACHE_FILE"
    exit 0
  fi
  log "cache stale: $CACHE_FILE"
fi

collect_apt
collect_pacman
collect_flatpak
collect_snap
collect_dnf
collect_pkg
collect_brew
resolve_pm_state

JSON="$(build_json)"

# cache the scan (best effort; failure is logged, never fatal). The write
# is ATOMIC: write to a temp file first, then mv -f it over the cache file,
# so a killed collector never leaves truncated JSON behind (which would be
# served for the next 24h).
if mkdir -p "$CACHE_DIR" 2>/dev/null; then
  if printf '%s\n' "$JSON" > "$CACHE_FILE.tmp" 2>/dev/null && mv -f "$CACHE_FILE.tmp" "$CACHE_FILE" 2>/dev/null; then
    log "scan cached to $CACHE_FILE"
  else
    rm -f "$CACHE_FILE.tmp" 2>/dev/null
    log "warning: cannot write cache file $CACHE_FILE"
  fi
else
  log "warning: cannot create cache dir $CACHE_DIR - scan not cached"
fi

# single-line JSON array on stdout - the only stdout write of this script
printf '%s\n' "$JSON"
exit 0
