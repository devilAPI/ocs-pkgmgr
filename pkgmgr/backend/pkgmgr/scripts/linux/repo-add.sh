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
#           then apt-get update (non-fatal)
#   pacman  /etc/pacman.d/pkgmgr-<name>.conf, signing key via pacman-key
#           --add + --lsign-key (lsign failure is logged, non-fatal),
#           then pacman -Sy (non-fatal)
#   dnf     /etc/yum.repos.d/pkgmgr-<name>.repo (gpgkey when key_url is
#           set), then dnf -q makecache (non-fatal)
#   flatpak flatpak remote-add --if-not-exists <name> <url> [extra_args]
#
# Idempotent: by default an already-registered repository is left
# untouched; with "override": true pkgmgr's own config file is
# rewritten (foreign configurations are never modified). When pkgmgr's
# own file exists but holds a DIFFERENT url than the definition, the
# re-registration is refused with exit 1 unless override is set (a
# server-side url edit must never be silently ignored).
#
# Exit codes (hard contract, aligned with repo-add.ps1 on Windows):
#   0   success (repo registered; cache-refresh failures are logged only)
#   1   failure (key fetch/dearmor/import, config write, manager call,
#       own registration with a different url and no override)
#   2   bad input (no python3, unparsable definition, unknown manager,
#       missing url, unsafe repository name (only [A-Za-z0-9._-]),
#       unsafe url, unsafe extra_args token)
#
# STDOUT stays EMPTY (the deployment agent captures it); every diagnostic
# goes to stderr and, when writable, to the log file. set -u but
# deliberately NO set -e; every external call is bounded by the portable
# timeout pattern (tmo, 120s) copied from runner.sh.

set -u

TIMEOUT_SECONDS=120

# system layout (env overrides exist so the fixture tests stay hermetic)
LOG_DIR="${PKG_LOG_DIR:-/var/log}"
LOG_FILE="$LOG_DIR/ocs-pkgmgr-repo-add.log"
APT_SOURCES_DIR="${PKG_APT_DIR:-/etc/apt/sources.list.d}"
APT_MAIN_LIST="${PKG_APT_MAIN_LIST:-/etc/apt/sources.list}"
KEYRINGS_DIR="${PKG_KEYRINGS_DIR:-/usr/share/keyrings}"
PACMAN_CONF_DIR="${PKG_PACMAN_DIR:-/etc/pacman.d}"
PACMAN_MAIN="${PKG_PACMAN_MAIN:-/etc/pacman.conf}"
YUM_REPOS_DIR="${PKG_DNF_DIR:-/etc/yum.repos.d}"

# ------------------------------------------------------------------ logging
# log lines go to stderr (the agent captures stdout only) and, when the log
# directory is writable, to the log file as well (fd 3)
if ! exec 3>>"$LOG_FILE"; then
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
    'env: PKG_LOG_DIR (default /var/log) - log directory override' >&2
}

# run under timeout; stderr -> log file, stdout stays with the caller
tmo() { # tmo <seconds> <command...>
  local secs=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" 2>>"$LOG_FILE"
  else
    log "warning: coreutils timeout not found - running $1 without a timeout"
    "$@" 2>>"$LOG_FILE"
  fi
}

TMP_KEY=""
cleanup() { [ -n "$TMP_KEY" ] && rm -f "$TMP_KEY" 2>/dev/null; }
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

# apt sources lines are whitespace-separated: a url containing whitespace
# would corrupt the line (the suite/version fields would shift). Rejected
# here, at the input-validation point (like the name check above).
if [ "$MANAGER" = "apt" ]; then
  case "$URL" in
    *[[:space:]]*) fail 2 "apt repository url contains whitespace: '$URL'" ;;
  esac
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

# ------------------------------------------------- already-registered check
# Prints "own" when pkgmgr's config file for this repository exists AND
# carries the definition's url, "own-mismatch" when pkgmgr's own file
# exists but holds a different url (server-side url edits must surface,
# not silently pass), "foreign" when any other configuration references
# the same URL (a hand-set-up repository pkgmgr must never touch),
# nothing when the repository is not registered. Reads only; writes nothing.
already_registered() {
  case "$MANAGER" in
    apt)
      if [ -f "$APT_SOURCES_DIR/pkgmgr-$NAME.list" ]; then
        if grep -qF -- "$URL" "$APT_SOURCES_DIR/pkgmgr-$NAME.list" 2>/dev/null; then
          printf 'own\n'
        else
          printf 'own-mismatch\n'
        fi
        return 0
      fi
      if grep -rlF -- "$URL" "$APT_SOURCES_DIR" 2>/dev/null \
          | grep -qvF "$APT_SOURCES_DIR/pkgmgr-$NAME.list" \
        || { [ -r "$APT_MAIN_LIST" ] && grep -qF -- "$URL" "$APT_MAIN_LIST"; }; then
        printf 'foreign\n'
      fi
      ;;
    pacman)
      if [ -f "$PACMAN_CONF_DIR/pkgmgr-$NAME.conf" ]; then
        if grep -qF -- "$URL" "$PACMAN_CONF_DIR/pkgmgr-$NAME.conf" 2>/dev/null; then
          printf 'own\n'
        else
          printf 'own-mismatch\n'
        fi
        return 0
      fi
      if grep -rlF -- "$URL" "$PACMAN_CONF_DIR" 2>/dev/null \
          | grep -qvF "$PACMAN_CONF_DIR/pkgmgr-$NAME.conf" \
        || { [ -r "$PACMAN_MAIN" ] && grep -qF -- "$URL" "$PACMAN_MAIN"; }; then
        printf 'foreign\n'
      fi
      ;;
    dnf)
      if [ -f "$YUM_REPOS_DIR/pkgmgr-$NAME.repo" ]; then
        if grep -qF -- "$URL" "$YUM_REPOS_DIR/pkgmgr-$NAME.repo" 2>/dev/null; then
          printf 'own\n'
        else
          printf 'own-mismatch\n'
        fi
        return 0
      fi
      if grep -rlF -- "$URL" "$YUM_REPOS_DIR" 2>/dev/null \
          | grep -qvF "$YUM_REPOS_DIR/pkgmgr-$NAME.repo"; then
        printf 'foreign\n'
      fi
      ;;
    flatpak)
      local remotes
      remotes="$(tmo "$TIMEOUT_SECONDS" flatpak remotes 2>/dev/null)" || remotes=""
      if [ -n "$remotes" ] \
        && printf '%s\n' "$remotes" | awk '{print $1}' | grep -qx "$NAME"; then
        printf 'own\n'
      fi
      ;;
  esac
  return 0
}

REG_STATE="$(already_registered)"
if [ "$REG_STATE" = "own-mismatch" ] && [ -z "$OVERRIDE" ]; then
  log "repository '$NAME' registered with a different URL - re-register/override required"
  exit 1
fi
if [ -n "$REG_STATE" ] && [ -z "$OVERRIDE" ]; then
  log "repository '$NAME' already registered ($REG_STATE configuration) - leaving the existing configuration untouched (override to replace)"
  exit 0
fi
if [ "$REG_STATE" = "foreign" ]; then
  log "repository '$NAME' has a foreign configuration with the same url - pkgmgr never touches it; remove it manually to let pkgmgr manage this repository"
  exit 0
fi
[ -n "$OVERRIDE" ] && log "override requested - re-registering repository '$NAME'"

# ----------------------------------------------------------------- managers

# fetch_dearmor <url> <dest>: curl | gpg --dearmor, bounded, exit 1 on error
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
  local list="$APT_SOURCES_DIR/pkgmgr-$NAME.list" line
  if [ -n "$KEY_URL" ]; then
    mkdir -p "$KEYRINGS_DIR" 2>/dev/null \
      || fail 1 "cannot create keyrings dir $KEYRINGS_DIR"
    fetch_dearmor "$KEY_URL" "$KEYRINGS_DIR/pkgmgr-$NAME.gpg"
    line="deb [signed-by=$KEYRINGS_DIR/pkgmgr-$NAME.gpg] $URL $SUITE $COMPONENTS"
  else
    line="deb $URL $SUITE $COMPONENTS"
  fi
  printf '%s\n' "$line" >"$list" 2>/dev/null \
    || fail 1 "cannot write $list"
  log "apt: wrote $list"
  if command -v apt-get >/dev/null 2>&1; then
    if tmo "$TIMEOUT_SECONDS" apt-get update >/dev/null; then
      log "apt: apt-get update ok"
    else
      log "warning: apt-get update failed (exit $?) - continuing"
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

repo_pacman() {
  mkdir -p "$PACMAN_CONF_DIR" 2>/dev/null \
    || fail 1 "cannot create pacman conf dir $PACMAN_CONF_DIR"
  local conf="$PACMAN_CONF_DIR/pkgmgr-$NAME.conf"
  printf '[pkgmgr-%s]\nServer = %s\n' "$NAME" "$URL" >"$conf" 2>/dev/null \
    || fail 1 "cannot write $conf"
  log "pacman: wrote $conf"

  if [ -n "$KEY_URL" ]; then
    TMP_KEY="$(mktemp)" || fail 1 "mktemp failed"
    fetch_dearmor "$KEY_URL" "$TMP_KEY"
    if command -v pacman-key >/dev/null 2>&1; then
      if tmo "$TIMEOUT_SECONDS" pacman-key --add "$TMP_KEY" >/dev/null; then
        log "pacman: key imported into the pacman keyring"
      else
        fail 1 "pacman-key --add failed for $NAME"
      fi
      local fpr
      fpr="$(derive_fingerprint "$TMP_KEY")"
      if [ -n "$fpr" ]; then
        if tmo "$TIMEOUT_SECONDS" pacman-key --lsign-key "$fpr" >/dev/null; then
          log "pacman: key locally signed ($fpr)"
        else
          log "warning: pacman-key --lsign-key failed - continuing"
        fi
      else
        log "warning: cannot derive key fingerprint - skipping lsign"
      fi
    else
      log "warning: pacman-key not found - key not imported"
    fi
  fi

  if command -v pacman >/dev/null 2>&1; then
    if tmo "$TIMEOUT_SECONDS" pacman -Sy >/dev/null; then
      log "pacman: pacman -Sy ok"
    else
      log "warning: pacman -Sy failed (exit $?) - continuing"
    fi
  else
    log "warning: pacman not found - skipping pacman -Sy"
  fi
}

repo_dnf() {
  mkdir -p "$YUM_REPOS_DIR" 2>/dev/null \
    || fail 1 "cannot create yum repos dir $YUM_REPOS_DIR"
  local repo="$YUM_REPOS_DIR/pkgmgr-$NAME.repo"
  {
    printf '[pkgmgr-%s]\n' "$NAME"
    printf 'name=%s\n' "$NAME"
    printf 'baseurl=%s\n' "$URL"
    printf 'enabled=1\n'
    if [ -n "$KEY_URL" ]; then
      printf 'gpgkey=%s\n' "$KEY_URL"
    fi
  } >"$repo" 2>/dev/null || fail 1 "cannot write $repo"
  log "dnf: wrote $repo"
  if command -v dnf >/dev/null 2>&1; then
    if tmo "$TIMEOUT_SECONDS" dnf -q makecache >/dev/null; then
      log "dnf: dnf -q makecache ok"
    else
      log "warning: dnf -q makecache failed (exit $?) - continuing"
    fi
  else
    log "warning: dnf not found - skipping dnf -q makecache"
  fi
}

repo_flatpak() {
  command -v flatpak >/dev/null 2>&1 \
    || fail 1 "flatpak not found - cannot add remote $NAME"
  local rc=0
  if [ "$REG_STATE" = "own" ] && [ -n "$OVERRIDE" ]; then
    # the remote exists; override re-points it at the definition's url
    # (remote-add --if-not-exists would silently do nothing)
    # shellcheck disable=SC2086
    if tmo "$TIMEOUT_SECONDS" flatpak remote-modify --url="$URL" "$NAME" $EXTRA_ARGS >/dev/null; then
      log "flatpak: remote $NAME updated (override)"
    else
      fail 1 "flatpak remote-modify failed for $NAME"
    fi
    return 0
  fi
  if [ -n "$EXTRA_ARGS" ]; then
    # extra_args word-splits by contract (flatpak remote filter flags)
    # shellcheck disable=SC2086
    tmo "$TIMEOUT_SECONDS" flatpak remote-add --if-not-exists "$NAME" "$URL" $EXTRA_ARGS >/dev/null || rc=$?
  else
    tmo "$TIMEOUT_SECONDS" flatpak remote-add --if-not-exists "$NAME" "$URL" >/dev/null || rc=$?
  fi
  [ "$rc" -eq 0 ] || fail 1 "flatpak remote-add failed (exit $rc)"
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
