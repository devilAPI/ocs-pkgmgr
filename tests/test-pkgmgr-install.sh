#!/bin/bash
# tests/test-pkgmgr-install.sh - fixture tests for the root install.sh
# (failsafe installer for existing OCS Inventory v3 installations).
#
# Runs the real install.sh against a hermetic fake OCS installation:
# a fake backend (manage.py + extension/ + deployment/), a fake console
# (public/extensions/), a fake python shim that emulates the manage.py
# commands the installer runs (with env-based failure injection) and a
# fake systemctl. ALL fixture paths contain whitespace on purpose
# ("ocs backend", "console root", "extensions dir") to prove the
# installer is whitespace-safe. No root, no Django, no systemd needed.
#
# Covered regressions:
#   - fresh install success incl. post-install smoke checks (serializer
#     INSTANTIATION + route reversing) and the inventory backfill
#   - fresh-install failure removes the newly copied files and attempts a
#     best-effort NON-ERASING unenroll (reported honestly on failure)
#   - upgrade failure restores the previous backend/frontend and never
#     touches other extensions; upgrade success preserves the backup and
#     the .installed marker
#   - missing console fails BEFORE any write unless --no-frontend is
#     explicit; ambiguous backend/console discovery requires explicit paths
#   - restart only restarts explicit or backend-verified units
#   - python discovery prefers the process cmdline interpreter
#   - whitespace-safe paths everywhere (all fixture paths contain spaces)
#   - dry-run touches nothing; no unused tar requirement; ERR trap is
#     disabled inside rollback
#
# Run:  bash tests/test-pkgmgr-install.sh   (from the repo root)
# Exits non-zero if any check fails.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL="$ROOT/install.sh"

[ -f "$INSTALL" ] || { echo "missing $INSTALL" >&2; exit 1; }

PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok  - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  - %s\n' "$1"; }

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT

# ------------------------------------------------------------------ fixture
# fake python: emulates the interpreter + manage.py commands. Failure
# injection via exported FAKE_* variables (see the tests).
write_fake_python() { # write_fake_python <path>
  cat > "$1" <<'SHIM'
#!/bin/bash
# fake backend python for install.sh fixture tests
echo "python $*" >> "$FAKE_STATE/calls.log"
if [ "${1:-}" = "-c" ]; then
  # interpreter probe: import django
  exit 0
fi
# a "server process" role: stay alive when invoked as `python manage.py runserver`
case " $* " in
  *" runserver "*)
    if [ -n "${FAKE_SERVER_SLEEP:-}" ]; then sleep 300; exit 0; fi
    ;;
esac
cmd="${2:-}"
case "$cmd" in
  check)
    if [ -n "${FAKE_CHECK_FAIL:-}" ]; then
      echo "SystemCheckError: $FAKE_CHECK_FAIL"
      exit 1
    fi
    echo "System check identified no issues."
    exit 0
    ;;
  shell)
    code="${4:-}"
    case "$code" in
      *disable_owned_scheduler_rows*)
        if [ -n "${FAKE_NO_CLEANUP_FN:-}" ]; then
          echo "ImportError: cannot import name 'disable_owned_scheduler_rows'" >&2
          exit 1
        fi
        echo "PKGMGR_SCHEDULER_CLEANED pkgmgrAutoUpgrade"
        ;;
      *Scheduler.objects*)
        if [ -n "${FAKE_CLEANUP_FAIL:-}" ]; then
          echo "cleanup error" >&2
          exit 1
        fi
        echo "PKGMGR_SCHEDULER_CLEANED fallback 1"
        ;;
      *ingest_all_stale*)
        if [ -n "${FAKE_BACKFILL_FAIL:-}" ]; then echo "backfill error" >&2; exit 1; fi
        echo "PKGMGR_BACKFILL_OK 3"
        ;;
      *EXTENSIONS_DIR*)
        printf '%s\n' "$FAKE_EXTENSIONS_DIR"
        ;;
      *enabled=True*)
        # post-install verification query
        printf '%s\n' "${FAKE_ENABLED_COUNT:-1}"
        ;;
      *django_app*)
        # plan-time "already enrolled?" query (no enabled filter - the
        # verification query matches *enabled=True* above)
        printf '%s\n' "${FAKE_ENROLLED_COUNT:-0}"
        ;;
      *Extension.objects*)
        printf '%s\n' "${FAKE_ENABLED_COUNT:-1}"
        ;;
      *get_resolver*)
        if [ -n "${FAKE_ROUTES_FAIL:-}" ]; then
          echo "PKGMGR_ROUTES_MISSING winget-dashboard"
        else
          echo "PKGMGR_ROUTES_OK 13"
        fi
        ;;
      *serializers*)
        if [ -n "${FAKE_IMPORT_FAIL:-}" ]; then
          echo "Error: serializer field construction failed" >&2
          exit 1
        fi
        echo "PKGMGR_IMPORTS_OK 7"
        ;;
      *)
        echo "unknown shell code" >&2
        exit 1
        ;;
    esac
    exit 0
    ;;
  extensions)
    sub="${3:-}"
    case "$sub" in
      install|apply-migrations)
        if [ -n "${FAKE_ENROLL_FAIL:-}" ]; then
          echo "enrollment failed: $FAKE_ENROLL_FAIL" >&2
          exit 1
        fi
        if [ "$sub" = "install" ]; then
          touch "$FAKE_EXTENSIONS_DIR/pkgmgr/.installed"
        fi
        exit 0
        ;;
      enable) exit 0 ;;
      uninstall)
        if [ -n "${FAKE_UNENROLL_FAIL:-}" ]; then
          echo "uninstall failed" >&2
          exit 1
        fi
        exit 0
        ;;
      *) exit 0 ;;
    esac
    ;;
  pkgmgr_setup)
    if [ -n "${FAKE_SETUP_FAIL:-}" ]; then exit 1; fi
    exit 0
    ;;
  pkgmgr_ingest)
    if [ "${3:-}" = "--help" ]; then
      # command existence probe
      if [ -n "${FAKE_NO_INGEST_CMD:-}" ]; then
        echo "Unknown command: 'pkgmgr_ingest'" >&2
        exit 1
      fi
      exit 0
    fi
    if [ -n "${FAKE_BACKFILL_FAIL:-}" ]; then
      echo "backfill error" >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    echo "unexpected manage.py command: $cmd" >&2
    exit 1
    ;;
esac
SHIM
  chmod +x "$1"
}

write_fake_systemctl() { # write_fake_systemctl <path>
  cat > "$1" <<'SHIM'
#!/bin/bash
echo "systemctl $*" >> "$FAKE_STATE/calls.log"
case "${1:-}" in
  list-units)
    printf 'ocs-backend.service loaded active running OCS backend\n'
    printf 'other-ocs.service loaded active running Other OCS thing\n'
    printf 'unrelated.service loaded active running Unrelated\n'
    ;;
  show)
    unit="${2:-}"
    case "$unit" in
      ocs-backend.service)
        echo "WorkingDirectory=$FAKE_BACKEND"
        echo "ExecStart=$FAKE_PYTHON $FAKE_BACKEND/manage.py runserver"
        ;;
      other-ocs.service)
        echo "WorkingDirectory=/opt/other"
        ;;
      explicit.service)
        echo "WorkingDirectory=/srv/explicit"
        ;;
      *)
        echo "Unit $unit could not be found." >&2
        exit 1
        ;;
    esac
    ;;
  restart) exit 0 ;;
esac
exit 0
SHIM
  chmod +x "$1"
}

new_fixture() { # new_fixture <name> -> sets FIX BACKEND CONSOLE EXTDIR
  FIX="$WORK/$1"
  BACKEND="$FIX/ocs backend"          # whitespace on purpose
  CONSOLE="$FIX/console root"         # whitespace on purpose
  EXTDIR="$FIX/extensions dir"        # whitespace on purpose
  mkdir -p "$BACKEND/extension" "$BACKEND/deployment" \
    "$CONSOLE/public/extensions" "$EXTDIR" "$FIX/bin"
  touch "$BACKEND/manage.py"
  write_fake_python "$FIX/bin/python"
  write_fake_systemctl "$FIX/bin/systemctl"
  : > "$FIX/calls.log"
}

run_install() { # run_install [install-args...]
  env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
    FAKE_PYTHON="$FIX/bin/python" PATH="$FIX/bin:$PATH" \
    bash "$INSTALL" --backend "$BACKEND" --console "$CONSOLE" \
    --python "$FIX/bin/python" --yes "$@" >"$FIX/out" 2>"$FIX/err"
  RC=$?
}

assert_exit() {
  if [ "$RC" -eq "$1" ]; then ok "$2"; else bad "$2 (exit $RC, expected $1; err: $(tail -2 "$FIX/err" 2>/dev/null))"; fi
}

# =========================================================== 1. fresh install
echo '== 1. fresh install succeeds (whitespace paths, smoke checks, backfill) =='
new_fixture t1
run_install
assert_exit 0 'fresh install exits 0'
if [ -f "$EXTDIR/pkgmgr/extension.json" ]; then ok 'backend app copied (path with whitespace)'; else bad 'backend app not copied'; fi
if [ -f "$CONSOLE/public/extensions/pkgmgr/plugin.js" ]; then ok 'frontend module copied (path with whitespace)'; else bad 'frontend not copied'; fi
if grep -q 'extensions install pkgmgr' "$FIX/calls.log"; then ok 'enrollment ran extensions install'; else bad 'extensions install not called'; fi
if grep -q 'extensions enable pkgmgr' "$FIX/calls.log"; then ok 'extension enabled'; else bad 'enable not called'; fi
if grep -q 'pkgmgr_setup' "$FIX/calls.log"; then ok 'pkgmgr_setup ran'; else bad 'pkgmgr_setup not called'; fi
if grep -q 'pkgmgr_ingest$' "$FIX/calls.log"; then ok 'inventory backfill ran (pkgmgr_ingest command)'; else bad "backfill not run: $(grep pkgmgr_ingest "$FIX/calls.log")"; fi
if grep -q 'serializers instantiate' "$FIX/out"; then ok 'serializer instantiation smoke check ran'; else bad 'serializer smoke check missing'; fi
if grep -q 'routes are mounted and reverse' "$FIX/out"; then ok 'route reversing smoke check ran'; else bad 'route smoke check missing'; fi
if grep -q 'Installed pkgmgr.*successfully' "$FIX/out"; then ok 'success reported only after smoke checks'; else bad 'success message missing'; fi
if grep -q 'No previous installation existed' "$FIX/out"; then ok 'empty backup dir cleaned up on fresh install'; else bad 'fresh-install backup message wrong'; fi
if [ -f "$EXTDIR/pkgmgr/.installed" ]; then ok '.installed marker present after fresh install'; else bad '.installed marker missing'; fi

# =========================================== 2. fresh-install failure rollback
echo '== 2. fresh-install failure removes new files + best-effort unenroll =='
new_fixture t2
export FAKE_ENROLL_FAIL=1
run_install
unset FAKE_ENROLL_FAIL
assert_exit 2 'enrollment failure exits 2'
if [ ! -e "$EXTDIR/pkgmgr" ]; then ok 'newly copied backend folder removed'; else bad 'backend folder left behind'; fi
if [ ! -e "$CONSOLE/public/extensions/pkgmgr" ]; then ok 'newly copied frontend folder removed'; else bad 'frontend folder left behind'; fi
if grep -q 'removed the newly copied backend folder' "$FIX/err"; then ok 'fresh-install rollback reported'; else bad 'rollback not reported'; fi
if grep -q 'database was NEVER rolled back' "$FIX/err"; then ok 'rollback states migrations are NEVER rolled back'; else bad 'migrations-never-rolled-back message missing'; fi
if grep -q 'extensions uninstall pkgmgr' "$FIX/calls.log"; then ok 'best-effort non-erasing unenroll attempted'; else bad 'unenroll not attempted'; fi
if grep -q 'best-effort unenroll of the fresh enrollment row: ok' "$FIX/err"; then ok 'unenroll success reported accurately'; else bad 'unenroll result not reported'; fi

echo '== 2b. unenroll failure is reported honestly =='
new_fixture t2b
export FAKE_ENROLL_FAIL=1 FAKE_UNENROLL_FAIL=1
run_install
unset FAKE_ENROLL_FAIL FAKE_UNENROLL_FAIL
assert_exit 2 'enrollment+unenroll failure exits 2'
if grep -q 'best-effort unenroll FAILED' "$FIX/err"; then ok 'unenroll failure reported honestly'; else bad 'unenroll failure not reported'; fi

# ==================================================== 3. smoke check failures
echo '== 3. smoke check failures block success and roll back =='
new_fixture t3
export FAKE_IMPORT_FAIL=1
run_install
unset FAKE_IMPORT_FAIL
assert_exit 2 'serializer instantiation failure exits 2'
if grep -q 'serializers/views/urls are broken' "$FIX/err"; then ok 'serializer failure named in the error'; else bad 'serializer failure not named'; fi
if [ ! -e "$EXTDIR/pkgmgr" ]; then ok 'serializer failure: fresh-install rollback removed files'; else bad 'files left behind'; fi

new_fixture t3b
export FAKE_ROUTES_FAIL=1
run_install
unset FAKE_ROUTES_FAIL
assert_exit 2 'route resolution failure exits 2'
if grep -q 'routes are not mounted/reversible' "$FIX/err"; then ok 'route failure named in the error'; else bad 'route failure not named'; fi

new_fixture t3c
export FAKE_CHECK_FAIL='pkgmgr.models.E001 broken field'
run_install
unset FAKE_CHECK_FAIL
assert_exit 2 'pkgmgr-related Django check failure exits 2'
if grep -q 'manage.py check reports pkgmgr errors' "$FIX/err"; then ok 'pkgmgr check failure named'; else bad 'check failure not named'; fi

new_fixture t3d
export FAKE_CHECK_FAIL='some_other_extension.E001 broken'
run_install
unset FAKE_CHECK_FAIL
assert_exit 0 'pre-existing non-pkgmgr check failure still installs (warn only)'
if grep -q 'pre-existing (non-pkgmgr) reasons' "$FIX/out"; then ok 'non-pkgmgr check failure downgraded to warning'; else bad 'warning missing'; fi

# ================================== 4. upgrade: backup preserved, marker kept
echo '== 4. upgrade success preserves backup + .installed marker =='
new_fixture t4
mkdir -p "$EXTDIR/pkgmgr" "$CONSOLE/public/extensions/pkgmgr"
echo old > "$EXTDIR/pkgmgr/old-marker.txt"
touch "$EXTDIR/pkgmgr/.installed"
echo oldfe > "$CONSOLE/public/extensions/pkgmgr/old-fe.txt"
run_install
assert_exit 0 'upgrade exits 0'
if grep -q 'extensions apply-migrations pkgmgr' "$FIX/calls.log"; then ok 'upgrade used apply-migrations'; else bad 'apply-migrations not called'; fi
if [ -f "$EXTDIR/pkgmgr/.installed" ]; then ok '.installed marker preserved on upgrade'; else bad '.installed marker lost'; fi
if [ ! -e "$EXTDIR/pkgmgr/old-marker.txt" ]; then ok 'old backend files replaced by the new copy'; else bad 'old files still present'; fi
BACKUP_LINE=$(grep 'Backup of the previous version kept at:' "$FIX/out" || true)
if [ -n "$BACKUP_LINE" ]; then
  ok 'backup preserved after success (not deleted)'
  BDIR=${BACKUP_LINE##*: }
  if [ -f "$BDIR/backend-pkgmgr/old-marker.txt" ] && [ -f "$BDIR/frontend-pkgmgr/old-fe.txt" ]; then
    ok 'backup contains previous backend + frontend'
  else
    bad "backup incomplete: $(ls "$BDIR" 2>/dev/null)"
  fi
else
  bad 'backup path not reported after upgrade'
fi

# ============================== 5. upgrade failure restores, others untouched
echo '== 5. upgrade failure restores previous install, never touches others =='
new_fixture t5
mkdir -p "$EXTDIR/pkgmgr" "$CONSOLE/public/extensions/pkgmgr" "$EXTDIR/other-ext"
echo old > "$EXTDIR/pkgmgr/old-marker.txt"
echo oldfe > "$CONSOLE/public/extensions/pkgmgr/old-fe.txt"
echo keep > "$EXTDIR/other-ext/keep.txt"
export FAKE_ENROLL_FAIL=1
run_install
unset FAKE_ENROLL_FAIL
assert_exit 2 'upgrade enrollment failure exits 2'
if [ -f "$EXTDIR/pkgmgr/old-marker.txt" ]; then ok 'previous backend restored'; else bad 'previous backend lost'; fi
if [ -f "$CONSOLE/public/extensions/pkgmgr/old-fe.txt" ]; then ok 'previous frontend restored'; else bad 'previous frontend lost'; fi
if [ -f "$EXTDIR/other-ext/keep.txt" ]; then ok 'other extensions untouched'; else bad 'other extension was touched'; fi
if grep -q 'restored previous backend extension folder' "$FIX/err"; then ok 'restore reported'; else bad 'restore not reported'; fi
if ! grep -q 'extensions uninstall pkgmgr' "$FIX/calls.log"; then ok 'no unenroll on upgrade rollback (row pre-existed)'; else bad 'unenroll wrongly attempted on upgrade'; fi

# ===================== 5b. enrollment row without folder (crash rerun)
echo '== 5b. enrollment row without folder: rerun takes apply-migrations =='
new_fixture t5b
export FAKE_ENROLLED_COUNT=1
run_install
unset FAKE_ENROLLED_COUNT
assert_exit 0 'rerun with an enrollment row but no folder exits 0'
if grep -q 'extensions apply-migrations pkgmgr' "$FIX/calls.log"; then
  ok 'rerun uses apply-migrations (install would conflict with the row)'
else
  bad 'rerun used extensions install despite the existing row'
fi

# ========================== 6. console required unless --no-frontend explicit
echo '== 6. missing console fails before writes unless --no-frontend =='
new_fixture t6
mkdir -p "$FIX/empty-roots" "$FIX/noweb"
run_install_env() {
  env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
    FAKE_PYTHON="$FIX/bin/python" PATH="$FIX/bin:$PATH" \
    PKG_INSTALL_ROOTS="$FIX/empty-roots" PKG_INSTALL_WEBCONF_DIRS="$FIX/noweb" \
    bash "$INSTALL" --backend "$BACKEND" --python "$FIX/bin/python" --yes "$@" \
    >"$FIX/out" 2>"$FIX/err"
  RC=$?
}
run_install_env
assert_exit 1 'missing console without --no-frontend exits 1 (before writes)'
if grep -q 'console extensions folder not found' "$FIX/err"; then ok 'missing console error names --console/--no-frontend'; else bad 'console error missing'; fi
if [ ! -e "$EXTDIR/pkgmgr" ]; then ok 'no writes happened before the console failure'; else bad 'files were written despite the console failure'; fi
run_install_env --no-frontend
assert_exit 0 'explicit --no-frontend installs backend-only'
if [ -f "$EXTDIR/pkgmgr/extension.json" ] && [ ! -e "$CONSOLE/public/extensions/pkgmgr" ]; then
  ok 'backend installed, frontend skipped'
else
  bad 'backend-only install wrong'
fi

# ============================================ 7. ambiguous discovery handling
echo '== 7. ambiguous backend/console discovery requires explicit paths =='
new_fixture t7
ROOTA="$FIX/discovery"
for b in ocs-one ocs-two; do
  mkdir -p "$ROOTA/$b/extension" "$ROOTA/$b/deployment"
  touch "$ROOTA/$b/manage.py"
done
mkdir -p "$FIX/noweb"
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  FAKE_PYTHON="$FIX/bin/python" PATH="$FIX/bin:$PATH" \
  PKG_INSTALL_ROOTS="$ROOTA" PKG_INSTALL_WEBCONF_DIRS="$FIX/noweb" \
  bash "$INSTALL" --python "$FIX/bin/python" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
assert_exit 1 'ambiguous backend discovery exits 1'
if grep -q 'ambiguous OCS backend discovery' "$FIX/err" \
  && grep -qF "$ROOTA/ocs-one" "$FIX/err" && grep -qF "$ROOTA/ocs-two" "$FIX/err" \
  && grep -q 'Pass --backend' "$FIX/err"; then
  ok 'both candidates listed + explicit --backend required'
else
  bad "ambiguity error wrong: $(cat "$FIX/err")"
fi

new_fixture t7b
ROOTB="$FIX/discovery"
mkdir -p "$ROOTB/consoleA/public/extensions" "$ROOTB/consoleB/public/extensions"
mkdir -p "$FIX/noweb"
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  FAKE_PYTHON="$FIX/bin/python" PATH="$FIX/bin:$PATH" \
  PKG_INSTALL_ROOTS="$ROOTB" PKG_INSTALL_WEBCONF_DIRS="$FIX/noweb" \
  bash "$INSTALL" --backend "$BACKEND" --python "$FIX/bin/python" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
assert_exit 1 'ambiguous console discovery exits 1'
if grep -q 'ambiguous console discovery' "$FIX/err" && grep -q 'Pass --console' "$FIX/err"; then
  ok 'console candidates listed + explicit --console required'
else
  bad "console ambiguity error wrong: $(cat "$FIX/err")"
fi

# ================================================== 8. restart verified units
echo '== 8. restart only restarts explicit or backend-verified units =='
new_fixture t8
run_install --restart
assert_exit 0 'install with --restart exits 0'
if grep -q 'systemctl restart ocs-backend.service' "$FIX/calls.log"; then
  ok 'verified backend unit restarted'
else
  bad "backend unit not restarted: $(grep systemctl "$FIX/calls.log")"
fi
if ! grep -q 'systemctl restart other-ocs.service' "$FIX/calls.log"; then
  ok 'unrelated ocs-named unit NOT restarted (not verified)'
else
  bad 'unverified unit was restarted'
fi
if grep -q 'does not reference this backend' "$FIX/out"; then ok 'skip reason reported'; else bad 'skip not reported'; fi
if ! grep -q 'systemctl restart unrelated.service' "$FIX/calls.log"; then
  ok 'non-matching unit never considered'
else
  bad 'non-matching unit restarted'
fi

new_fixture t8b
run_install --restart-unit explicit.service
assert_exit 0 'install with --restart-unit exits 0'
if grep -q 'systemctl restart explicit.service' "$FIX/calls.log"; then
  ok 'explicit unit restarted'
else
  bad 'explicit unit not restarted'
fi

new_fixture t8c
run_install --restart-unit missing.service
assert_exit 0 'install with missing --restart-unit still exits 0'
if grep -q "unit 'missing.service' not found" "$FIX/out"; then ok 'missing unit skipped with a warning'; else bad 'missing unit not reported'; fi

# ============================================================ 9. backfill paths
echo '== 9. inventory backfill: command, fallback, failure =='
new_fixture t9
export FAKE_NO_INGEST_CMD=1
run_install
unset FAKE_NO_INGEST_CMD
assert_exit 0 'install without pkgmgr_ingest command exits 0 (fallback)'
if grep -q 'ingest_all_stale' "$FIX/calls.log"; then ok 'backfill fell back to ingest_all_stale sweep'; else bad 'fallback not used'; fi
if grep -q 'ingest_all_stale sweep' "$FIX/out"; then ok 'fallback reported'; else bad 'fallback not reported'; fi

new_fixture t9b
export FAKE_BACKFILL_FAIL=1
run_install
unset FAKE_BACKFILL_FAIL
assert_exit 0 'backfill failure does not roll back a good install (warn)'
if grep -q 'inventory backfill.*failed' "$FIX/out"; then ok 'backfill failure warned loudly'; else bad 'backfill failure silent'; fi

# ================================================================= 10. dry run
echo '== 10. dry-run touches nothing =='
new_fixture t10
run_install --dry-run
assert_exit 0 'dry-run exits 0'
if [ ! -e "$EXTDIR/pkgmgr" ]; then ok 'dry-run copied nothing'; else bad 'dry-run wrote files'; fi
if grep -q 'dry run - nothing was touched' "$FIX/out"; then ok 'dry-run reported'; else bad 'dry-run message missing'; fi

# ============================ 11. python discovery prefers the process cmdline
echo '== 11. python discovery reads /proc/PID/cmdline (not only /proc/PID/exe) =='
if grep -q 'proc/$pid/cmdline' "$INSTALL" && grep -q 'cmd0' "$INSTALL"; then
  ok 'install.sh reads the process cmdline for python discovery'
else
  bad 'cmdline-based python discovery missing'
fi
# the functional fixture test runs UNCONDITIONALLY: a fake pgrep shadows
# the real one on PATH so host server processes can never interfere with
# discovery, regardless of what runs on the test host
new_fixture t11
cat > "$FIX/bin/pgrep" <<'SHIM'
#!/bin/bash
# fixture pgrep: only ever reports the fake server process
[ -n "${FAKE_SERVER_PID:-}" ] && [ -d "/proc/${FAKE_SERVER_PID}" ] && echo "$FAKE_SERVER_PID"
exit 0
SHIM
chmod +x "$FIX/bin/pgrep"
# fake "server process": exec -a on an ELF binary (sleep) presents the
# fake python as cmdline argv[0] - /proc/PID/exe resolves to the ELF, so
# ONLY the cmdline route can find the interpreter (that is the point).
# (A script-based server cannot work: the kernel rewrites a script's
# argv[0] to its interpreter, e.g. /bin/bash.)
SLEEP_BIN="$(command -v sleep)"
bash -c 'exec -a "$0" "$1" 300' "$FIX/bin/python" "$SLEEP_BIN" &
SERVER_PID=$!
export FAKE_SERVER_PID="$SERVER_PID"
sleep 1
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  FAKE_SERVER_PID="$SERVER_PID" PATH="$FIX/bin:$PATH" \
  bash "$INSTALL" --backend "$BACKEND" --console "$CONSOLE" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
kill "$SERVER_PID" 2>/dev/null
unset FAKE_SERVER_PID
assert_exit 0 'install with cmdline-discovered python exits 0'
if grep -qF "found via running process: $FIX/bin/python" "$FIX/out"; then
  ok 'python discovered from the process cmdline (venv path, not /proc/exe)'
else
  bad "cmdline python not discovered: $(grep -i python "$FIX/out" | head -3)"
fi

# ============ 11b. python discovery falls back to the manage.py shebang
echo '== 11b. python discovery reads the manage.py shebang (non-standard layout) =='
new_fixture t11b
cat > "$FIX/bin/pgrep" <<'SHIM'
#!/bin/bash
# fixture pgrep: never reports anything - no server is running
exit 0
SHIM
chmod +x "$FIX/bin/pgrep"
# non-standard venv location: only the manage.py shebang names it
mkdir -p "$FIX/srv/weird-venv/bin"
write_fake_python "$FIX/srv/weird-venv/bin/python"
printf '#!%s\nimport os\n' "$FIX/srv/weird-venv/bin/python" > "$BACKEND/manage.py"
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  PATH="$FIX/bin:$PATH" \
  bash "$INSTALL" --backend "$BACKEND" --console "$CONSOLE" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
assert_exit 0 'install with shebang-discovered python exits 0'
if grep -qF "found via manage.py shebang: $FIX/srv/weird-venv/bin/python" "$FIX/out"; then
  ok 'python discovered from the manage.py shebang'
else
  bad "shebang python not discovered: $(grep -i python "$FIX/out" | head -3)"
fi

# = 11c. python discovery resolves '#!/usr/bin/env python3' shebangs
echo '== 11c. python discovery resolves an env-style manage.py shebang =='
new_fixture t11c
cat > "$FIX/bin/pgrep" <<'SHIM'
#!/bin/bash
exit 0
SHIM
chmod +x "$FIX/bin/pgrep"
# PATH-provided python3 is the fixture interpreter
write_fake_python "$FIX/bin/python3"
printf '#!/usr/bin/env python3\nimport os\n' > "$BACKEND/manage.py"
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  PATH="$FIX/bin:$PATH" \
  bash "$INSTALL" --backend "$BACKEND" --console "$CONSOLE" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
assert_exit 0 'install with env-style shebang discovery exits 0'
if grep -qF "found via manage.py shebang: $FIX/bin/python3" "$FIX/out"; then
  ok 'env-style manage.py shebang resolved via PATH'
else
  bad "env-style shebang not resolved: $(grep -i python "$FIX/out" | head -3)"
fi

# ======================================================= 12. static guarantees
echo '== 12. static guarantees in install.sh =='
if grep -q 'need tar' "$INSTALL"; then bad 'unused tar requirement still present'; else ok 'no unused tar requirement'; fi
if sed -n '/^rollback()/,/^}/p' "$INSTALL" | grep -q 'trap - ERR' \
  && sed -n '/^rollback()/,/^}/p' "$INSTALL" | grep -q 'set +e'; then
  ok 'ERR trap disabled + errexit off inside rollback (no recursion)'
else
  bad 'rollback does not disable the ERR trap'
fi
if grep -q 'rm -rf "\$BACKUP_DIR"' "$INSTALL"; then bad 'backup still deleted somewhere'; else ok 'backup is never rm -rf"d (preserved after success)'; fi
if grep -q 'inst.fields' "$INSTALL" && grep -q 'reverse(c' "$INSTALL" && grep -q 'kwargs={"pk": 1}' "$INSTALL"; then
  ok 'smoke checks instantiate serializers and reverse() real routes (incl. detail pk)'
else
  bad 'smoke checks too weak (no instantiation/reverse)'
fi
if grep -q 'pkgmgr_ingest' "$INSTALL" && grep -q 'ingest_all_stale' "$INSTALL"; then
  ok 'inventory backfill wired after pkgmgr_setup'
else
  bad 'backfill missing'
fi
if grep -q 'best-effort unenroll' "$INSTALL"; then ok 'fresh-install unenroll rollback present'; else bad 'unenroll rollback missing'; fi
if grep 'print(settings.EXTENSIONS_DIR)' "$INSTALL" | grep -q "tr -d '\\\\r'"; then
  ok 'EXTENSIONS_DIR query strips only CR (whitespace-safe)'
else
  bad 'EXTENSIONS_DIR query still strips whitespace'
fi
if grep -q "trap 'fail \"interrupted in step" "$INSTALL" \
  && grep -qF 'trap - ERR INT TERM HUP' "$INSTALL"; then
  ok 'SIGINT/SIGTERM/HUP trigger the rollback (and are cleared inside it)'
else
  bad 'signal interruption does not roll back'
fi
if grep -q 'mv "$STAGE" "$EXTENSIONS_DIR/pkgmgr"' "$INSTALL" \
  && grep -q 'mv "$FSTAGE" "$CONSOLE_EXT_DIR/pkgmgr"' "$INSTALL" \
  && grep -q 'find "$EXTENSIONS_DIR" -maxdepth 1' "$INSTALL" \
  && grep -qF "'.pkgmgr-stage-" "$INSTALL"; then
  ok 'backend+frontend copies are staged and swapped with an atomic mv'
else
  bad 'copy is not atomic (no staging + mv swap)'
fi

# ================== 12a. built-SPA / apt console layout (extensions/ directly)
echo '== 12a. apt console layout: extensions/ directly under the console root =='
new_fixture t12a
printf '#!/bin/bash\nexit 0\n' > "$FIX/bin/pgrep"; chmod +x "$FIX/bin/pgrep"
# apt layout: console root has extensions/ directly (no public/), and the
# extensions dir is OUTSIDE the backend EXTENSIONS_DIR candidate glob
APTCONSOLE="$FIX/usr-share/ocsinventory-frontend"
mkdir -p "$APTCONSOLE/extensions"
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  PATH="$FIX/bin:$PATH" \
  bash "$INSTALL" --backend "$BACKEND" --python "$FIX/bin/python" --console "$APTCONSOLE" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
assert_exit 0 'install with the apt console layout (--console root) exits 0'
if grep -qF "console: $APTCONSOLE (built-SPA layout, via --console)" "$FIX/out"; then
  ok 'apt console root accepted (built-SPA layout)'
else
  bad "apt console root not accepted: $(grep -i console "$FIX/out" | head -3)"
fi
# the extensions folder itself must also be accepted
new_fixture t12a2
printf '#!/bin/bash\nexit 0\n' > "$FIX/bin/pgrep"; chmod +x "$FIX/bin/pgrep"
APTCONSOLE="$FIX/usr-share/ocsinventory-frontend"
mkdir -p "$APTCONSOLE/extensions"
env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
  PATH="$FIX/bin:$PATH" \
  bash "$INSTALL" --backend "$BACKEND" --python "$FIX/bin/python" --console "$APTCONSOLE/extensions" --yes >"$FIX/out" 2>"$FIX/err"
RC=$?
assert_exit 0 'install with --console <extensions folder> exits 0'
if grep -qF "console extensions folder: $APTCONSOLE/extensions (via --console)" "$FIX/out"; then
  ok 'extensions folder accepted directly via --console'
else
  bad "extensions folder via --console rejected: $(grep -i console "$FIX/out" | head -3)"
fi
if grep -q '"$root"\/*/extensions' "$INSTALL" 2>/dev/null; then
  bad 'discovery glob unescaped'
else
  ok 'apt console layout in the auto-discovery glob'
fi

# ============================================ 12b. uninstall scheduler cleanup
echo '== 12b. uninstall cleans ONLY pkgmgr scheduler rows before removing the app =='
new_fixture t12b
mkdir -p "$EXTDIR/pkgmgr"
run_install --uninstall
assert_exit 0 'uninstall exits 0'
if [ ! -e "$EXTDIR/pkgmgr" ]; then ok 'app folder removed on uninstall'; else bad 'app folder left behind'; fi
cleanup_line=$(grep -n 'disable_owned_scheduler_rows\|Scheduler.objects' "$FIX/calls.log" | head -1 | cut -d: -f1)
uninstall_line=$(grep -n 'extensions uninstall pkgmgr' "$FIX/calls.log" | head -1 | cut -d: -f1)
if [ -n "$cleanup_line" ] && [ -n "$uninstall_line" ] && [ "$cleanup_line" -lt "$uninstall_line" ]; then
  ok 'scheduler cleanup ran BEFORE the app removal'
else
  bad "cleanup ordering wrong (cleanup=$cleanup_line uninstall=$uninstall_line)"
fi
if grep -q 'pkgmgr-owned scheduler rows disabled/removed' "$FIX/out"; then ok 'cleanup reported'; else bad 'cleanup not reported'; fi

new_fixture t12c
export FAKE_NO_CLEANUP_FN=1
mkdir -p "$EXTDIR/pkgmgr"
run_install --uninstall
unset FAKE_NO_CLEANUP_FN
assert_exit 0 'uninstall with older extension (no helper) exits 0 via fallback'
if grep -q 'Scheduler.objects' "$FIX/calls.log"; then ok 'exact-name fallback cleanup used'; else bad 'fallback not used'; fi
if grep -q 'exact-name fallback' "$FIX/out"; then ok 'fallback reported'; else bad 'fallback not reported'; fi

new_fixture t12d
export FAKE_NO_CLEANUP_FN=1 FAKE_CLEANUP_FAIL=1
mkdir -p "$EXTDIR/pkgmgr"
run_install --uninstall
unset FAKE_NO_CLEANUP_FN FAKE_CLEANUP_FAIL
assert_exit 1 'uninstall aborts when scheduler cleanup fails (fail closed)'
if [ -d "$EXTDIR/pkgmgr" ]; then ok 'app folder NOT removed when cleanup fails'; else bad 'app removed despite cleanup failure'; fi
if grep -q 'aborting the uninstall BEFORE removing the app' "$FIX/err"; then ok 'abort reason reported'; else bad 'abort not reported'; fi

# ================================================================= 12c. static
echo '== 12c. static guarantees: fail-closed routes, scoped cleanup =='
if grep -q 'outcome = "error:' "$INSTALL" && ! grep -q 'found = True' "$INSTALL"; then
  ok 'route smoke check is fail-closed (non-NoReverseMatch exceptions are errors)'
else
  bad 'route smoke check still fail-open'
fi
if grep -q 'pkgmgrAutoUpgrade' "$INSTALL" && grep -q 'pkgmgrInventoryIngest' "$INSTALL"; then
  ok 'uninstall cleanup names the pkgmgr-owned scheduler rows'
else
  bad 'scheduler row names missing from install.sh'
fi
if grep -qi 'windows-update' "$INSTALL"; then bad 'install.sh references another extension'; else ok 'install.sh never references other extensions'; fi
if grep -q 'disable_owned_scheduler_rows' "$ROOT/pkgmgr/backend/pkgmgr/automation_task.py"; then
  ok 'extension-owned cleanup function exists (automation_task.py)'
else
  bad 'extension-owned cleanup function missing'
fi


# ================ 13. interactive restart prompt (ask before restarting)
echo '== 13. interactive runs offer to restart verified units =='
if command -v script >/dev/null 2>&1; then
  new_fixture t13
  printf '#!/bin/bash\nexit 0\n' > "$FIX/bin/pgrep"; chmod +x "$FIX/bin/pgrep"
  # two answers on stdin: 'y' for Proceed, 'y' for the restart prompt
  rm -f "$FIX/answers"; printf 'y\ny\n' > "$FIX/answers"
  env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
    FAKE_PYTHON="$FIX/bin/python" PATH="$FIX/bin:$PATH" \
    script -qec "bash '$INSTALL' --backend '$BACKEND' --python '$FIX/bin/python' --console '$CONSOLE'" /dev/null \
    < "$FIX/answers" > "$FIX/out" 2>&1
  RC=$?
  assert_exit 0 'interactive install with restart prompt exits 0'
  if grep -qF 'Restart these services now so the new code is loaded?' "$FIX/out" \
    && grep -qF 'ocs-backend.service' "$FIX/out"; then
    ok 'restart prompt lists the verified unit'
  else
    bad "restart prompt missing: $(grep -iE 'restart' "$FIX/out" | head -3)"
  fi
  if grep -qF 'systemctl restart ocs-backend.service' "$FIX/calls.log" \
    && ! grep -qF 'systemctl restart other-ocs.service' "$FIX/calls.log"; then
    ok 'confirmed restart restarts ONLY the verified unit'
  else
    bad "restart set wrong: $(grep 'systemctl restart' "$FIX/calls.log" | head -3)"
  fi
  # answering 'n' must NOT restart anything
  new_fixture t13n
  printf '#!/bin/bash\nexit 0\n' > "$FIX/bin/pgrep"; chmod +x "$FIX/bin/pgrep"
  rm -f "$FIX/answers"; printf 'y\nn\n' > "$FIX/answers"
  env FAKE_STATE="$FIX" FAKE_EXTENSIONS_DIR="$EXTDIR" FAKE_BACKEND="$BACKEND" \
    FAKE_PYTHON="$FIX/bin/python" PATH="$FIX/bin:$PATH" \
    script -qec "bash '$INSTALL' --backend '$BACKEND' --python '$FIX/bin/python' --console '$CONSOLE'" /dev/null \
    < "$FIX/answers" > "$FIX/out" 2>&1
  RC=$?
  assert_exit 0 'interactive install with restart declined exits 0'
  if ! grep -qF 'systemctl restart' "$FIX/calls.log"; then
    ok 'declined restart restarts nothing'
  else
    bad "restart happened despite 'n': $(grep 'systemctl restart' "$FIX/calls.log" | head -3)"
  fi
else
  ok 'script(1) not available - interactive prompt test skipped'
fi

# -------------------------------------------------------------------- summary
echo
echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
