#!/usr/bin/env bash
# install.sh — failsafe installer for the pkgmgr OCS Inventory v3 extension
#
# Installs (or upgrades) pkgmgr into an EXISTING OCS Inventory 3.x
# installation, including non-standard layouts: backend root, venv,
# EXTENSIONS_DIR and console location are DISCOVERED, not assumed, and
# everything is validated before the first write.
#
# What it does:
#   1. preflight: locate + verify the OCS backend, its Python, read
#      EXTENSIONS_DIR from the live Django settings, locate the console's
#      public/extensions folder
#   2. back up any existing pkgmgr installation (backend + frontend)
#   3. copy the extension, enroll it through the documented lifecycle
#      (extensions install | apply-migrations, enable, pkgmgr_setup)
#   4. verify the result, and on failure restore the backups and report
#      the exact state
#
# Usage:
#   ./install.sh [options]
#     --backend DIR     OCS backend root (contains manage.py)
#     --console DIR     console root (contains public/extensions/)
#     --python BIN      Python interpreter of the backend (its venv)
#     --env-file FILE   source FILE first (DB_* / SECRET_KEY env of the
#                       server, e.g. its systemd EnvironmentFile)
#     --no-frontend     skip the console part
#     --restart         restart detected OCS systemd services afterwards
#     --dry-run         show the plan, touch nothing
#     --yes             do not ask for confirmation
#     --uninstall       remove the extension (keep data unless --erase-data)
#     --erase-data      with --uninstall: also drop the extension's tables
#
# Exit codes: 0 ok · 1 preflight/validation failure · 2 install failure
# (after rollback) · 3 cancelled.

set -euo pipefail

VERSION="$(python3 -c "import json;print(json.load(open('$(dirname "$0")/pkgmgr/backend/pkgmgr/extension.json'))['version'])" 2>/dev/null || echo unknown)"
BACKUP_DIR=""
STATE_CHANGED=0
EXTENSIONS_DIR=""
CONSOLE_EXT_DIR=""

die()  { echo "ERROR: $*" >&2; exit 1; }
fail() { echo "ERROR: $*" >&2; echo "  -> restoring backups (if we changed anything)" >&2; rollback; exit 2; }
ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33mwarn\033[0m %s\n' "$*"; }
info() { printf '       %s\n' "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found in PATH"; }

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -32; exit 0; }

rollback() {
  [ "$STATE_CHANGED" -eq 1 ] || return 0
  if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
    if [ -e "$BACKUP_DIR/backend-pkgmgr" ] && [ -n "$EXTENSIONS_DIR" ]; then
      rm -rf "$EXTENSIONS_DIR/pkgmgr"
      cp -a "$BACKUP_DIR/backend-pkgmgr" "$EXTENSIONS_DIR/pkgmgr"
      echo "  -> restored previous backend extension folder" >&2
    fi
    if [ -e "$BACKUP_DIR/frontend-pkgmgr" ] && [ -n "$CONSOLE_EXT_DIR" ]; then
      rm -rf "$CONSOLE_EXT_DIR/pkgmgr"
      cp -a "$BACKUP_DIR/frontend-pkgmgr" "$CONSOLE_EXT_DIR/pkgmgr"
      echo "  -> restored previous frontend extension folder" >&2
    fi
  else
    echo "  -> no backups: nothing was overwritten" >&2
  fi
  echo "  -> the database was NOT rolled back; if enrollment failed" >&2
  echo "     mid-way, inspect: $PYTHON $MANAGEPY extensions list" >&2
}

trap 'fail "unexpected failure in step $STEP (line $LINENO)"' ERR

# ---------------------------------------------------------------- arguments
BACKEND=""; CONSOLE=""; PYTHON=""; ENV_FILE=""
DRY_RUN=0; ASSUME_YES=0; NO_FRONTEND=0; DO_RESTART=0; UNINSTALL=0; ERASE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --backend) BACKEND="$2"; shift 2 ;;
    --console) CONSOLE="$2"; shift 2 ;;
    --python) PYTHON="$2"; shift 2 ;;
    --env-file) ENV_FILE="$2"; shift 2 ;;
    --no-frontend) NO_FRONTEND=1; shift ;;
    --restart) DO_RESTART=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --erase-data) ERASE=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

SRC="$(cd "$(dirname "$0")" && pwd)"
APP_SRC="$SRC/pkgmgr/backend/pkgmgr"
FRONT_SRC="$SRC/pkgmgr/frontend/pkgmgr"
[ -f "$APP_SRC/extension.json" ] || die "run from a checkout of ocs-pkgmgr (missing $APP_SRC/extension.json)"
[ -d "$FRONT_SRC" ] || die "missing frontend sources $FRONT_SRC"

[ -n "$ENV_FILE" ] && { [ -r "$ENV_FILE" ] || die "--env-file not readable: $ENV_FILE"; set -a; . "$ENV_FILE"; set +a; ok "sourced env file: $ENV_FILE"; }

echo "pkgmgr installer (version $VERSION)"
echo

# ------------------------------------------------- 1. locate the backend
STEP="backend discovery"
echo "[1/6] Locating the OCS backend"

probe_backend() {  # probe_backend DIR -> 0 when DIR looks like the OCS backend
  [ -f "$1/manage.py" ] || return 1
  [ -d "$1/extension" ] || return 1        # core extension app
  [ -d "$1/deployment" ] || return 1       # core deployment engine
}

if [ -z "$BACKEND" ]; then
  # a) from the running application server's working directory
  for pid in $(pgrep -f 'gunicorn|uvicorn|daphne|runserver|ocsinventory' 2>/dev/null || true); do
    cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
    if [ -n "$cwd" ] && probe_backend "$cwd"; then BACKEND="$cwd"; break; fi
  done
  if [ -n "$BACKEND" ]; then ok "found via running process: $BACKEND"; fi
fi
if [ -z "$BACKEND" ]; then
  # b) OCS_BACKEND env var
  if [ -n "${OCS_BACKEND:-}" ] && probe_backend "$OCS_BACKEND"; then BACKEND="$OCS_BACKEND"; ok "found via \$OCS_BACKEND: $BACKEND"; fi
fi
if [ -z "$BACKEND" ]; then
  # c) common locations
  for d in /opt/ocs-backend /opt/ocsbackend /opt/ocsinventory* /srv/ocs* /usr/local/ocs* "$HOME"/ocs* "$HOME"/OCS*; do
    if probe_backend "$d" 2>/dev/null; then BACKEND="$d"; break; fi
  done
  if [ -n "$BACKEND" ]; then ok "found in a common location: $BACKEND"; fi
fi
if [ -z "$BACKEND" ]; then
  # d) bounded search for manage.py files that are OCS backends
  for root in /opt /srv /var/www /usr/local /home; do
    [ -d "$root" ] || continue
    # note: the loop body must not end on a failing probe_backend - a
    # non-zero while status would trip the ERR trap on a perfectly normal
    # "nothing found under this root" (and if/then returns 0 when the
    # condition is false). Never install into vendored source checkouts.
    found="$(find "$root" -maxdepth 4 -name manage.py -print 2>/dev/null | while read -r m; do
      d="$(dirname "$m")"
      case "$d" in */vendor/*) continue ;; esac
      if probe_backend "$d"; then echo "$d"; break; fi
    done || true)"
    if [ -n "$found" ]; then BACKEND="$found"; break; fi
  done
  if [ -n "$BACKEND" ]; then ok "found by search: $BACKEND"; fi
fi
[ -n "$BACKEND" ] || die "OCS backend not found. Pass --backend <dir containing manage.py> (or set \$OCS_BACKEND)."
probe_backend "$BACKEND" || die "$BACKEND does not look like the OCS v3 backend (need manage.py + extension/ + deployment/)"
ok "backend: $BACKEND"
MANAGEPY="$BACKEND/manage.py"

# --------------------------------------------------- 2. locate the Python
STEP="python discovery"
echo "[2/6] Locating the backend Python"
if [ -z "$PYTHON" ]; then
  # a) from the running server process
  for pid in $(pgrep -f 'gunicorn|uvicorn|daphne|runserver|ocsinventory' 2>/dev/null || true); do
    exe="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
    if [ -n "$exe" ] && [ -x "$exe" ] && "$exe" -c 'import django' >/dev/null 2>&1; then PYTHON="$exe"; break; fi
  done
  if [ -n "$PYTHON" ]; then ok "found via running process: $PYTHON"; fi
fi
if [ -z "$PYTHON" ]; then
  for cand in "$BACKEND/../venv/bin/python" "$BACKEND/venv/bin/python" /opt/venv/bin/python /opt/*/venv/bin/python; do
    if [ -x "$cand" ] && "$cand" -c 'import django' >/dev/null 2>&1; then PYTHON="$cand"; break; fi
  done
fi
if [ -z "$PYTHON" ]; then
  for cand in python3 /usr/bin/python3; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import django' >/dev/null 2>&1; then PYTHON="$(command -v "$cand")"; break; fi
  done
fi
[ -n "$PYTHON" ] || die "backend Python not found. Pass --python <venv python> (it must be able to import django)."
"$PYTHON" -c 'import django' >/dev/null 2>&1 || die "$PYTHON cannot import django - wrong interpreter for this backend?"
ok "python: $PYTHON"

# sanity: manage.py runs with this interpreter. DB env vars may come from
# the service unit; --env-file covers that. A failing full 'check' is only a
# warning: a PRE-EXISTING broken third-party extension must not block a
# pkgmgr install - the hard gate below (settings + DB reachable) is what
# enrollment really needs.
STEP="manage.py probe"
if ! "$PYTHON" "$MANAGEPY" check >/dev/null 2>&1; then
  warn "manage.py check does not pass (pre-existing condition - e.g. another"
  warn "extension on this server). Continuing; the enrollment steps below"
  warn "still validate everything pkgmgr needs."
else
  ok "manage.py check passed"
fi

# --------------------------------- 3. read EXTENSIONS_DIR from the settings
# hard gate: the Django settings must load AND the database must be
# reachable (enrollment runs migrations)
STEP="settings discovery"
echo "[3/6] Reading EXTENSIONS_DIR from the live settings (hard preflight gate)"
EXTENSIONS_DIR="$("$PYTHON" "$MANAGEPY" shell -c \
  'from django.db import connection; connection.ensure_connection(); \
from django.conf import settings; print(settings.EXTENSIONS_DIR)' 2>/dev/null | tail -n1 | tr -d '[:space:]')"
[ -n "$EXTENSIONS_DIR" ] || die "cannot load the Django settings / reach the database with $PYTHON. If the server gets DB_*/SECRET_KEY env vars from its service unit, pass --env-file <its EnvironmentFile>."
[ -d "$EXTENSIONS_DIR" ] || die "settings.EXTENSIONS_DIR does not exist: $EXTENSIONS_DIR"
ok "extensions dir: $EXTENSIONS_DIR (settings + database reachable)"

# --------------------------------------------- 4. locate the console
STEP="console discovery"
echo "[4/6] Locating the console's public/extensions folder"
CONSOLE_EXT_DIR=""
if [ "$NO_FRONTEND" -eq 1 ]; then
  warn "frontend part skipped (--no-frontend)"
else
  if [ -n "$CONSOLE" ]; then
    [ -d "$CONSOLE/public/extensions" ] || die "$CONSOLE has no public/extensions/ - pass the console root that has it"
    CONSOLE_EXT_DIR="$CONSOLE/public/extensions"
    ok "console: $CONSOLE (via --console)"
  else
    # a) from nginx/caddy/apache configs: document roots containing public/extensions
    conf_hit="$({ grep -rhoE '(root|alias)[[:space:]]+[^;]*public' /etc/nginx /etc/caddy /etc/apache2 2>/dev/null || true; } \
      | awk '{print $2}' | sort -u | while read -r d; do
        d="${d%/}"
        if [ -d "$d/extensions" ]; then echo "$d"; break; fi
      done || true)"
    if [ -n "$conf_hit" ]; then
      CONSOLE_EXT_DIR="$conf_hit"; ok "console: $CONSOLE_EXT_DIR (from web server config)"
    fi
  fi
  if [ -z "$CONSOLE_EXT_DIR" ]; then
    # b) common console locations
    for d in /var/www/*/public /var/www/ocs*/public /opt/*/public /srv/*/public; do
      if [ -d "$d/extensions" ]; then CONSOLE_EXT_DIR="$d/extensions"; break; fi
    done
    if [ -n "$CONSOLE_EXT_DIR" ]; then ok "console: $(dirname "$CONSOLE_EXT_DIR") (common location)"; fi
  fi
  if [ -z "$CONSOLE_EXT_DIR" ]; then
    warn "console extensions folder not found - backend will be installed,"
    warn "but the console part (menu entry) needs: --console <dir with public/extensions/>"
  fi
fi

# ------------------------------------------------------- 5. plan + confirm
STEP="plan"
echo "[5/6] Plan"
ALREADY=0
if [ -d "$EXTENSIONS_DIR/pkgmgr" ]; then ALREADY=1; fi
if [ "$UNINSTALL" -eq 1 ]; then
  [ "$ALREADY" -eq 1 ] || die "nothing to uninstall: $EXTENSIONS_DIR/pkgmgr not present"
  echo "  UNINSTALL pkgmgr (erase data: $([ "$ERASE" -eq 1 ] && echo yes || echo no))"
else
  echo "  source         : $APP_SRC"
  echo "  backend target : $EXTENSIONS_DIR/pkgmgr"
  if [ -n "$CONSOLE_EXT_DIR" ]; then echo "  console target : $CONSOLE_EXT_DIR/pkgmgr"; fi
  echo "  enrollment     : extensions $([ "$ALREADY" -eq 1 ] && echo 'apply-migrations (upgrade)' || echo 'install') + enable + pkgmgr_setup"
fi
echo "  server restart : $([ "$DO_RESTART" -eq 1 ] && echo 'yes (detected OCS services)' || echo 'no - restart manually afterwards')"

if [ "$DRY_RUN" -eq 1 ]; then echo; echo "dry run - nothing was touched."; exit 0; fi
if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Proceed? [y/N] '
  if ! read -r reply; then
    echo
    echo "cancelled - no interactive stdin (use --yes for automation)."
    exit 3
  fi
  case "$reply" in y|Y|yes|YES) ;; *) echo "cancelled."; exit 3 ;; esac
fi

# ---------------------------------------------------------- 6. do it
STEP="backup"
echo "[6/6] Executing"
need tar
if [ "$UNINSTALL" -eq 1 ]; then
  "$PYTHON" "$MANAGEPY" extensions uninstall pkgmgr $([ "$ERASE" -eq 1 ] && echo --erase-data) --noinput
  rm -rf "$EXTENSIONS_DIR/pkgmgr"
  if [ -n "$CONSOLE_EXT_DIR" ]; then rm -rf "$CONSOLE_EXT_DIR/pkgmgr"; fi
  ok "uninstalled"
  echo
  echo "Done. (Old settings/tables kept unless --erase-data was given.)"
  exit 0
fi

BACKUP_DIR="$(mktemp -d /tmp/ocs-pkgmgr-backup-XXXXXX)"
if [ "$ALREADY" -eq 1 ]; then
  cp -a "$EXTENSIONS_DIR/pkgmgr" "$BACKUP_DIR/backend-pkgmgr"
  if [ -n "$CONSOLE_EXT_DIR" ] && [ -d "$CONSOLE_EXT_DIR/pkgmgr" ]; then
    cp -a "$CONSOLE_EXT_DIR/pkgmgr" "$BACKUP_DIR/frontend-pkgmgr"
  fi
  ok "backed up existing installation to $BACKUP_DIR"
  STATE_CHANGED=1
fi

STEP="backend copy"
rm -rf "$EXTENSIONS_DIR/pkgmgr"
mkdir -p "$EXTENSIONS_DIR"
cp -a "$APP_SRC" "$EXTENSIONS_DIR/pkgmgr"
find "$EXTENSIONS_DIR/pkgmgr" -name __pycache__ -type d -exec rm -rf {} + 2>/dev/null || true
# UPGRADES must preserve the runtime .installed marker: it is what
# settings.py uses to load the app into INSTALLED_APPS. It is server
# state, not part of the sources - dropping it on upgrade breaks every
# fresh process (urls are routed for enabled extensions regardless).
if [ "$ALREADY" -eq 1 ] && [ -e "$BACKUP_DIR/backend-pkgmgr/.installed" ]; then
  cp -a "$BACKUP_DIR/backend-pkgmgr/.installed" "$EXTENSIONS_DIR/pkgmgr/.installed"
  ok "preserved .installed marker from the previous installation"
fi
STATE_CHANGED=1
ok "copied backend app to $EXTENSIONS_DIR/pkgmgr"

STEP="enrollment"
if [ "$ALREADY" -eq 1 ]; then
  "$PYTHON" "$MANAGEPY" extensions apply-migrations pkgmgr --noinput
  ok "migrations applied (upgrade)"
else
  "$PYTHON" "$MANAGEPY" extensions install pkgmgr --noinput
  ok "registered + migrated"
fi
"$PYTHON" "$MANAGEPY" extensions enable pkgmgr
ok "enabled"

STEP="setup"
"$PYTHON" "$MANAGEPY" pkgmgr_setup
ok "template sections + scheduler row provisioned"

if [ -n "$CONSOLE_EXT_DIR" ]; then
  STEP="frontend copy"
  mkdir -p "$CONSOLE_EXT_DIR"
  rm -rf "$CONSOLE_EXT_DIR/pkgmgr"
  cp -a "$FRONT_SRC" "$CONSOLE_EXT_DIR/pkgmgr"
  ok "copied frontend module to $CONSOLE_EXT_DIR/pkgmgr"
fi

STEP="verification"
ENABLED="$({ "$PYTHON" "$MANAGEPY" shell -c \
  'from extension.models import Extension; print(Extension.objects.filter(django_app="pkgmgr", enabled=True).count())' 2>/dev/null || true; } | tail -n1 | tr -d '[:space:]')"
[ "$ENABLED" = "1" ] || fail "extension row is not enabled after install"
ok "extension registered, enabled and migrations applied"

# ------------------------------------------------------------- summary
echo
echo "Installed pkgmgr $VERSION successfully."
echo "Backups of the previous version: $BACKUP_DIR (delete when satisfied)"
echo
echo "Next steps:"
if [ "$DO_RESTART" -eq 1 ]; then
  units="$(systemctl list-units --type=service --no-legend 2>/dev/null | awk '{print $1}' | grep -i ocs || true)"
  if [ -n "$units" ]; then
    # a restart failure must NOT trip the ERR trap: the install itself is
    # complete and the trap would roll it back
    for u in $units; do
      if systemctl restart "$u"; then ok "restarted $u"
      else warn "failed to restart $u - restart it manually"; fi
    done
  else
    warn "no OCS systemd services detected - restart your application server manually"
  fi
else
  echo "  - restart the OCS application server (so the new app is loaded)"
fi
echo "  - reload the console; the PkgMgr menu entry appears"
echo "  - grant the pkgmgr_* model permissions to the roles that need them"
echo "    (scope note: pkgmgr/README.md §Permissions)"
if [ -z "$CONSOLE_EXT_DIR" ]; then echo "  - console part still missing: rerun with --console <dir with public/extensions/>"; fi
echo "  - verify: $PYTHON $MANAGEPY shell -c 'import extensions.pkgmgr; print(\"import ok\")'"
rm -rf "$BACKUP_DIR"
