#!/usr/bin/env bash
# install.sh — failsafe installer for the pkgmgr OCS Inventory v3 extension
#
# Installs (or upgrades) pkgmgr into an EXISTING OCS Inventory 3.x
# installation, including non-standard layouts: backend root, venv,
# EXTENSIONS_DIR and console location are DISCOVERED, not assumed, and
# everything is validated before the first write.
#
# What it does:
#   1. preflight: locate + verify the OCS backend, its Python (preferring
#      the interpreter named in the server process's command line over
#      /proc/PID/exe, which can resolve to the base interpreter), read
#      EXTENSIONS_DIR from the live Django settings, locate the console's
#      public/extensions folder. AMBIGUOUS discovery (more than one
#      candidate) aborts and requires an explicit --backend/--console
#      instead of silently picking the first match; a MISSING console
#      aborts before any write unless --no-frontend is given explicitly.
#   2. back up any existing pkgmgr installation (backend + frontend,
#      tracked independently) next to the extensions dir (/tmp only as a
#      fallback); the backup is PRESERVED after a successful install
#      (path printed at the end)
#   3. copy the extension, enroll it through the documented lifecycle
#      (extensions install | apply-migrations, enable, pkgmgr_setup) and
#      run the inventory backfill (pkgmgr_ingest when present, else the
#      ingestion module's ingest_all_stale sweep) so existing core
#      inventory becomes visible immediately
#   4. verify the result with post-install smoke checks (Django system
#      check, serializer INSTANTIATION with field construction, route
#      reversing) - success is never claimed without them - and on
#      failure restore the backups (or remove the newly copied files plus
#      a best-effort non-erasing unenroll on a fresh install) and report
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
#                       (interactive runs without flags are ASKED first;
#                       --yes never restarts without an explicit flag)
#                       (only units VERIFIED to belong to this backend:
#                       their ExecStart/WorkingDirectory/Environment must
#                       reference the backend or python path)
#     --restart-unit U  restart an explicit unit (repeatable); the unit
#                       must exist, ownership is not auto-checked
#     --dry-run         show the plan, touch nothing
#     --yes             do not ask for confirmation
#     --uninstall       remove the extension (keep data unless --erase-data)
#     --erase-data      with --uninstall: also drop the extension's tables
#
# Exit codes: 0 ok · 1 preflight/validation failure · 2 install failure
# (after rollback) · 3 cancelled.
#
# Test hooks (fixture tests only): PKG_INSTALL_ROOTS (colon-separated
# discovery roots), PKG_INSTALL_WEBCONF_DIRS (colon-separated web server
# config dirs scanned for console document roots).

set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' \
  "$SRC/pkgmgr/backend/pkgmgr/extension.json" 2>/dev/null || echo unknown)"
BACKUP_DIR=""
STATE_CHANGED=0
BACKEND_EXISTED=0
FRONTEND_EXISTED=0
ENROLL_TRIED=0
ENROLL_OUT=""
EXTENSIONS_DIR=""
CONSOLE_EXT_DIR=""
MANAGEPY=""
PYTHON=""
BACKEND=""

die()  { echo "ERROR: $*" >&2; exit 1; }
fail() { echo "ERROR: $*" >&2; echo "  -> restoring backups (if we changed anything)" >&2; \
  # clear the signal traps too: a second Ctrl-C while rolling back must not
  # re-enter fail() (recursion)
  trap - ERR INT TERM HUP; rollback; exit 2; }
ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33mwarn\033[0m %s\n' "$*"; }
info() { printf '       %s\n' "$*"; }

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -40; exit 0; }

rollback() {
  # The ERR trap must be OFF and errexit disabled in here: a failing
  # rollback command must never re-enter fail() (infinite recursion).
  trap - ERR
  set +e
  [ "$STATE_CHANGED" -eq 1 ] || return 0
  # fresh install: the enrollment row may already exist even though the
  # folder is gone - a rerun would then conflict. Best-effort NON-ERASING
  # unenroll (no --erase-data: data tables are kept) and report honestly.
  if [ "$BACKEND_EXISTED" -eq 0 ] && [ "$ENROLL_TRIED" -eq 1 ] \
    && [ -n "$PYTHON" ] && [ -n "$MANAGEPY" ]; then
    if "$PYTHON" "$MANAGEPY" extensions uninstall pkgmgr --noinput >/dev/null 2>&1; then
      echo "  -> best-effort unenroll of the fresh enrollment row: ok (data tables kept)" >&2
    else
      echo "  -> WARNING: best-effort unenroll FAILED - the Extension row for pkgmgr may still exist;" >&2
      echo "     inspect before rerunning: $PYTHON $MANAGEPY extensions list" >&2
    fi
  fi
  # remove any staging dir left by an interrupted copy (find: a glob rm
  # would word-split on whitespace in the target paths)
  if [ -n "$EXTENSIONS_DIR" ] && [ -d "$EXTENSIONS_DIR" ]; then
    find "$EXTENSIONS_DIR" -maxdepth 1 -name '.pkgmgr-stage-*' -exec rm -rf {} + 2>/dev/null || true
  fi
  if [ -n "$CONSOLE_EXT_DIR" ] && [ -d "$CONSOLE_EXT_DIR" ]; then
    find "$CONSOLE_EXT_DIR" -maxdepth 1 -name '.pkgmgr-stage-*' -exec rm -rf {} + 2>/dev/null || true
  fi
  if [ -n "$EXTENSIONS_DIR" ]; then
    if [ "$BACKEND_EXISTED" -eq 1 ] && [ -e "$BACKUP_DIR/backend-pkgmgr" ]; then
      rm -rf "$EXTENSIONS_DIR/pkgmgr"
      cp -a "$BACKUP_DIR/backend-pkgmgr" "$EXTENSIONS_DIR/pkgmgr"
      echo "  -> restored previous backend extension folder" >&2
    elif [ "$BACKEND_EXISTED" -eq 0 ]; then
      # fresh install: remove what we copied, there is nothing to restore
      rm -rf "$EXTENSIONS_DIR/pkgmgr"
      echo "  -> removed the newly copied backend folder (fresh-install rollback)" >&2
    fi
  fi
  if [ -n "$CONSOLE_EXT_DIR" ]; then
    if [ "$FRONTEND_EXISTED" -eq 1 ] && [ -e "$BACKUP_DIR/frontend-pkgmgr" ]; then
      rm -rf "$CONSOLE_EXT_DIR/pkgmgr"
      cp -a "$BACKUP_DIR/frontend-pkgmgr" "$CONSOLE_EXT_DIR/pkgmgr"
      echo "  -> restored previous frontend extension folder" >&2
    elif [ "$FRONTEND_EXISTED" -eq 0 ]; then
      rm -rf "$CONSOLE_EXT_DIR/pkgmgr"
      echo "  -> removed the newly copied frontend folder (fresh-install rollback)" >&2
    fi
  fi
  if [ "$BACKEND_EXISTED" -eq 1 ] && [ -n "$ENROLL_OUT" ]; then
    # upgrade rollback: the DB is NEVER rolled back, so show the operator
    # exactly which migrations/enrollment steps ran before the failure -
    # the restored OLD files may not match the NEW schema they created.
    echo "  -> enrollment output that ran (DB is NOT rolled back):" >&2
    printf '%s\n' "$ENROLL_OUT" | head -20 | while IFS= read -r l; do echo "     $l" >&2; done
  fi
  if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ] && [ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
    # failed fresh install: the backup dir is empty, do not leak it in /tmp
    rmdir "$BACKUP_DIR" 2>/dev/null || true
  fi
  if [ -z "$BACKUP_DIR" ] || [ ! -d "$BACKUP_DIR" ] || [ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
    echo "  -> no previous installation existed; nothing to restore" >&2
  else
    echo "  -> backup kept at: $BACKUP_DIR" >&2
  fi
  echo "  -> the database was NEVER rolled back: migrations and rows stay" >&2
  echo "     exactly as they are, so restored old files may not match the DB" >&2
  echo "     state. Inspect before rerunning: $PYTHON $MANAGEPY extensions list" >&2
}

trap 'fail "unexpected failure in step $STEP (line $LINENO)"' ERR
# An operator Ctrl-C (or SIGTERM from systemd/ssh disconnect) mid-install
# must trigger the SAME rollback as an unexpected error: without this trap
# the script dies silently with the extension folder possibly deleted or
# half-copied, which breaks every NEW server worker that imports it.
trap 'fail "interrupted in step $STEP (signal)"' INT TERM HUP

# ---------------------------------------------------------------- arguments
CONSOLE=""; ENV_FILE=""
DRY_RUN=0; ASSUME_YES=0; NO_FRONTEND=0; DO_RESTART=0; UNINSTALL=0; ERASE=0
RESTART_UNITS=()
need_value() { [ "$#" -ge 2 ] || die "option $1 requires a value (see --help)"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --backend) need_value "$@"; BACKEND="$2"; shift 2 ;;
    --console) need_value "$@"; CONSOLE="$2"; shift 2 ;;
    --python) need_value "$@"; PYTHON="$2"; shift 2 ;;
    --env-file) need_value "$@"; ENV_FILE="$2"; shift 2 ;;
    --restart-unit) need_value "$@"; RESTART_UNITS+=("$2"); shift 2 ;;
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

APP_SRC="$SRC/pkgmgr/backend/pkgmgr"
FRONT_SRC="$SRC/pkgmgr/frontend/pkgmgr"
[ -f "$APP_SRC/extension.json" ] || die "run from a checkout of ocs-pkgmgr (missing $APP_SRC/extension.json)"
[ -d "$FRONT_SRC" ] || die "missing frontend sources $FRONT_SRC"

if [ -n "$ENV_FILE" ]; then
  [ -r "$ENV_FILE" ] || die "--env-file not readable: $ENV_FILE"
  set -a; . "$ENV_FILE"; set +a
  ok "sourced env file: $ENV_FILE"
fi

echo "pkgmgr installer (version $VERSION)"
echo

# discovery roots (colon-separated so paths may contain whitespace).
# /home is deliberately NOT a default root: walking every user's tree with
# find -maxdepth 4 is far too slow on multi-user hosts - pass it explicitly
# via PKG_INSTALL_ROOTS if the backend lives there.
DISCOVERY_ROOTS="${PKG_INSTALL_ROOTS:-/opt:/srv:/var/www:/usr/local}"
WEBCONF_DIRS="${PKG_INSTALL_WEBCONF_DIRS:-/etc/nginx:/etc/caddy:/etc/apache2}"
split_roots() { # split_roots <colon-list> -> prints one root per line
  # the trailing newline is required: read drops a final line without one
  printf '%s\n' "$1" | tr ':' '\n'
}

# ------------------------------------------------- 1. locate the backend
STEP="backend discovery"
echo "[1/6] Locating the OCS backend"

probe_backend() {  # probe_backend DIR -> 0 when DIR looks like the OCS backend
  [ -f "$1/manage.py" ] || return 1
  [ -d "$1/extension" ] || return 1        # core extension app
  [ -d "$1/deployment" ] || return 1       # core deployment engine
}

collect_backend_candidates() { # collect_backend_candidates [full] -> prints candidates
  local pid cwd root d m
  # a) from the running application server's working directory
  for pid in $(pgrep -f 'gunicorn|uvicorn|daphne|runserver|ocsinventory' 2>/dev/null || true); do
    cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
    if [ -n "$cwd" ] && probe_backend "$cwd"; then printf '%s\n' "$cwd"; fi
  done
  # b) common locations under the discovery roots (glob results are not
  #    word-split, so paths with whitespace survive)
  while IFS= read -r root; do
    [ -d "$root" ] || continue
    for d in "$root"/ocs-backend "$root"/ocsbackend "$root"/ocsinventory* "$root"/ocs* "$root"/OCS*; do
      [ -e "$d" ] || continue
      if probe_backend "$d" 2>/dev/null; then printf '%s\n' "$d"; fi
    done
  done < <(split_roots "$DISCOVERY_ROOTS")
  # c) bounded find sweep - EXPENSIVE on large roots, so it only runs in
  #    "full" mode, i.e. when (a) and (b) produced nothing
  [ "${1:-}" = "full" ] || return 0
  while IFS= read -r root; do
    [ -d "$root" ] || continue
    find "$root" -maxdepth 4 -name manage.py -print 2>/dev/null \
      | while IFS= read -r m; do
          d="$(dirname "$m")"
          case "$d" in */vendor/*) continue ;; esac
          if probe_backend "$d"; then printf '%s\n' "$d"; fi
        done || true
  done < <(split_roots "$DISCOVERY_ROOTS")
}

if [ -z "$BACKEND" ]; then
  # explicit configuration wins and is not ambiguity-checked
  if [ -n "${OCS_BACKEND:-}" ] && probe_backend "$OCS_BACKEND"; then
    BACKEND="$OCS_BACKEND"; ok "found via \$OCS_BACKEND: $BACKEND"
  fi
fi
if [ -z "$BACKEND" ]; then
  CANDIDATES=()
  while IFS= read -r d; do CANDIDATES+=("$d"); done \
    < <(collect_backend_candidates | sort -u)
  if [ "${#CANDIDATES[@]}" -eq 0 ]; then
    # cheap probes found nothing - run the expensive bounded find sweep
    while IFS= read -r d; do CANDIDATES+=("$d"); done \
      < <(collect_backend_candidates full | sort -u)
  fi
  if [ "${#CANDIDATES[@]}" -gt 1 ]; then
    echo "ERROR: ambiguous OCS backend discovery - multiple candidates found:" >&2
    printf '  - %s\n' "${CANDIDATES[@]}" >&2
    echo "Pass --backend <dir containing manage.py> explicitly (or set \$OCS_BACKEND)." >&2
    exit 1
  elif [ "${#CANDIDATES[@]}" -eq 1 ]; then
    BACKEND="${CANDIDATES[0]}"
    ok "found: $BACKEND"
  fi
fi
[ -n "$BACKEND" ] || die "OCS backend not found. Pass --backend <dir containing manage.py> (or set \$OCS_BACKEND)."
probe_backend "$BACKEND" || die "$BACKEND does not look like the OCS v3 backend (need manage.py + extension/ + deployment/)"
ok "backend: $BACKEND"
MANAGEPY="$BACKEND/manage.py"

# --------------------------------------------------- 2. locate the Python
STEP="python discovery"
echo "[2/6] Locating the backend Python"
# defensive: a process cmdline's argv[0] is attacker/accident controllable
# and can be ANY executable (a script's argv[0] is its interpreter, e.g.
# /bin/bash) - never EXEC a candidate that is not a python interpreter.
is_python_bin() { case "${1##*/}" in python*|pypy*) return 0 ;; *) return 1 ;; esac; }
if [ -z "$PYTHON" ]; then
  # a) from the running server process: prefer the interpreter named in
  #    the process COMMAND LINE (the venv python the server was started
  #    with) over /proc/PID/exe, which resolves symlinks and can select
  #    the BASE interpreter instead of the server's venv
  for pid in $(pgrep -f 'gunicorn|uvicorn|daphne|runserver|ocsinventory' 2>/dev/null || true); do
    # race-safe: the process may vanish between pgrep and the read
    [ -r "/proc/$pid/cmdline" ] || continue
    cmd0="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | head -n1 || true)"
    exe="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
    cand0=""
    case "$cmd0" in
      */*) cand0="$cmd0" ;;
      '') cand0="" ;;
      *) cand0="$(command -v "$cmd0" 2>/dev/null || true)" ;;
    esac
    for cand in "$cand0" "$exe"; do
      if [ -n "$cand" ] && [ -x "$cand" ] && is_python_bin "$cand" \
        && "$cand" -c 'import django' >/dev/null 2>&1; then
        PYTHON="$cand"
        break 2
      fi
    done
  done
  if [ -n "$PYTHON" ]; then ok "found via running process: $PYTHON"; fi
fi
if [ -z "$PYTHON" ]; then
  # b0) the interpreter manage.py itself was installed for (its shebang)
  #     is the most authoritative source on non-standard layouts. Both a
  #     direct path and the '#!/usr/bin/env python3' form are resolved.
  shebang="$(head -n1 "$MANAGEPY" 2>/dev/null || true)"
  cand=""
  case "$shebang" in
    '#!'*)
      rest="${shebang#??}"
      interp="${rest%%[[:space:]]*}"
      rest="${rest#"$interp"}"
      case "${interp##*/}" in
        env)
          # /usr/bin/env [-S] python3 ...: resolve the first non-option
          # word via PATH (the shebang is a root-owned install artifact)
          for w in $rest; do
            case "$w" in
              -*) continue ;;
            esac
            cand="$(command -v "$w" 2>/dev/null || true)"
            break
          done
          ;;
        python*|pypy*)
          cand="$interp"
          ;;
      esac
      ;;
  esac
  if [ -n "$cand" ] && [ -x "$cand" ] && is_python_bin "$cand" \
    && "$cand" -c 'import django' >/dev/null 2>&1; then
    PYTHON="$cand"
    ok "found via manage.py shebang: $PYTHON"
  fi
fi
if [ -z "$PYTHON" ]; then
  for cand in "$BACKEND/../venv/bin/python" "$BACKEND/venv/bin/python" \
    "$BACKEND/.venv/bin/python" "$BACKEND/env/bin/python" \
    "$BACKEND/../.venv/bin/python" "$BACKEND/../env/bin/python" \
    "$BACKEND/../ocs-venv/bin/python" \
    /opt/venv/bin/python /opt/*/venv/bin/python /opt/*/*/venv/bin/python \
    /usr/lib/*/venv/bin/python /usr/lib/*/*/venv/bin/python \
    /usr/share/ocsinventory*/venv/bin/python /usr/share/ocsinventory*/.venv/bin/python \
    /srv/venv/bin/python /srv/*/venv/bin/python; do
    if [ -x "$cand" ] && "$cand" -c 'import django' >/dev/null 2>&1; then PYTHON="$cand"; break; fi
  done
fi
if [ -z "$PYTHON" ]; then
  # b2) bounded sweep for any venv near the backend or under the common
  #     roots (only venvs whose python can import django count).
  for root in "$(dirname "$BACKEND")" "$BACKEND" /opt /srv /usr/share; do
    [ -d "$root" ] || continue
    while IFS= read -r cfg; do
      cand="$(dirname "$cfg")/bin/python"
      if [ -x "$cand" ] && "$cand" -c 'import django' >/dev/null 2>&1; then
        PYTHON="$cand"; break 2
      fi
    done < <(find "$root" -maxdepth 4 -name pyvenv.cfg 2>/dev/null)
  done
fi
if [ -z "$PYTHON" ]; then
  for cand in python3 /usr/bin/python3; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import django' >/dev/null 2>&1; then PYTHON="$(command -v "$cand")"; break; fi
  done
fi
if [ -z "$PYTHON" ]; then
  hint="$(head -n1 "$MANAGEPY" 2>/dev/null || true)"
  echo "  tried: running server process, manage.py shebang (${hint:-none})," >&2
  echo "        venv candidates next to the backend, pyvenv.cfg sweep, python3" >&2
  die "backend Python not found. Pass --python <venv python> (it must be able to import django)."
fi
"$PYTHON" -c 'import django' >/dev/null 2>&1 || die "$PYTHON cannot import django - wrong interpreter for this backend?"
ok "python: $PYTHON"

# Is this interpreter specific to THIS backend (under the backend root or
# inside a venv)? A SYSTEM interpreter (/usr/bin/python3, the discovery
# fallback) matches almost every Python service on the host, so it must
# NEVER count as ownership evidence for --restart unit verification below.
PYTHON_UNIQUE=0
case "$PYTHON" in
  "$BACKEND"/*) PYTHON_UNIQUE=1 ;;
esac
if [ -e "$(dirname "$(dirname "$PYTHON")")/pyvenv.cfg" ]; then
  PYTHON_UNIQUE=1
fi

# Units that demonstrably belong to THIS backend (same ownership proof as
# the restart step below uses): listed for the interactive restart prompt.
detect_verified_units() {
  command -v systemctl >/dev/null 2>&1 || return 0
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    systemctl show "$u" >/dev/null 2>&1 || continue
    props="$(systemctl show "$u" -p ExecStart -p WorkingDirectory -p Environment --no-pager 2>/dev/null || true)"
    if printf '%s' "$props" | grep -qF "$BACKEND" \
      || { [ "$PYTHON_UNIQUE" -eq 1 ] && printf '%s' "$props" | grep -qF "$PYTHON"; }; then
      printf '%s\n' "$u"
    fi
  done < <(systemctl list-units --type=service --no-legend --no-pager 2>/dev/null \
    | awk '{print $1}' | grep -iE '(^|[^a-z])ocs([^a-z]|$)|gunicorn|uvicorn|daphne|uwsgi' || true)
  return 0
}

# sanity: manage.py runs with this interpreter. DB env vars may come from
# the service unit; --env-file covers that. A failing full 'check' is only a
# warning: a PRE-EXISTING broken third-party extension must not block a
# pkgmgr install - the hard gate below (settings + DB reachable) is what
# enrollment really needs. (Post-install, check runs again as a smoke test.)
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
from django.conf import settings; print(settings.EXTENSIONS_DIR)' 2>/dev/null | tail -n1 | tr -d '\r')"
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
    # three accepted forms: the console root with public/extensions/
    # (dev-repo layout), the console root with extensions/ directly
    # (built SPA / apt package layout), or the extensions folder itself
    if [ -d "$CONSOLE/public/extensions" ]; then
      CONSOLE_EXT_DIR="$CONSOLE/public/extensions"
      ok "console: $CONSOLE (via --console)"
    elif [ -d "$CONSOLE/extensions" ]; then
      CONSOLE_EXT_DIR="$CONSOLE/extensions"
      ok "console: $CONSOLE (built-SPA layout, via --console)"
    elif [ "$(basename "$CONSOLE")" = "extensions" ] && [ -d "$CONSOLE" ]; then
      CONSOLE_EXT_DIR="${CONSOLE%/}"
      ok "console extensions folder: $CONSOLE_EXT_DIR (via --console)"
    else
      die "$CONSOLE has no public/extensions/ and no extensions/ - pass the console root (or its extensions folder)"
    fi
  else
    collect_console_candidates() { # prints every distinct public/extensions dir
      local d root
      # a) from nginx/caddy/apache configs: document roots containing public/extensions
      while IFS= read -r root; do
        [ -d "$root" ] || continue
        grep -rhoE '(root|alias)[[:space:]]+[^;]*public' "$root" 2>/dev/null \
          | sed -E 's/^(root|alias)[[:space:]]+//' | sort -u \
          | while IFS= read -r d; do
              d="${d%/}"
              if [ -d "$d/extensions" ]; then printf '%s\n' "$d/extensions"; fi
            done || true
      done < <(split_roots "$WEBCONF_DIRS")
      # b) common console locations under the discovery roots: both the
      #    dev-repo layout (*/public/extensions) and the built-SPA /
      #    apt-package layout (*/extensions directly under the root)
      while IFS= read -r root; do
        [ -d "$root" ] || continue
        for d in "$root"/*/public "$root"/*/extensions \
          "$root"/ocs*/public "$root"/ocs*/extensions \
          "$root"/OCS*/public "$root"/OCS*/extensions; do
          [ -d "$d/extensions" ] && printf '%s\n' "$d/extensions"
        done
      done < <(split_roots "$DISCOVERY_ROOTS")
    }
    CANDIDATES=()
    while IFS= read -r d; do CANDIDATES+=("$d"); done \
      < <(collect_console_candidates | sort -u)
    if [ "${#CANDIDATES[@]}" -gt 1 ]; then
      echo "ERROR: ambiguous console discovery - multiple public/extensions folders found:" >&2
      printf '  - %s\n' "${CANDIDATES[@]}" >&2
      echo "Pass --console <dir with public/extensions/> explicitly (or --no-frontend)." >&2
      exit 1
    elif [ "${#CANDIDATES[@]}" -eq 1 ]; then
      CONSOLE_EXT_DIR="${CANDIDATES[0]}"
      ok "console: $(dirname "$CONSOLE_EXT_DIR")"
    fi
    if [ -z "$CONSOLE_EXT_DIR" ]; then
      # a backend-only install must be EXPLICIT: failing here (before any
      # write) is better than silently installing without the console part
      die "console extensions folder not found - pass --console <dir with public/extensions/> or --no-frontend for an explicit backend-only install"
    fi
  fi
fi

# ------------------------------------------------------- 5. plan + confirm
STEP="plan"
echo "[5/6] Plan"
ALREADY=0
if [ -d "$EXTENSIONS_DIR/pkgmgr" ]; then ALREADY=1; fi
# Also treat an existing enrollment ROW as "already installed": after a
# crash between the copy and the enrollment (folder gone, DB row present)
# a rerun MUST take the apply-migrations path - "install" would conflict
# with the existing row and fail. Read-only query; a failing query just
# leaves ALREADY at its folder-based value.
ENROLLED="$("$PYTHON" "$MANAGEPY" shell -c \
  'from extension.models import Extension; print(Extension.objects.filter(django_app="pkgmgr").count())' \
  2>/dev/null | tail -n1 | tr -d '[:space:]')"
if [ "$ENROLLED" -gt 0 ] 2>/dev/null; then ALREADY=1; fi
if [ "$UNINSTALL" -eq 1 ]; then
  [ "$ALREADY" -eq 1 ] || die "nothing to uninstall: $EXTENSIONS_DIR/pkgmgr not present"
  echo "  UNINSTALL pkgmgr (erase data: $([ "$ERASE" -eq 1 ] && echo yes || echo no))"
else
  echo "  source         : $APP_SRC"
  echo "  backend target : $EXTENSIONS_DIR/pkgmgr"
  if [ -n "$CONSOLE_EXT_DIR" ]; then echo "  console target : $CONSOLE_EXT_DIR/pkgmgr"; fi
  echo "  enrollment     : extensions $([ "$ALREADY" -eq 1 ] && echo 'apply-migrations (upgrade)' || echo 'install') + enable + pkgmgr_setup"
fi
if [ "$DO_RESTART" -eq 1 ] || [ "${#RESTART_UNITS[@]}" -gt 0 ]; then
  echo "  server restart : yes (verified units only)"
elif [ "$ASSUME_YES" -eq 1 ]; then
  echo "  server restart : no - restart manually afterwards (pass --restart-unit to automate)"
else
  echo "  server restart : ask after install (verified units only)"
fi

if [ "$DRY_RUN" -eq 1 ]; then echo; echo "dry run - nothing was touched."; exit 0; fi
if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Proceed? [y/N] '
  if ! read -r ANSWER; then
    echo
    echo "cancelled - no interactive stdin (use --yes for automation)." >&2
    exit 1
  fi
  case "$ANSWER" in
    y|Y|yes|YES|j|J) : ;; # accept German "ja" too
    *)
      echo "cancelled."
      exit 1
      ;;
  esac
fi

# ---------------------------------------------------------- 6. do it
STEP="backup"
echo "[6/6] Executing"
if [ "$UNINSTALL" -eq 1 ]; then
  # Extension-owned cleanup FIRST: disable + remove ONLY pkgmgr's own
  # automation Scheduler rows (exact names, never other extensions' rows)
  # so protected tasks cannot keep importing a deleted extension.
  STEP="uninstall scheduler cleanup"
  if ! "$PYTHON" "$MANAGEPY" shell -c '
from extensions.pkgmgr.automation_task import disable_owned_scheduler_rows
names = disable_owned_scheduler_rows()
print("PKGMGR_SCHEDULER_CLEANED " + ",".join(names))' >/dev/null 2>&1; then
    # fallback for older deployed versions without the helper: exact-name
    # filter only - still never touches another extension's rows
    if ! "$PYTHON" "$MANAGEPY" shell -c '
from automation.scheduler.models import Scheduler
rows = Scheduler.objects.filter(name__in=["pkgmgrAutoUpgrade", "pkgmgrInventoryIngest"])
for r in rows:
    r.active = False
    r.save(update_fields=["active"])
count = rows.count()
# deliberately NO delete(): "keep data unless --erase-data" - deactivating
# keeps any user customization of these rows; --erase-data drops everything
print("PKGMGR_SCHEDULER_CLEANED fallback %d" % count)' >/dev/null 2>&1; then
      die "scheduler cleanup failed - aborting the uninstall BEFORE removing the app (protected automation tasks would keep importing a deleted extension); remove the pkgmgr scheduler rows manually first"
    fi
    warn "scheduler cleanup used the exact-name fallback (older extension version)"
  fi
  ok "pkgmgr-owned scheduler rows disabled/removed"
  UNINSTALL_ARGS=(uninstall pkgmgr --noinput)
  if [ "$ERASE" -eq 1 ]; then UNINSTALL_ARGS+=(--erase-data); fi
  "$PYTHON" "$MANAGEPY" extensions "${UNINSTALL_ARGS[@]}"
  rm -rf "$EXTENSIONS_DIR/pkgmgr"
  if [ -n "$CONSOLE_EXT_DIR" ]; then rm -rf "$CONSOLE_EXT_DIR/pkgmgr"; fi
  ok "uninstalled"
  echo
  echo "Done. (Old settings/tables kept unless --erase-data was given.)"
  exit 0
fi

# track prior existence INDEPENDENTLY for backend and frontend so a
# fresh-install failure can remove exactly what was copied and an
# upgrade failure restores exactly what was there
BACKEND_EXISTED=0
FRONTEND_EXISTED=0
if [ -d "$EXTENSIONS_DIR/pkgmgr" ]; then BACKEND_EXISTED=1; fi
if [ -n "$CONSOLE_EXT_DIR" ] && [ -d "$CONSOLE_EXT_DIR/pkgmgr" ]; then FRONTEND_EXISTED=1; fi

# backup NEXT TO the extensions dir (its parent): /tmp may be tmpfs (RAM)
# and is wiped on reboot or by systemd-tmpfiles, which would silently
# destroy the "backup is preserved" guarantee. Fall back to /tmp only when
# that location is not writable.
BACKUP_PARENT="$(dirname "$EXTENSIONS_DIR")"
if [ -w "$BACKUP_PARENT" ]; then
  BACKUP_DIR="$(mktemp -d "$BACKUP_PARENT/ocs-pkgmgr-backup-XXXXXX")"
else
  warn "cannot write backup next to the extensions dir ($BACKUP_PARENT) - using /tmp (cleared on reboot!)"
  BACKUP_DIR="$(mktemp -d /tmp/ocs-pkgmgr-backup-XXXXXX)"
fi
if [ "$BACKEND_EXISTED" -eq 1 ]; then
  cp -a "$EXTENSIONS_DIR/pkgmgr" "$BACKUP_DIR/backend-pkgmgr"
fi
if [ "$FRONTEND_EXISTED" -eq 1 ]; then
  cp -a "$CONSOLE_EXT_DIR/pkgmgr" "$BACKUP_DIR/frontend-pkgmgr"
fi
if [ "$BACKEND_EXISTED" -eq 1 ] || [ "$FRONTEND_EXISTED" -eq 1 ]; then
  ok "backed up existing installation to $BACKUP_DIR"
fi

STEP="backend copy"
STATE_CHANGED=1
# ATOMIC copy: cp directly onto the target would leave a window in which
# a recycling gunicorn worker (or an autoreload server) imports a
# half-copied package and crashes. So: copy to a staging dir INSIDE the
# extensions dir (same filesystem => the final mv is atomic), then swap.
# Stale stages from an interrupted earlier run are cleaned first - with
# find, NOT a glob: the extensions dir path may contain whitespace and
# unquoted glob results would word-split into dangerous rm arguments.
find "$EXTENSIONS_DIR" -maxdepth 1 -name '.pkgmgr-stage-*' -exec rm -rf {} + 2>/dev/null || true
STAGE="$EXTENSIONS_DIR/.pkgmgr-stage-$$"
rm -rf "$STAGE"
cp -a "$APP_SRC" "$STAGE"
find "$STAGE" -name __pycache__ -type d -exec rm -rf {} + 2>/dev/null || true
# UPGRADES must preserve the runtime .installed marker: it is what
# settings.py uses to load the app into INSTALLED_APPS. It is server
# state, not part of the sources - dropping it on upgrade breaks every
# fresh process (urls are routed for enabled extensions regardless).
if [ "$BACKEND_EXISTED" -eq 1 ] && [ -e "$BACKUP_DIR/backend-pkgmgr/.installed" ]; then
  cp -a "$BACKUP_DIR/backend-pkgmgr/.installed" "$STAGE/.installed"
  ok "preserved .installed marker from the previous installation"
fi
rm -rf "$EXTENSIONS_DIR/pkgmgr"
mv "$STAGE" "$EXTENSIONS_DIR/pkgmgr"
ok "copied backend app to $EXTENSIONS_DIR/pkgmgr"

STEP="enrollment"
ENROLL_TRIED=1
# NOTE on running-server safety: migrations are applied through the OCS
# documented lifecycle while the server is LIVE; pkgmgr migrations are
# additive (create tables, no destructive ALTER), so the old code keeps
# serving until the manual restart printed in the summary.
# capture the output: on an upgrade failure rollback prints it so the
# operator sees which migrations ran against the NOT-rolled-back database
if [ "$ALREADY" -eq 1 ]; then
  if ! ENROLL_OUT="$("$PYTHON" "$MANAGEPY" extensions apply-migrations pkgmgr --noinput 2>&1)"; then
    printf '%s\n' "$ENROLL_OUT" >&2
    fail "extensions apply-migrations failed (upgrade)"
  fi
  ok "migrations applied (upgrade)"
else
  if ! ENROLL_OUT="$("$PYTHON" "$MANAGEPY" extensions install pkgmgr --noinput 2>&1)"; then
    printf '%s\n' "$ENROLL_OUT" >&2
    fail "extensions install failed"
  fi
  ok "registered + migrated"
fi
"$PYTHON" "$MANAGEPY" extensions enable pkgmgr
ok "enabled"

STEP="setup"
"$PYTHON" "$MANAGEPY" pkgmgr_setup
ok "template sections + scheduler row provisioned"

# backfill: ingest the EXISTING core inventory rows immediately so machines
# that reported before this install become visible without waiting for the
# next inventory/automation run. Prefer the pkgmgr_ingest management
# command when present; fall back to the ingestion module's sweep.
STEP="inventory backfill"
BACKFILL_OUT=""
if "$PYTHON" "$MANAGEPY" pkgmgr_ingest --help >/dev/null 2>&1; then
  if BACKFILL_OUT="$("$PYTHON" "$MANAGEPY" pkgmgr_ingest 2>&1)"; then
    ok "inventory backfill executed (pkgmgr_ingest)"
  else
    warn "inventory backfill (pkgmgr_ingest) failed - existing inventory may not be visible yet; the automation task retries:"
    printf '%s\n' "$BACKFILL_OUT" | head -5 | while IFS= read -r l; do warn "  $l"; done
  fi
else
  if BACKFILL_OUT="$("$PYTHON" "$MANAGEPY" shell -c \
    'from extensions.pkgmgr.ingestion import ingest_all_stale; n = ingest_all_stale(); print("PKGMGR_BACKFILL_OK %d" % n)' 2>&1)"; then
    ok "inventory backfill executed (ingest_all_stale sweep)"
  else
    warn "inventory backfill (ingest_all_stale) failed - existing inventory may not be visible yet; the automation task retries:"
    printf '%s\n' "$BACKFILL_OUT" | head -5 | while IFS= read -r l; do warn "  $l"; done
  fi
fi

if [ -n "$CONSOLE_EXT_DIR" ]; then
  STEP="frontend copy"
  mkdir -p "$CONSOLE_EXT_DIR"
  # same atomic staging swap as the backend copy (find: whitespace-safe)
  find "$CONSOLE_EXT_DIR" -maxdepth 1 -name '.pkgmgr-stage-*' -exec rm -rf {} + 2>/dev/null || true
  FSTAGE="$CONSOLE_EXT_DIR/.pkgmgr-stage-$$"
  rm -rf "$FSTAGE"
  cp -a "$FRONT_SRC" "$FSTAGE"
  rm -rf "$CONSOLE_EXT_DIR/pkgmgr"
  mv "$FSTAGE" "$CONSOLE_EXT_DIR/pkgmgr"
  ok "copied frontend module to $CONSOLE_EXT_DIR/pkgmgr"
fi

# ------------------------------------------------------- verification
# Success is NEVER claimed without post-install smoke checks.
STEP="verification"
ENABLED="$({ "$PYTHON" "$MANAGEPY" shell -c \
  'from extension.models import Extension; print(Extension.objects.filter(django_app="pkgmgr", enabled=True).count())' 2>/dev/null || true; } | tail -n1 | tr -d '[:space:]')"
[ "$ENABLED" = "1" ] || fail "extension row is not enabled after install"
ok "extension registered, enabled and migrations applied"

STEP="smoke checks"
# Django system check: a failure that mentions pkgmgr means THIS install
# is broken; a pre-existing non-pkgmgr failure is tolerated (warn only).
CHECK_OUT="$("$PYTHON" "$MANAGEPY" check 2>&1)" && CHECK_RC=0 || CHECK_RC=$?
if [ "$CHECK_RC" -ne 0 ]; then
  if printf '%s' "$CHECK_OUT" | grep -qi 'pkgmgr'; then
    fail "manage.py check reports pkgmgr errors: $(printf '%s\n' "$CHECK_OUT" | head -5)"
  fi
  warn "manage.py check fails for pre-existing (non-pkgmgr) reasons - continuing"
else
  ok "manage.py check passed"
fi

# serializer / view / url smoke check: importing the modules is not
# enough - every serializer class is INSTANTIATED and its .fields
# accessed (DRF builds fields lazily, so a broken field/source only
# surfaces here), and views/urls must import cleanly.
IMP_OUT="$("$PYTHON" "$MANAGEPY" shell -c '
import inspect
import extensions.pkgmgr.serializers as s
import extensions.pkgmgr.views
import extensions.pkgmgr.urls
from rest_framework import serializers as drf
count = 0
for name in dir(s):
    obj = getattr(s, name)
    if inspect.isclass(obj) and issubclass(obj, drf.BaseSerializer) \
            and obj is not drf.BaseSerializer \
            and getattr(obj, "__module__", "") == s.__name__:
        inst = obj()
        inst.fields
        count += 1
if count < 1:
    raise RuntimeError("no pkgmgr serializers found")
print("PKGMGR_IMPORTS_OK %d" % count)' 2>/dev/null || true)"
if printf '%s' "$IMP_OUT" | grep -q 'PKGMGR_IMPORTS_OK'; then
  ok "pkgmgr serializers instantiate (fields built) and views/urls import cleanly"
else
  fail "pkgmgr serializers/views/urls are broken (instantiation or import failed) - the install is broken"
fi

# route smoke check: every named pkgmgr route must be present in the
# resolver AND actually reverse() (tries both the bare name and the
# pkgmgr: namespace, so either mounting style is accepted). FAIL-CLOSED:
# only NoReverseMatch tries the next candidate - ANY other exception
# (ImproperlyConfigured, ImportError, ...) is a real error and fails the
# check instead of counting as a successful reverse.
ROUTE_OUT="$("$PYTHON" "$MANAGEPY" shell -c '
from django.urls import reverse, NoReverseMatch, get_resolver
from django.urls.resolvers import URLResolver
import extensions.pkgmgr.urls as u

def walk(patterns):
    for p in patterns:
        if isinstance(p, URLResolver):
            for q in walk(p.url_patterns):
                yield q
        else:
            yield p

names = set()
for p in walk(get_resolver().url_patterns):
    n = getattr(p, "name", None)
    if n:
        names.add(n)

def collect(patterns, into):
    for p in patterns:
        n = getattr(p, "name", None)
        if n:
            into.add(n)
        nested = getattr(p, "url_patterns", None)
        if nested:
            collect(nested, into)

required = set()
collect(u.urlpatterns, required)
if not required:
    # fallback ONLY for module layouts that expose no named patterns at
    # all - otherwise the required set is DERIVED from the installed
    # module, so renaming a route does not false-fail a healthy install
    for base in ("pkgpackage", "pkgmachine", "pkginstalled", "pkgjob", "pkgrepository"):
        required.add(base + "-list")

problems = []
for n in sorted(required):
    if n not in names:
        problems.append(n + " (not in resolver)")
        continue
    outcome = "missing"
    for cand in (n, "pkgmgr:" + n):
        # Detail and detail-action routes need a primary key to reverse;
        # a bare reverse() failing only for that reason is NOT a missing
        # route. Try bare first, then with a dummy pk (kwargs and args).
        for attempt in (lambda c: reverse(c),
                        lambda c: reverse(c, kwargs={"pk": 1}),
                        lambda c: reverse(c, args=[1])):
            try:
                attempt(cand)
                outcome = "ok"
                break
            except NoReverseMatch:
                continue
            except Exception as exc:
                # fail-closed: a real error is NOT a successful reverse
                outcome = "error: %s: %s" % (type(exc).__name__, exc)
                break
        if outcome == "ok":
            break
        if outcome.startswith("error:"):
            break
    if outcome != "ok":
        problems.append(n + " (" + outcome + ")")

if problems:
    print("PKGMGR_ROUTES_MISSING " + "; ".join(problems))
else:
    print("PKGMGR_ROUTES_OK %d" % len(required))' 2>/dev/null || true)"
if printf '%s' "$ROUTE_OUT" | grep -q 'PKGMGR_ROUTES_OK'; then
  ok "pkgmgr routes are mounted and reverse() cleanly"
else
  fail "pkgmgr routes are not mounted/reversible in the Django URL resolver: $ROUTE_OUT"
fi

# ------------------------------------------------------------- summary
echo
echo "Installed pkgmgr $VERSION successfully."
if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ] && [ -n "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
  # the backup is PRESERVED (delete it manually when satisfied)
  echo "Backup of the previous version kept at: $BACKUP_DIR"
else
  [ -n "$BACKUP_DIR" ] && rmdir "$BACKUP_DIR" 2>/dev/null || true
  echo "No previous installation existed - no backup was needed."
fi
echo
echo "Next steps:"
# Interactive default: offer to restart verified services (ask before
# restarting anything). Explicit flags skip the prompt; --yes never
# restarts without an explicit flag (unattended runs must not take
# downtime the operator did not sign up for).
if [ "$DO_RESTART" -ne 1 ] && [ "${#RESTART_UNITS[@]}" -eq 0 ] && [ "$ASSUME_YES" -ne 1 ] \
  && [ -t 0 ] && command -v systemctl >/dev/null 2>&1; then
  mapfile -t ASK_CANDS < <(detect_verified_units)
  if [ "${#ASK_CANDS[@]}" -gt 0 ]; then
    echo "Restart these services now so the new code is loaded?"
    printf '  - %s\n' "${ASK_CANDS[@]}"
    printf 'Restart? [y/N] '
    if ! read -r ANSWER; then
      echo
      echo "no answer - skipping the restart (restart manually)."
    else
      case "$ANSWER" in
        y|Y|yes|YES|j|J) DO_RESTART=1 ;;
        *) echo "skipped - restart the application server manually." ;;
      esac
    fi
  else
    echo "  (no systemd unit verifiably belongs to this backend;"
    echo "   restart the application server manually, or pass --restart-unit <unit>)"
  fi
fi
if [ "$DO_RESTART" -eq 1 ] || [ "${#RESTART_UNITS[@]}" -gt 0 ]; then
  # Restart ONLY explicit or verified units: auto-detected candidates
  # must demonstrably belong to THIS backend (ExecStart /
  # WorkingDirectory / Environment referencing the backend or python
  # path) - a blind name match could restart another extension's
  # service on a shared server. A restart failure must NOT trip the ERR
  # trap: the install itself is complete and the trap would roll it back.
  trap - ERR
  set +e
  if [ "$DO_RESTART" -eq 1 ] && ! command -v systemctl >/dev/null 2>&1; then
    warn "systemctl not found - this is not a systemd host (docker/supervisord/"
    warn "sysv/cron?): restart the OCS application server manually."
  fi
  declare -a RESTART_LIST=()
  if [ "${#RESTART_UNITS[@]}" -gt 0 ]; then
    for u in "${RESTART_UNITS[@]}"; do
      [ -n "$u" ] && RESTART_LIST+=("$u")
    done
  fi
  if [ "$DO_RESTART" -eq 1 ]; then
    # word-boundary 'ocs' match: a plain substring grep would also catch
    # docs.service / blocks.service / socks-proxy.service etc.
    while IFS= read -r u; do
      [ -n "$u" ] && RESTART_LIST+=("$u")
    done < <(systemctl list-units --type=service --no-legend --no-pager 2>/dev/null \
      | awk '{print $1}' | grep -iE '(^|[^a-z])ocs([^a-z]|$)|gunicorn|uvicorn|daphne|uwsgi' || true)
  fi
  declare -A SEEN=()
  RESTARTED_ANY=0
  if [ "${#RESTART_LIST[@]}" -gt 0 ]; then
  for u in "${RESTART_LIST[@]}"; do
    [ -n "$u" ] || continue
    [ -n "${SEEN[$u]:-}" ] && continue
    SEEN[$u]=1
    if ! systemctl show "$u" --no-pager >/dev/null 2>&1; then
      warn "unit '$u' not found - skipping"
      continue
    fi
    explicit=0
    if [ "${#RESTART_UNITS[@]}" -gt 0 ]; then
      for e in "${RESTART_UNITS[@]}"; do
        if [ "$e" = "$u" ]; then explicit=1; break; fi
      done
    fi
    if [ "$explicit" -eq 0 ]; then
      # auto-detected: verify the unit belongs to this backend. A BACKEND
      # path reference always counts; a PYTHON reference only counts when
      # the interpreter is backend-SPECIFIC (venv or under the backend
      # root) - a system interpreter like /usr/bin/python3 matches almost
      # every Python service on the host and would restart unrelated apps.
      props="$(systemctl show "$u" -p ExecStart -p WorkingDirectory -p Environment --no-pager 2>/dev/null)"
      if ! printf '%s' "$props" | grep -qF "$BACKEND" \
        && { [ "$PYTHON_UNIQUE" -ne 1 ] || ! printf '%s' "$props" | grep -qF "$PYTHON"; }; then
        warn "unit '$u' does not reference this backend ($BACKEND) - skipping (pass --restart-unit '$u' to force)"
        continue
      fi
    fi
    if systemctl restart "$u"; then ok "restarted $u"; RESTARTED_ANY=1
    else warn "failed to restart $u - restart it manually"; fi
  done
  fi
  if [ "$DO_RESTART" -eq 1 ] && [ "$RESTARTED_ANY" -ne 1 ]; then
    # fail VISIBLY, not silently: an empty/failed detection must never
    # leave the impression that the new code was loaded
    warn "no OCS systemd services were restarted - restart the application"
    warn "server manually so the new code is actually loaded."
  fi
  set -e
  trap 'fail "unexpected failure in step $STEP (line $LINENO)"' ERR
else
  echo "  - restart the OCS application server (so the new app is loaded)"
fi
echo "  - reload the console; the PkgMgr menu entry appears"
echo "  - grant the pkgmgr_* model permissions to the roles that need them"
echo "    (scope note: pkgmgr/README.md §Permissions)"
if [ -z "$CONSOLE_EXT_DIR" ]; then echo "  - console part still missing: rerun with --console <dir with public/extensions/>"; fi
echo "  - verify: $PYTHON $MANAGEPY shell -c 'import extensions.pkgmgr; print(\"import ok\")'"
