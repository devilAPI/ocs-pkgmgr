#!/bin/bash
# repo-add.sh - repository registration script for the OCS Inventory v3
# pkgmgr extension (Linux).
#
# A deployment package STOREs this script at /usr/local/lib/ocs-pkgmgr/
# together with a repository definition JSON (pkgmgr-repo-<name>.json) and
# EXECs it with the definition file path:
#
#   /bin/bash repo-add.sh pkgmgr-repo-<name>.json
#
# Definition JSON (same keys on both OS):
#   {"name": "myrepo", "manager": "apt", "url": "https://...",
#    "key_url": "https://...", "suite": "trixie",
#    "components": "main contrib", "extra_args": "",
#    "override": false}
# key_url / suite / components / extra_args may be empty or missing;
# override (boolean, default false) re-registers a repository that is
# already present on the machine. WITHOUT override the script never
# touches an existing configuration: when the repo is already
# registered - via pkgmgr's own file OR any foreign configuration
# containing the same URL (e.g. a hand-set-up monitoring repo) - it
# logs "already registered" and exits 0 without writing anything.
# With override, pkgmgr rewrites ITS OWN namespaced file only; a
# foreign configuration is still never touched (logged instead).
#
# Managers:
#   apt     /etc/apt/sources.list.d/pkgmgr-<name>.list (signed-by keyring
#           /usr/share/keyrings/pkgmgr-<name>.gpg when key_url is set),
#           then apt-get update. The key is fetched into a temp file
#           FIRST; keyring + list are installed atomically (temp file +
#           rename) and a failed fetch/write/refresh rolls back to the
#           previous working configuration.
#   pacman  /etc/pacman.d/pkgmgr-<name>.conf PLUS an idempotent
#           "Include = <conf>" line maintained in /etc/pacman.conf
#           (pacman does NOT auto-read /etc/pacman.d/*.conf - without the
#           Include the section is dead config). The signing key is
#           imported, locally signed and VERIFIED via pacman-key before
#           any config is exposed; every config update is atomic with
#           rollback to the previous working key/config on failure.
#           "pacman -Sy" is NEVER run on its own (partial-upgrade risk).
#           PRECONDITION: until a FULL upgrade (pacman -Syu) runs on the
#           machine, sync databases stay stale and packages from the new
#           repo remain invisible to pacman -Si/-S - that full upgrade is
#           an explicit operator action, never performed by this script.
#   dnf     /etc/yum.repos.d/pkgmgr-<name>.repo (gpgcheck=1 + gpgkey when
#           key_url is set), then dnf -q makecache; atomic write with
#           rollback on failure.
#   flatpak flatpak remote-add --if-not-exists <name> <url> [extra_args].
#           Existing remotes are compared by NAME *and* URL. Ownership is
#           tracked in $PKG_STATE_DIR/flatpak-remotes.tsv (remotes pkgmgr
#           added itself): a same-name remote pkgmgr cannot prove is its
#           own is never modified - same URL logs "foreign" and exits 0,
#           a different URL fails closed (exit 1) even with override.
#
# Idempotent: by default an already-registered repository is left
# untouched; with "override": true pkgmgr's own config file is
# rewritten (foreign configurations are never modified). When pkgmgr's
# own file exists but holds a DIFFERENT url than the definition, the
# re-registration is refused with exit 1 unless override is set (a
# server-side url edit must never be silently ignored).
#
# Refresh failures (apt-get update / dnf makecache / flatpak
# remote-add|remote-modify) are NEVER reported as success: they exit 1
# and roll back to the previous working configuration.
#
# Exit codes (hard contract, aligned with repo-add.ps1 on Windows):
#   0   success (repo registered and refresh ok, or already registered)
#   1   failure (key fetch/dearmor/import/verify, config write, manager
#       call, refresh failure, own registration with a different url and
#       no override, ambiguous/foreign flatpak remote, enumeration
#       failure)
#   2   bad input (no python3, unparsable definition, unknown manager,
#       missing/unsafe url or key_url, unsafe suite/components,
#       missing suite for apt, unsafe repository name
#       (only [A-Za-z0-9._-]), unsafe extra_args token)
#
# STDOUT stays EMPTY (the deployment agent captures it); every diagnostic
# goes to stderr and, when writable, to the log file. set -u but
# deliberately NO set -e; every external call is bounded by the portable
# timeout pattern (tmo, 120s) copied from runner.sh. tmo redirects the
# command's stderr to fd 3 (the log file opened at startup, /dev/null
# when unwritable) so an unwritable log can never prevent a command
# from running.

set -u
# Package-manager output parsing must be locale-independent (apt-get/dnf
# messages are translated).  Force the C locale for every child process.
export LC_ALL=C LANG=C

TIMEOUT_SECONDS="${PKG_TIMEOUT_SECONDS:-120}"
KILL_AFTER_SECONDS=5

# system layout (env overrides exist so the fixture tests stay hermetic)
LOG_DIR="${PKG_LOG_DIR:-/var/log}"
LOG_FILE="$LOG_DIR/ocs-pkgmgr-repo-add.log"
APT_SOURCES_DIR="${PKG_APT_DIR:-/etc/apt/sources.list.d}"
APT_MAIN_LIST="${PKG_APT_MAIN_LIST:-/etc/apt/sources.list}"
KEYRINGS_DIR="${PKG_KEYRINGS_DIR:-/usr/share/keyrings}"
PACMAN_CONF_DIR="${PKG_PACMAN_DIR:-/etc/pacman.d}"
PACMAN_MAIN="${PKG_PACMAN_MAIN:-/etc/pacman.conf}"
YUM_REPOS_DIR="${PKG_DNF_DIR:-/etc/yum.repos.d}"
STATE_DIR="${PKG_STATE_DIR:-/var/lib/ocs-pkgmgr}"
FLATPAK_STATE="$STATE_DIR/flatpak-remotes.tsv"

# ------------------------------------------------------------------ logging
# log lines go to stderr (the agent captures stdout only) and, when the log
# directory is writable, to the log file as well (fd 3).
#
# The same hardening as collector.sh/runner.sh: never write through a
# symlink or into a directory another user controls.  An unSAFE log merely
# degrades to /dev/null (this script's contract keeps diagnostics on
# stderr) - it never prevents the registration from running, but it also
# never follows an attacker-positioned path.
secure_dir() {
  local d=$1
  [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || return 1
  [ -z "$(find "$d" -maxdepth 0 -perm /022 -print 2>/dev/null)" ] || return 1
  if [ "$EUID" -eq 0 ]; then
    case "$d" in
      /tmp|/tmp/*|/var/tmp|/var/tmp/*|"${TMPDIR:-/nonexistent}"|"${TMPDIR:-/nonexistent}"/*)
        [ -z "$(find "$d" -maxdepth 0 -perm /077 -print 2>/dev/null)" ] || return 1
        ;;
    esac
  fi
  return 0
}

open_log() {
  if [ -e "$LOG_DIR" ] || [ -L "$LOG_DIR" ]; then
    secure_dir "$LOG_DIR" || return 1
  else
    mkdir -p "$LOG_DIR" 2>/dev/null || return 1
    secure_dir "$LOG_DIR" || return 1
  fi
  # exclusive create, then revalidate: a pre-positioned symlink at the log
  # path is never followed (that candidate is simply not used)
  if [ ! -e "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ]; then
    ( set -C; : >"$LOG_FILE" ) 2>/dev/null || :
  fi
  [ -f "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ] && [ -O "$LOG_FILE" ] || return 1
  chmod 600 "$LOG_FILE" 2>/dev/null
  # The 2>/dev/null must scope to the open attempt only: a bare
  # ``exec 3>>... 2>/dev/null`` would silence the script's stderr forever.
  { exec 3>>"$LOG_FILE"; } 2>/dev/null || return 1
  return 0
}

if ! open_log; then
  exec 3>>/dev/null
fi

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') $*"
  printf '%s\n' "$line" >&2
  printf '%s\n' "$line" >&3 2>/dev/null || true
}

fail() { # fail <code> <message...>: FAILURE log line + exit
  log "FAILURE $2 (exit $1)"
  exit "$1"
}

usage() {
  printf '%s\n' \
    'usage: repo-add.sh <path-to-def.json>' \
    '  registers the repository described by the definition JSON' \
    'env: PKG_LOG_DIR (default /var/log) - log directory override' \
    'env: PKG_STATE_DIR (default /var/lib/ocs-pkgmgr) - ownership state dir' >&2
}

# run under timeout; stderr -> fd 3 (the log file or /dev/null), stdout
# stays with the caller. Using fd 3 instead of re-opening $LOG_FILE means
# an unwritable log file can never prevent the command from running.
# Every command is bounded: coreutils timeout (with -k kill-after) when
# available, otherwise a bash watchdog that TERMinates the command (and
# its children when pkill exists) after the deadline and KILLs it after
# KILL_AFTER_SECONDS. When neither timeout nor sleep exists the script
# refuses to run manager commands at all (checked before any change).
#
# Watchdog details (a leaked pipe here hangs every command substitution):
# - the watchdog runs with stdin/stdout on /dev/null (stderr -> fd3), so
#   it never holds the caller's stdout pipe open - the COMMAND keeps the
#   caller's stdout (derive_fingerprint relies on that)
# - the watchdog runs its sleep in the background and traps TERM/INT to
#   kill that sleep and exit, so terminating the watchdog reaps its
#   current sleep instead of leaving an orphan holding pipes open
tmo() { # tmo <seconds> <command...>
  local secs=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout -k "$KILL_AFTER_SECONDS" "$secs" "$@" 2>&3
    return $?
  fi
  # watchdog fallback (no coreutils timeout)
  local rc=0 pid wd
  "$@" 2>&3 &
  pid=$!
  (
    wd_sleep=""
    trap '[ -n "$wd_sleep" ] && kill "$wd_sleep" 2>/dev/null; exit 0' TERM INT
    sleep "$secs" &
    wd_sleep=$!
    wait "$wd_sleep" 2>/dev/null
    wd_sleep=""
    if command -v pkill >/dev/null 2>&1; then
      pkill -TERM -P "$pid" 2>/dev/null
    fi
    kill -TERM "$pid" 2>/dev/null
    sleep "$KILL_AFTER_SECONDS" &
    wd_sleep=$!
    wait "$wd_sleep" 2>/dev/null
    wd_sleep=""
    if command -v pkill >/dev/null 2>&1; then
      pkill -KILL -P "$pid" 2>/dev/null
    fi
    kill -KILL "$pid" 2>/dev/null
    exit 0
  ) </dev/null >/dev/null 2>&3 &
  wd=$!
  wait "$pid" 2>/dev/null || rc=$?
  kill "$wd" 2>/dev/null
  wait "$wd" 2>/dev/null
  return $rc
}

# ------------------------------------------------- rollback framework
# Every config file a manager is about to replace is snapshotted first
# (rollback_backup). On ANY non-zero exit the EXIT trap restores the
# snapshots (or removes files that did not exist before); on exit 0 the
# snapshots are simply deleted. This makes every manager transactional:
# a failed key fetch, write, include-update or refresh leaves the
# previous working configuration in place.
ROLLBACK_PATHS=()
ROLLBACK_BACKUPS=()
ROLLBACK_ACTIVE=0
ROLLBACK_FAILED=""
TMP_KEY=""

rollback_backup() { # rollback_backup <path>... : snapshot current state
  local p bak
  for p in "$@"; do
    bak=""
    if [ -e "$p" ]; then
      bak="$(mktemp)" || return 1
      cp -a "$p" "$bak" 2>/dev/null || { rm -f "$bak"; return 1; }
    fi
    ROLLBACK_PATHS+=("$p")
    ROLLBACK_BACKUPS+=("$bak")
  done
  ROLLBACK_ACTIVE=1
  return 0
}

rollback_restore() { # restore all snapshots (reverse order); rc 1 when any restore failed
  local i dest bak dir tmp failed=""
  for (( i=${#ROLLBACK_PATHS[@]}-1; i>=0; i-- )); do
    dest="${ROLLBACK_PATHS[$i]}"
    bak="${ROLLBACK_BACKUPS[$i]}"
    if [ -n "$bak" ] && [ -e "$bak" ]; then
      # atomic same-directory restore: temp file + rename over the target
      dir="$(dirname "$dest")"
      tmp="$(mktemp "$dir/.pkgmgr-rollback-XXXXXX" 2>/dev/null)"
      if [ -n "$tmp" ] && cp -a "$bak" "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$dest" 2>/dev/null; then
        rm -f "$bak" 2>/dev/null
      else
        rm -f "$tmp" 2>/dev/null
        # non-atomic fallback (e.g. directory not writable for a temp file)
        if cp -a "$bak" "$dest" 2>/dev/null; then
          rm -f "$bak" 2>/dev/null
        else
          failed="$failed $dest"
        fi
      fi
    else
      # the path did not exist before: remove what we created
      if ! rm -f "$dest" 2>/dev/null; then
        failed="$failed $dest"
      fi
    fi
  done
  ROLLBACK_PATHS=()
  ROLLBACK_BACKUPS=()
  ROLLBACK_ACTIVE=0
  if [ -n "$failed" ]; then
    ROLLBACK_FAILED="$failed"
    return 1
  fi
  return 0
}

rollback_purge() { # success path: delete snapshots without restoring
  local b
  for b in ${ROLLBACK_BACKUPS[@]+"${ROLLBACK_BACKUPS[@]}"}; do
    [ -n "$b" ] && rm -f "$b" 2>/dev/null
  done
  ROLLBACK_PATHS=()
  ROLLBACK_BACKUPS=()
  ROLLBACK_ACTIVE=0
}

cleanup() {
  local rc=$?
  [ -n "$TMP_KEY" ] && rm -f "$TMP_KEY" 2>/dev/null
  if [ "$ROLLBACK_ACTIVE" -eq 1 ] && [ "$rc" -ne 0 ]; then
    if rollback_restore; then
      log "rolled back to the previous working configuration"
    else
      log "WARNING: rollback INCOMPLETE - manual inspection required for:$ROLLBACK_FAILED"
    fi
  else
    rollback_purge
  fi
}
trap cleanup EXIT

# --------------------------------------------------------------------- input
DEF_FILE="${1:-}"
if [ -z "$DEF_FILE" ]; then
  usage
  exit 2
fi
if [ ! -f "$DEF_FILE" ]; then
  # the caller may pass a bare file name; resolve it against the stage
  # dir (the script's own location) before giving up
  SELF_DIR=$(cd "$(dirname "$0")" && pwd)
  if [ -f "$SELF_DIR/$DEF_FILE" ]; then
    DEF_FILE="$SELF_DIR/$DEF_FILE"
  else
    log "definition file not found: $DEF_FILE"
    exit 2
  fi
fi

if ! command -v python3 >/dev/null 2>&1; then
  fail 2 "python3 not found - cannot parse the repository definition"
fi

# python3 parses the definition and emits the fields separated by
# ASCII \x1f (unit separator: a non-whitespace delimiter, so empty fields
# survive the shell handshake - a tab would collapse them in `read`);
# the 8th field is the override flag ("1" or empty)
DEF_RAW="$(tmo "$TIMEOUT_SECONDS" python3 -c '
import json, sys

fields = ("name", "manager", "url", "key_url", "suite", "components",
          "extra_args")
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise ValueError("definition is not a JSON object")
except Exception as exc:
    sys.stderr.write("definition parse error: %s\n" % exc)
    sys.exit(1)
out = []
for key in fields:
    val = data.get(key, "")
    if val is None:
        val = ""
    if not isinstance(val, str):
        sys.stderr.write("definition field %r must be a string\n" % key)
        sys.exit(1)
    if any(ch in val for ch in ("\x1f", "\t", "\n", "\r")):
        sys.stderr.write("definition field %r has control characters\n" % key)
        sys.exit(1)
    out.append(val)
out.append("1" if data.get("override") in (True, 1, "1", "true", "True")
           else "")
sys.stdout.write("\x1f".join(out))
' "$DEF_FILE")" || fail 2 "cannot parse definition file $DEF_FILE"

IFS=$'\x1f' read -r NAME MANAGER URL KEY_URL SUITE COMPONENTS EXTRA_ARGS OVERRIDE \
  <<<"$DEF_RAW"

# the name is used inside file paths: only [A-Za-z0-9._-] is accepted
# (exit 2 = bad input, the same code repo-add.ps1 uses for an unsafe name)
case "$NAME" in
  ''|*[!A-Za-z0-9._-]*)
    log "unsafe repository name '$NAME' (only [A-Za-z0-9._-] allowed)"
    exit 2
    ;;
esac

case "$MANAGER" in
  apt|pacman|dnf|flatpak) ;;
  *) fail 2 "unsupported manager '$MANAGER'" ;;
esac

[ -n "$URL" ] || fail 2 "repository url is missing"

# ---- client-side validation, mirroring PkgRepositorySerializer (the
# server is authoritative; the client rejects bad input before touching
# the system). url/key_url/suite: no whitespace or control characters and
# plain http(s). components/extra_args: space-separated lists, control
# characters (other than the separating space) are rejected.
case "$URL" in
  *[[:space:]]*) fail 2 "repository url contains whitespace: '$URL'" ;;
esac
if printf '%s' "$URL" | grep -q '[[:cntrl:]]'; then
  fail 2 "repository url contains control characters"
fi
case "$URL" in
  http://*|https://*) ;;
  *) fail 2 "repository url must be a plain http(s) url: '$URL'" ;;
esac

if [ -n "$KEY_URL" ]; then
  case "$KEY_URL" in
    *[[:space:]]*) fail 2 "key_url contains whitespace: '$KEY_URL'" ;;
  esac
  if printf '%s' "$KEY_URL" | grep -q '[[:cntrl:]]'; then
    fail 2 "key_url contains control characters"
  fi
  case "$KEY_URL" in
    http://*|https://*) ;;
    *) fail 2 "key_url must be a plain http(s) url: '$KEY_URL'" ;;
  esac
fi

if [ -n "$SUITE" ]; then
  case "$SUITE" in
    *[[:space:]]*) fail 2 "suite contains whitespace: '$SUITE'" ;;
  esac
  if printf '%s' "$SUITE" | grep -q '[[:cntrl:]]'; then
    fail 2 "suite contains control characters"
  fi
fi
if [ "$MANAGER" = "apt" ] && [ -z "$SUITE" ]; then
  fail 2 "suite is required for apt repositories"
fi

if [ -n "$COMPONENTS" ] && printf '%s' "$COMPONENTS" | grep -q '[[:cntrl:]]'; then
  fail 2 "components contains control characters (only spaces may separate components)"
fi

# extra_args is word-split into manager CLIs (flatpak remote-add /
# remote-modify): every token must be a plain --flag or --key=value token.
# Anything else is an injection channel and aborts with exit 2.
if [ -n "$EXTRA_ARGS" ]; then
  for tok in $EXTRA_ARGS; do
    if ! printf '%s' "$tok" | grep -Eq '^--[A-Za-z0-9-]+(=[A-Za-z0-9_.:/+=-]*)?$'; then
      fail 2 "unsafe extra_args token '$tok' (only --flag or --key=value tokens are allowed)"
    fi
  done
fi

log "=== pkgmgr repo-add start (pid $$) name=$NAME manager=$MANAGER ==="

# fail BEFORE any change when no bounding primitive exists: manager
# commands must never run untimed
if ! command -v timeout >/dev/null 2>&1 && ! command -v sleep >/dev/null 2>&1; then
  fail 1 "neither 'timeout' nor 'sleep' found - cannot bound manager commands; refusing to run untimed"
fi

# ------------------------------------------------- ownership state (flatpak)
# pkgmgr records every flatpak remote it added itself (name + url) so a
# later run can prove ownership before modifying a same-name remote.
# The state directory is validated with secure_dir before every read or
# write: a state file another user controls could falsely "prove"
# ownership and let a later override re-point a remote pkgmgr never added.
# An unsafe directory fails closed (lookup = unrecorded, record = error,
# which rolls back the remote change).
state_lookup() { # state_lookup <name> -> prints recorded url; rc 1 when absent
  [ -f "$FLATPAK_STATE" ] || return 1
  [ ! -L "$FLATPAK_STATE" ] || return 1
  secure_dir "$STATE_DIR" || return 1
  awk -F'\t' -v n="$1" '$1==n {print $2; f=1; exit} END {if (!f) exit 1}' \
    "$FLATPAK_STATE" 2>/dev/null
}

state_record() { # state_record <name> <url> : atomic upsert; rc 1 on error
  if [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ]; then
    secure_dir "$STATE_DIR" || return 1
  else
    mkdir -p "$STATE_DIR" 2>/dev/null || return 1
    secure_dir "$STATE_DIR" || return 1
  fi
  local tmp
  tmp="$(mktemp "$STATE_DIR/.pkgmgr-state-XXXXXX")" || return 1
  {
    [ -f "$FLATPAK_STATE" ] && awk -F'\t' -v n="$1" '$1!=n' "$FLATPAK_STATE"
    printf '%s\t%s\n' "$1" "$2"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$FLATPAK_STATE" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

# ------------------------------------------------- already-registered check
# url_token_in_file URL FILE: rc 0 when the URL appears as a COMPLETE
# whitespace-delimited token (apt "deb ... <url> ...", pacman "Server = <url>")
# or as a "baseurl=<url>" value (dnf .repo files).  A substring of a longer
# URL (https://example.com/repo inside a .../repo2 line) never matches.
url_token_in_file() {
  awk -v u="$1" '
    { for (i = 1; i <= NF; i++) if ($i == u || $i == "baseurl=" u) { found = 1; exit } }
    END { exit found ? 0 : 1 }
  ' "$2" 2>/dev/null
}

# url_in_dir URL DIR EXCLUDE: rc 0 when any file in DIR other than EXCLUDE
# carries the url as a complete token.  grep -rlF is only the candidate
# prefilter; the authoritative check is token-scoped per file.
url_in_dir() {
  local f
  while IFS= read -r f; do
    [ "$f" = "$3" ] && continue
    url_token_in_file "$1" "$f" && return 0
  done < <(grep -rlF -- "$1" "$2" 2>/dev/null)
  return 1
}

# Prints "own" when pkgmgr's config file for this repository exists AND
# carries the definition's url, "own-mismatch" when pkgmgr's own file
# exists but holds a different url (server-side url edits must surface,
# not silently pass), "foreign" when any other configuration references
# the same URL (a hand-set-up repository pkgmgr must never touch),
# "ambiguous" (flatpak only) when a same-name remote with a different
# URL exists but pkgmgr cannot prove ownership, "error" (flatpak only)
# when the existing remotes cannot be enumerated, and nothing when the
# repository is not registered. Reads only; writes nothing.
already_registered() {
  case "$MANAGER" in
    apt)
      if [ -f "$APT_SOURCES_DIR/pkgmgr-$NAME.list" ]; then
        if url_token_in_file "$URL" "$APT_SOURCES_DIR/pkgmgr-$NAME.list"; then
          printf 'own\n'
        else
          printf 'own-mismatch\n'
        fi
        return 0
      fi
      if url_in_dir "$URL" "$APT_SOURCES_DIR" "$APT_SOURCES_DIR/pkgmgr-$NAME.list" \
        || { [ -r "$APT_MAIN_LIST" ] && url_token_in_file "$URL" "$APT_MAIN_LIST"; }; then
        printf 'foreign\n'
      fi
      ;;
    pacman)
      if [ -f "$PACMAN_CONF_DIR/pkgmgr-$NAME.conf" ]; then
        if url_token_in_file "$URL" "$PACMAN_CONF_DIR/pkgmgr-$NAME.conf"; then
          printf 'own\n'
        else
          printf 'own-mismatch\n'
        fi
        return 0
      fi
      if url_in_dir "$URL" "$PACMAN_CONF_DIR" "$PACMAN_CONF_DIR/pkgmgr-$NAME.conf" \
        || { [ -r "$PACMAN_MAIN" ] && url_token_in_file "$URL" "$PACMAN_MAIN"; }; then
        printf 'foreign\n'
      fi
      ;;
    dnf)
      if [ -f "$YUM_REPOS_DIR/pkgmgr-$NAME.repo" ]; then
        if url_token_in_file "$URL" "$YUM_REPOS_DIR/pkgmgr-$NAME.repo"; then
          printf 'own\n'
        else
          printf 'own-mismatch\n'
        fi
        return 0
      fi
      if url_in_dir "$URL" "$YUM_REPOS_DIR" "$YUM_REPOS_DIR/pkgmgr-$NAME.repo"; then
        printf 'foreign\n'
      fi
      ;;
    flatpak)
      # compare NAME *and* URL: `flatpak remotes` lists both columns and
      # both are validated whitespace-free, so $1/$2 are exact.
      local remotes rc rurl recorded
      command -v flatpak >/dev/null 2>&1 || { printf 'error\n'; return 0; }
      remotes="$(tmo "$TIMEOUT_SECONDS" flatpak remotes --columns=name,url)"
      rc=$?
      [ "$rc" -eq 0 ] || { printf 'error\n'; return 0; }
      rurl="$(printf '%s\n' "$remotes" | awk -v n="$NAME" \
        'NR==1 && $1=="Name" {next} $1==n {print $2; exit}')"
      [ -n "$rurl" ] || return 0   # no remote with this name
      recorded="$(state_lookup "$NAME")" || recorded=""
      if [ -n "$recorded" ]; then
        # pkgmgr can prove it added this remote itself
        if [ "$rurl" = "$URL" ]; then printf 'own\n'; else printf 'own-mismatch\n'; fi
      else
        # not recorded as pkgmgr-owned: never modify it
        if [ "$rurl" = "$URL" ]; then printf 'foreign\n'; else printf 'ambiguous\n'; fi
      fi
      ;;
  esac
  return 0
}

REG_STATE="$(already_registered)"
case "$REG_STATE" in
  error)
    fail 1 "cannot enumerate existing $MANAGER configurations - failing closed (nothing was changed)"
    ;;
  ambiguous)
    fail 1 "a flatpak remote named '$NAME' with a different URL exists but pkgmgr cannot prove ownership - refusing to modify it (remove it manually first)"
    ;;
  own-mismatch)
    if [ -z "$OVERRIDE" ]; then
      log "repository '$NAME' registered with a different URL - re-register/override required"
      exit 1
    fi
    ;;
  own|foreign)
    if [ -z "$OVERRIDE" ]; then
      log "repository '$NAME' already registered ($REG_STATE configuration) - leaving the existing configuration untouched (override to replace)"
      exit 0
    fi
    if [ "$REG_STATE" = "foreign" ]; then
      log "repository '$NAME' has a foreign configuration with the same url - pkgmgr never touches it, even with override"
      exit 0
    fi
    ;;
esac
[ -n "$OVERRIDE" ] && log "override requested - re-registering repository '$NAME'"

# ----------------------------------------------------------------- managers

# fetch_dearmor <url> <dest>: curl | gpg --dearmor, bounded, exit 1 on error.
# <dest> must be a temp file - the key material is only installed into its
# final location afterwards, atomically, by the caller.
fetch_dearmor() {
  local url=$1 dest=$2
  command -v curl >/dev/null 2>&1 \
    || fail 1 "curl not found - cannot fetch signing key $url"
  command -v gpg >/dev/null 2>&1 \
    || fail 1 "gpg not found - cannot dearmor signing key $url"
  tmo "$TIMEOUT_SECONDS" curl -fsSL "$url" \
    | tmo "$TIMEOUT_SECONDS" gpg --dearmor >"$dest"
  # both pipeline members must succeed (PIPESTATUS, not just the last one);
  # snapshotted at once - PIPESTATUS is reset by every command, including
  # the [ tests below
  local -a rcs=("${PIPESTATUS[@]}")
  if [ "${rcs[0]}" -ne 0 ] || [ "${rcs[1]}" -ne 0 ]; then
    fail 1 "signing key fetch/dearmor failed for $url (curl exit ${rcs[0]}, gpg exit ${rcs[1]})"
  fi
  log "signing key fetched and dearmored: $url -> $dest"
}

repo_apt() {
  mkdir -p "$APT_SOURCES_DIR" 2>/dev/null \
    || fail 1 "cannot create apt sources dir $APT_SOURCES_DIR"
  local list="$APT_SOURCES_DIR/pkgmgr-$NAME.list"
  local keyring="$KEYRINGS_DIR/pkgmgr-$NAME.gpg"
  local line tmp_list tmp_key

  # phase 1: key material first, into a temp file - nothing is exposed
  # yet, so a failed fetch leaves the previous keyring/list untouched
  if [ -n "$KEY_URL" ]; then
    mkdir -p "$KEYRINGS_DIR" 2>/dev/null \
      || fail 1 "cannot create keyrings dir $KEYRINGS_DIR"
    TMP_KEY="$(mktemp)" || fail 1 "mktemp failed"
    fetch_dearmor "$KEY_URL" "$TMP_KEY"
    line="deb [signed-by=$keyring] $URL $SUITE $COMPONENTS"
  else
    line="deb $URL $SUITE $COMPONENTS"
  fi

  # phase 2: snapshot the previous state, then install atomically
  # (temp file in the target directory + rename)
  local -a targets=("$list")
  if [ -n "$KEY_URL" ]; then targets+=("$keyring"); fi
  rollback_backup "${targets[@]}" \
    || fail 1 "cannot back up the previous apt configuration"
  tmp_list="$(mktemp "$APT_SOURCES_DIR/.pkgmgr-list-XXXXXX")" \
    || fail 1 "cannot create a temp file in $APT_SOURCES_DIR"
  if ! printf '%s\n' "$line" >"$tmp_list" 2>/dev/null; then
    rm -f "$tmp_list"
    fail 1 "cannot write the new sources list"
  fi
  if [ -n "$KEY_URL" ]; then
    tmp_key="$(mktemp "$KEYRINGS_DIR/.pkgmgr-key-XXXXXX")" \
      || { rm -f "$tmp_list"; fail 1 "cannot create a temp file in $KEYRINGS_DIR"; }
    if ! cat "$TMP_KEY" >"$tmp_key" 2>/dev/null; then
      rm -f "$tmp_list" "$tmp_key"
      fail 1 "cannot stage the new keyring"
    fi
    if ! mv -f "$tmp_key" "$keyring" 2>/dev/null; then
      rm -f "$tmp_list" "$tmp_key"
      fail 1 "cannot install $keyring"
    fi
    log "apt: installed keyring $keyring"
  fi
  if ! mv -f "$tmp_list" "$list" 2>/dev/null; then
    rm -f "$tmp_list"
    fail 1 "cannot install $list"
  fi
  log "apt: wrote $list"

  # phase 3: refresh - a failure is NOT success and rolls back to the
  # previous working configuration
  if command -v apt-get >/dev/null 2>&1; then
    if tmo "$TIMEOUT_SECONDS" apt-get update >/dev/null; then
      log "apt: apt-get update ok"
    else
      fail 1 "apt-get update failed (exit $?) - previous configuration restored"
    fi
  else
    log "warning: apt-get not found - skipping apt-get update"
  fi
}

# derive the key fingerprint from a key file via gpg --show-keys output
# (handles both the "Key fingerprint =" label and the bare indented line)
derive_fingerprint() { # derive_fingerprint <key-file> -> stdout
  command -v gpg >/dev/null 2>&1 || return 1
  tmo "$TIMEOUT_SECONDS" gpg --show-keys --with-fingerprint "$1" 2>/dev/null | awk '
    tolower($0) ~ /fingerprint/ && $0 ~ /=/ {
      s = $0; sub(/^[^=]*= */, "", s); gsub(/[^0-9A-Fa-f]/, "", s)
      if (length(s) >= 16) { print s; exit }
    }
    /^[ \t]*[0-9A-Fa-f]+([ \t]+[0-9A-Fa-f]+)*[ \t]*$/ {
      s = $0; gsub(/[^0-9A-Fa-f]/, "", s)
      if (length(s) >= 16) { print s; exit }
    }
  '
}

# pacman_ensure_include <conf>: idempotently maintain "Include = <conf>"
# in $PACMAN_MAIN. pacman does NOT auto-read /etc/pacman.d/*.conf, so
# without this line the section would be dead config. Only an ACTIVE
# Include directive counts (a commented-out '#Include = ...' does not);
# an existing readable pacman.conf is REQUIRED - the script never creates
# a one-line replacement for a missing main config. The update is atomic
# (temp file in the same directory + rename); any failure exits non-zero
# and the caller's rollback framework restores the previous pacman.conf
# and section file.
pacman_ensure_include() {
  local conf=$1
  local line="Include = $conf"
  if [ ! -f "$PACMAN_MAIN" ] || [ ! -r "$PACMAN_MAIN" ]; then
    fail 1 "pacman.conf not found or not readable at $PACMAN_MAIN - refusing to create a replacement; add 'Include = $conf' manually"
  fi
  # active-directive check: skip comments, strip trailing comments, compare
  # the Include value with the conf path (whitespace-tolerant)
  if awk -v conf="$conf" '
    /^[[:space:]]*#/ { next }
    {
      line = $0
      sub(/[[:space:]]#.*/, "", line)
      if (line ~ /^[[:space:]]*Include[[:space:]]*=/) {
        val = line
        sub(/^[^=]*=[[:space:]]*/, "", val)
        gsub(/[[:space:]]/, "", val)
        if (val == conf) found = 1
      }
    }
    END { exit !found }
  ' "$PACMAN_MAIN" 2>/dev/null; then
    log "pacman: $PACMAN_MAIN already has an active Include for $conf"
    return 0
  fi
  local dir tmp
  dir="$(dirname "$PACMAN_MAIN")"
  [ -d "$dir" ] || fail 1 "cannot maintain the Include line: directory $dir missing"
  tmp="$(mktemp "$dir/.pkgmgr-pacman-main-XXXXXX")" \
    || fail 1 "cannot create a temp file next to $PACMAN_MAIN"
  if ! cat "$PACMAN_MAIN" >"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    fail 1 "cannot read $PACMAN_MAIN"
  fi
  if ! printf '%s\n' "$line" >>"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    fail 1 "cannot write the new $PACMAN_MAIN"
  fi
  if ! mv -f "$tmp" "$PACMAN_MAIN" 2>/dev/null; then
    rm -f "$tmp"
    fail 1 "cannot replace $PACMAN_MAIN"
  fi
  log "pacman: added '$line' to $PACMAN_MAIN"
}

repo_pacman() {
  mkdir -p "$PACMAN_CONF_DIR" 2>/dev/null \
    || fail 1 "cannot create pacman conf dir $PACMAN_CONF_DIR"
  local conf="$PACMAN_CONF_DIR/pkgmgr-$NAME.conf"

  # phase 1: import + locally sign + VERIFY the signing key before any
  # config is exposed. A failure here leaves the previous working
  # key/config completely untouched. (Keyring imports are additive and
  # never rolled back - removing a key could break other repositories
  # that share it; the config files are what gets rolled back.)
  if [ -n "$KEY_URL" ]; then
    command -v pacman-key >/dev/null 2>&1 \
      || fail 1 "pacman-key not found - cannot import the signing key for $NAME"
    TMP_KEY="$(mktemp)" || fail 1 "mktemp failed"
    fetch_dearmor "$KEY_URL" "$TMP_KEY"
    if ! tmo "$TIMEOUT_SECONDS" pacman-key --add "$TMP_KEY" >/dev/null; then
      fail 1 "pacman-key --add failed for $NAME - configuration left untouched"
    fi
    local fpr keylist
    fpr="$(derive_fingerprint "$TMP_KEY")"
    [ -n "$fpr" ] \
      || fail 1 "cannot derive the key fingerprint - configuration left untouched"
    if ! tmo "$TIMEOUT_SECONDS" pacman-key --lsign-key "$fpr" >/dev/null; then
      fail 1 "pacman-key --lsign-key failed for $fpr - the key would stay untrusted; configuration left untouched"
    fi
    keylist="$(tmo "$TIMEOUT_SECONDS" pacman-key --finger "$fpr")"
    if ! printf '%s' "$keylist" | grep -qi "$fpr"; then
      fail 1 "key $fpr not found in the pacman keyring after import - configuration left untouched"
    fi
    log "pacman: key $fpr imported, locally signed and verified"
  fi

  # phase 2: snapshot, then commit the section file and the Include line
  # atomically; any failure rolls back to the previous working config
  rollback_backup "$conf" "$PACMAN_MAIN" \
    || fail 1 "cannot back up the previous pacman configuration"
  local tmp_conf
  tmp_conf="$(mktemp "$PACMAN_CONF_DIR/.pkgmgr-conf-XXXXXX")" \
    || fail 1 "cannot create a temp file in $PACMAN_CONF_DIR"
  if ! printf '[pkgmgr-%s]\nServer = %s\n' "$NAME" "$URL" >"$tmp_conf" 2>/dev/null; then
    rm -f "$tmp_conf"
    fail 1 "cannot write the new pacman section"
  fi
  if ! mv -f "$tmp_conf" "$conf" 2>/dev/null; then
    rm -f "$tmp_conf"
    fail 1 "cannot install $conf"
  fi
  log "pacman: wrote $conf"
  pacman_ensure_include "$conf"

  # deliberately NO 'pacman -Sy' here: refreshing the sync databases
  # without a full upgrade risks a partial upgrade. NOTE the precondition
  # this creates: until a FULL upgrade (pacman -Syu) runs on the machine,
  # the sync databases are stale and packages from this new repo stay
  # invisible to pacman -Si/-S. That full upgrade is an explicit operator
  # action - it is never performed by this script.
  log "pacman: repository '$NAME' registered; NO 'pacman -Sy' was run (partial-upgrade risk) - a FULL upgrade (pacman -Syu) is required before packages from this repo become visible to pacman -Si/-S"
}

repo_dnf() {
  mkdir -p "$YUM_REPOS_DIR" 2>/dev/null \
    || fail 1 "cannot create yum repos dir $YUM_REPOS_DIR"
  local repo="$YUM_REPOS_DIR/pkgmgr-$NAME.repo"
  rollback_backup "$repo" \
    || fail 1 "cannot back up the previous dnf configuration"
  local tmp
  tmp="$(mktemp "$YUM_REPOS_DIR/.pkgmgr-repo-XXXXXX")" \
    || fail 1 "cannot create a temp file in $YUM_REPOS_DIR"
  if ! {
    printf '[pkgmgr-%s]\n' "$NAME"
    printf 'name=%s\n' "$NAME"
    printf 'baseurl=%s\n' "$URL"
    printf 'enabled=1\n'
    if [ -n "$KEY_URL" ]; then
      printf 'gpgcheck=1\n'
      printf 'gpgkey=%s\n' "$KEY_URL"
    fi
  } >"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    fail 1 "cannot write the new repo file"
  fi
  if ! mv -f "$tmp" "$repo" 2>/dev/null; then
    rm -f "$tmp"
    fail 1 "cannot install $repo"
  fi
  log "dnf: wrote $repo"
  if command -v dnf >/dev/null 2>&1; then
    if tmo "$TIMEOUT_SECONDS" dnf -q makecache >/dev/null; then
      log "dnf: dnf -q makecache ok"
    else
      fail 1 "dnf -q makecache failed (exit $?) - previous configuration restored"
    fi
  else
    log "warning: dnf not found - skipping dnf -q makecache"
  fi
}

# flatpak_remote_url <name>: print the current url of a remote; rc 1 when
# the remote list cannot be read or the remote is absent
flatpak_remote_url() {
  local remotes
  remotes="$(tmo "$TIMEOUT_SECONDS" flatpak remotes --columns=name,url)" || return 1
  printf '%s\n' "$remotes" | awk -v n="$1" \
    'NR==1 && $1=="Name" {next} $1==n {print $2; found=1; exit} END {if (!found) exit 1}'
}

repo_flatpak() {
  command -v flatpak >/dev/null 2>&1 \
    || fail 1 "flatpak not found - cannot add remote $NAME"
  if [ "$REG_STATE" = "own-mismatch" ] && [ -n "$OVERRIDE" ]; then
    # the remote exists and the state file proves pkgmgr added it:
    # override re-points it at the definition's url (remote-add
    # --if-not-exists would silently do nothing). A remote pkgmgr cannot
    # prove ownership of never reaches this branch (fail closed above).
    local old_url=""
    old_url="$(flatpak_remote_url "$NAME")" || old_url=""
    # shellcheck disable=SC2086
    if tmo "$TIMEOUT_SECONDS" flatpak remote-modify --url="$URL" "$NAME" $EXTRA_ARGS >/dev/null; then
      if ! state_record "$NAME" "$URL"; then
        # the state write failed: roll back the url change so a failed run
        # leaves no real change behind
        if [ -n "$old_url" ]; then
          tmo "$TIMEOUT_SECONDS" flatpak remote-modify --url="$old_url" "$NAME" >/dev/null \
            || log "WARNING: could not restore the previous url of remote $NAME"
        fi
        fail 1 "remote $NAME updated but the ownership state file $FLATPAK_STATE could not be written (previous url restored where possible)"
      fi
      log "flatpak: remote $NAME updated (override)"
    else
      fail 1 "flatpak remote-modify failed for $NAME (remote left unchanged)"
    fi
    return 0
  fi
  local rc=0
  if [ -n "$EXTRA_ARGS" ]; then
    # extra_args word-splits by contract (flatpak remote filter flags)
    # shellcheck disable=SC2086
    tmo "$TIMEOUT_SECONDS" flatpak remote-add --if-not-exists "$NAME" "$URL" $EXTRA_ARGS >/dev/null || rc=$?
  else
    tmo "$TIMEOUT_SECONDS" flatpak remote-add --if-not-exists "$NAME" "$URL" >/dev/null || rc=$?
  fi
  [ "$rc" -eq 0 ] || fail 1 "flatpak remote-add failed (exit $rc)"
  if ! state_record "$NAME" "$URL"; then
    # the state write failed: remove the freshly added remote so a failed
    # run leaves no real change behind
    tmo "$TIMEOUT_SECONDS" flatpak remote-delete "$NAME" >/dev/null \
      || log "WARNING: could not remove the freshly added remote $NAME"
    fail 1 "remote $NAME added but the ownership state file $FLATPAK_STATE could not be written (remote removed where possible)"
  fi
  log "flatpak: remote $NAME registered"
}

# --------------------------------------------------------------------- main
case "$MANAGER" in
  apt) repo_apt ;;
  pacman) repo_pacman ;;
  dnf) repo_dnf ;;
  flatpak) repo_flatpak ;;
  *) fail 2 "unsupported manager '$MANAGER'" ;;   # unreachable (validated)
esac

log "SUCCESS: repository '$NAME' registered ($MANAGER)"
exit 0
