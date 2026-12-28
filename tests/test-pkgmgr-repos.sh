#!/bin/bash
# tests/test-pkgmgr-repos.sh - fixture tests for the pkgmgr repository
# registration scripts (linux/repo-add.sh and win/repo-add.ps1).
#
# Runs the real repo-add.sh against a hermetic fake environment copied from
# tests/test-pkgmgr-linux.sh: a temp bin dir with fake package-manager shims
# plus symlinks for the coreutils the script needs (python3 is REAL - the
# JSON parsing must work), a temp log dir and temp target dirs (env
# overrides PKG_LOG_DIR / PKG_APT_DIR / PKG_KEYRINGS_DIR / PKG_PACMAN_DIR /
# PKG_PACMAN_MAIN / PKG_DNF_DIR / PKG_STATE_DIR keep the run away from /etc,
# /usr/share and /var/lib). No root and no real package manager required.
#
# Covered behavior (regression tests for the repo/installer hardening):
#   - apt/pacman/dnf config writes are atomic and transactional: failure
#     injection (key fetch, key import/verify, config write, Include
#     update, cache refresh) proves the PREVIOUS working configuration
#     survives
#   - pacman maintains an idempotent "Include = <conf>" line in
#     pacman.conf (pacman.d/*.conf is not auto-read) and NEVER runs
#     "pacman -Sy" alone
#   - pacman imports + locally signs + verifies the signing key BEFORE
#     exposing any config
#   - dnf emits gpgcheck=1 when key_url is configured
#   - flatpak compares name+URL, tracks ownership in a state file, never
#     modifies a same-name foreign remote and fails closed when ownership
#     is ambiguous or the remote list cannot be enumerated
#   - refresh failures (apt-get update / dnf makecache / flatpak
#     remote-add|modify) are never reported as success
#   - an unwritable log file cannot prevent commands (tmo uses fd 3)
#   - client-side validation of url/key_url/suite/components
#
# repo-add.ps1 is checked as text (param block, winget commands, name
# validation, fail-closed list, tree kill, no untimed fallback, secure
# logging) and, when pwsh/powershell is available, syntax-checked and
# exercised functionally against a fake winget shim; without pwsh the
# functional block prints an "ok ... skipped" line and counts as ok.
#
# Run:  bash tests/test-pkgmgr-repos.sh   (from the repo root)
# Exits non-zero if any check fails.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ADD="$ROOT/pkgmgr/backend/pkgmgr/scripts/linux/repo-add.sh"
REPO_ADD_PS1="$ROOT/pkgmgr/backend/pkgmgr/scripts/win/repo-add.ps1"

[ -f "$REPO_ADD" ] || { echo "missing $REPO_ADD" >&2; exit 1; }
[ -f "$REPO_ADD_PS1" ] || { echo "missing $REPO_ADD_PS1" >&2; exit 1; }

PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok  - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  - %s\n' "$1"; }

WORK="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

# tools the script needs inside the sandbox PATH (deliberately NO managers)
COREUTILS="bash date mkdir cat tr awk grep sed sort head tail rm timeout python3 mktemp cp mv dirname touch sleep chmod"

new_sandbox() { # $1 sandbox name -> sets SB BIN LOGS APTD KEYS PACD DNFD CALLS ERRF
  SB="$WORK/$1"
  BIN="$SB/bin"; LOGS="$SB/logs"; APTD="$SB/apt-sources.d"; KEYS="$SB/keyrings"
  PACD="$SB/pacman.d"; DNFD="$SB/yum.repos.d"; CALLS="$SB/calls.log"; ERRF="$SB/stderr"
  mkdir -p "$BIN" "$LOGS"
  : > "$CALLS"
  local t p
  for t in $COREUTILS; do
    p="$(command -v "$t" 2>/dev/null)"
    [ -n "$p" ] && ln -sf "$p" "$BIN/$t"
  done
}

fake() { # fake <name>: create an executable shim from stdin
  local name=$1
  rm -f "$BIN/$name"   # replace a symlinked coreutils if present
  cat > "$BIN/$name"
  chmod +x "$BIN/$name"
}

run_repo_add() { # run_repo_add <def-json-string> [EXTRA_ENV=val ...]
  local def=$1; shift
  printf '%s' "$def" > "$SB/def.json"
  OUT="$(env PATH="$BIN" PKG_LOG_DIR="$LOGS" PKG_APT_DIR="$APTD" \
    PKG_KEYRINGS_DIR="$KEYS" PKG_PACMAN_DIR="$PACD" PKG_DNF_DIR="$DNFD" \
    PKG_APT_MAIN_LIST="$SB/apt-main.list" PKG_PACMAN_MAIN="$SB/pacman-main.conf" \
    PKG_STATE_DIR="$SB/state" FAKE_STATE="$SB" "$@" \
    bash "$REPO_ADD" "$SB/def.json" 2>"$ERRF")"
  RC=$?
}

assert_no_stdout() { # success cases must never write stdout
  if [ -z "$OUT" ]; then ok "$1"; else bad "$1 (stdout was: '$OUT')"; fi
}

assert_exit() { # assert_exit <expected-rc> <description>
  if [ "$RC" -eq "$1" ]; then ok "$2"; else bad "$2 (exit $RC, expected $1)"; fi
}

assert_file_equals() { # assert_file_equals <file> <expected-content>
  printf '%s\n' "$2" > "$SB/expected"
  if diff -u "$SB/expected" "$1" >/dev/null 2>&1; then
    ok "$3"
  else
    bad "$3 (content: $(cat "$1" 2>/dev/null))"
  fi
}

called() { grep -qF "$1" "$CALLS" 2>/dev/null; }

calls() { # number of recorded shim invocations whose line starts with $1
  local n
  n=$(grep -c "^$1 " "$CALLS" 2>/dev/null)
  echo "${n:-0}"
}

# ---------------------------------------------------------------- fake shims

mk_curl() {
  fake curl <<'EOF'
#!/bin/bash
echo "curl $*" >> "$FAKE_STATE/calls.log"
echo "-----BEGIN PGP PUBLIC KEY BLOCK-----"
echo "mQINBFakeKeyBody"
echo "-----END PGP PUBLIC KEY BLOCK-----"
exit 0
EOF
}

mk_curl_fail() {
  fake curl <<'EOF'
#!/bin/bash
echo "curl $*" >> "$FAKE_STATE/calls.log"
echo "curl: (7) Failed to connect" >&2
exit 1
EOF
}

mk_gpg() {
  fake gpg <<'EOF'
#!/bin/bash
echo "gpg $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "--dearmor" ]; then
  cat
  exit 0
fi
if [ "$1" = "--show-keys" ]; then
  echo "pub   rsa4096 2024-01-01 [SC]"
  echo "      Key fingerprint = ABCD 1234 EF56 7890 ABCD EF01 2345 6789 ABCD EF01"
  echo "uid   pkgmgr fixture key"
  exit 0
fi
exit 0
EOF
}

mk_apt_get() {
  fake apt-get <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
exit 0
EOF
}

mk_apt_get_fail() {
  fake apt-get <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
echo "apt-get: repo refresh failed" >&2
exit 1
EOF
}

mk_pacman() {
  fake pacman <<'EOF'
#!/bin/bash
echo "pacman $*" >> "$FAKE_STATE/calls.log"
exit 0
EOF
}

mk_pacman_key() {
  fake pacman-key <<'EOF'
#!/bin/bash
echo "pacman-key $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "--finger" ]; then
  # echo the requested fingerprint back: the key is in the keyring
  echo "pub   rsa4096 2024-01-01 [SC]"
  echo "      $2"
  exit 0
fi
exit 0
EOF
}

mk_dnf() {
  fake dnf <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$FAKE_STATE/calls.log"
exit 0
EOF
}

mk_dnf_fail() {
  fake dnf <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$FAKE_STATE/calls.log"
echo "dnf: makecache failed" >&2
exit 1
EOF
}

# flatpak shim: remotes state stores "name<TAB>url" lines (like the real
# `flatpak remotes --columns=name,url` output minus the header)
mk_flatpak() {
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
STATE="$FAKE_STATE/flatpak-remotes.state"
case "$1" in
  remotes)
    [ -n "${FAKE_FLATPAK_LIST_FAIL:-}" ] && exit 1
    printf 'Name\tURL\n'
    [ -f "$STATE" ] && cat "$STATE"
    exit 0
    ;;
  remote-add)
    shift
    name=""; url=""
    for a in "$@"; do
      case "$a" in
        --*) ;;
        *) if [ -z "$name" ]; then name="$a"; elif [ -z "$url" ]; then url="$a"; fi ;;
      esac
    done
    [ -n "${FAKE_FLATPAK_ADD_FAIL:-}" ] && exit 1
    touch "$STATE"
    awk -F'\t' -v n="$name" '$1!=n' "$STATE" > "$STATE.tmp" 2>/dev/null || true
    printf '%s\t%s\n' "$name" "$url" >> "$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
    exit 0
    ;;
  remote-modify)
    shift
    url=""; name=""
    for a in "$@"; do
      case "$a" in
        --url=*) url="${a#--url=}" ;;
        --*) ;;
        *) name="$a" ;;
      esac
    done
    [ -n "${FAKE_FLATPAK_MODIFY_FAIL:-}" ] && exit 1
    touch "$STATE"
    awk -F'\t' -v n="$name" '$1!=n' "$STATE" > "$STATE.tmp" 2>/dev/null || true
    printf '%s\t%s\n' "$name" "$url" >> "$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
    exit 0
    ;;
  remote-delete)
    shift
    name=""
    for a in "$@"; do
      case "$a" in --*) ;; *) name="$a" ;; esac
    done
    touch "$STATE"
    awk -F'\t' -v n="$name" '$1!=n' "$STATE" > "$STATE.tmp" 2>/dev/null || true
    mv "$STATE.tmp" "$STATE"
    exit 0
    ;;
esac
exit 0
EOF
}

FPR="ABCD1234EF567890ABCDEF0123456789ABCDEF01"

# ---------------------------------------------------------------------- apt

echo '== 1. apt happy path: .list with signed-by, keyring, apt-get update =='
new_sandbox s1
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/key.asc","suite":"trixie","components":"main contrib","extra_args":""}'
assert_exit 0 'apt happy path exits 0'
assert_no_stdout 'apt happy path: stdout stays empty'
if [ -s "$ERRF" ]; then ok 'apt happy path logs to stderr'; else bad 'apt happy path: no log lines on stderr'; fi
assert_file_equals "$APTD/pkgmgr-myrepo.list" \
  "deb [signed-by=$KEYS/pkgmgr-myrepo.gpg] https://example.com/deb trixie main contrib" \
  'apt writes sources.list.d/pkgmgr-myrepo.list with signed-by'
assert_file_equals "$KEYS/pkgmgr-myrepo.gpg" \
  '-----BEGIN PGP PUBLIC KEY BLOCK-----
mQINBFakeKeyBody
-----END PGP PUBLIC KEY BLOCK-----' \
  'apt keyring holds the dearmored key blob'
if called 'curl -fsSL https://example.com/key.asc'; then ok 'apt fetches key_url with curl -fsSL'; else bad 'apt did not fetch key_url with curl -fsSL'; fi
if called 'gpg --dearmor'; then ok 'apt dearmors the key with gpg --dearmor'; else bad 'apt did not dearmor the key'; fi
if called 'apt-get update'; then ok 'apt runs apt-get update'; else bad 'apt did not run apt-get update'; fi

echo '== 2. apt without key_url: no signed-by, no keyring =='
new_sandbox s2
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"norepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 0 'apt without key_url exits 0'
assert_no_stdout 'apt without key_url: stdout stays empty'
assert_file_equals "$APTD/pkgmgr-norepo.list" \
  'deb https://example.com/deb trixie main' \
  'apt without key_url writes the line without signed-by'
if [ ! -e "$KEYS/pkgmgr-norepo.gpg" ]; then ok 'apt without key_url writes no keyring'; else bad 'apt without key_url wrote a keyring'; fi
if called 'apt-get update'; then ok 'apt without key_url still runs apt-get update'; else bad 'apt without key_url skipped apt-get update'; fi

echo '== 2b. apt with an unwritable log file: commands still run (fd 3) =='
new_sandbox s2b
mk_curl; mk_gpg; mk_apt_get
touch "$SB/blocker"   # a regular file: $SB/blocker/...log can never be opened
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}' \
  PKG_LOG_DIR="$SB/blocker"
assert_exit 0 'apt with unwritable log still exits 0'
assert_no_stdout 'apt with unwritable log: stdout stays empty'
if called 'apt-get update'; then
  ok 'apt with unwritable log: apt-get update still ran (tmo uses fd 3)'
else
  bad 'apt with unwritable log: apt-get update was prevented by the log failure'
fi
if [ -f "$APTD/pkgmgr-myrepo.list" ]; then ok 'apt with unwritable log: config still written'; else bad 'apt with unwritable log: config missing'; fi

echo '== 2c. tmo watchdog: no coreutils timeout -> commands still bounded =='
new_sandbox s2c
rm -f "$BIN/timeout"   # force the bash watchdog fallback in tmo
mk_curl; mk_gpg; mk_apt_get
START=$(date +%s)
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
ELAPSED=$(( $(date +%s) - START ))
assert_exit 0 'apt without coreutils timeout still exits 0 (watchdog path)'
if called 'apt-get update'; then
  ok 'apt without coreutils timeout: apt-get update still ran'
else
  bad 'apt without coreutils timeout: apt-get update did not run'
fi
# regression: a leaked watchdog pipe would hang this fast run until the
# 120s deadline (the watchdog sleep used to inherit the command-
# substitution stdout)
if [ "$ELAPSED" -lt 30 ]; then
  ok "fast no-timeout run completed in ${ELAPSED}s (< 30s - no watchdog pipe leak)"
else
  bad "fast no-timeout run took ${ELAPSED}s - watchdog leaks the caller pipe"
fi
# a hanging command must be KILLED at the deadline, not run untimed
new_sandbox s2c2
rm -f "$BIN/timeout"
fake apt-get <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
sleep 30
exit 0
EOF
START=$(date +%s)
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}' \
  PKG_TIMEOUT_SECONDS=2
ELAPSED=$(( $(date +%s) - START ))
assert_exit 1 'hanging apt-get is killed at the deadline (watchdog) - exit 1'
if [ "$ELAPSED" -lt 25 ]; then
  ok "watchdog killed the hanging command after ${ELAPSED}s (< 25s)"
else
  bad "watchdog did not kill the hanging command (took ${ELAPSED}s)"
fi
if [ ! -e "$APTD/pkgmgr-myrepo.list" ]; then
  ok 'watchdog kill: config rolled back'
else
  bad 'watchdog kill: config left behind'
fi
# same with coreutils timeout present (kill-after path)
new_sandbox s2c3
fake apt-get <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
sleep 30
exit 0
EOF
START=$(date +%s)
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}' \
  PKG_TIMEOUT_SECONDS=2
ELAPSED=$(( $(date +%s) - START ))
assert_exit 1 'hanging apt-get is killed at the deadline (timeout -k) - exit 1'
if [ "$ELAPSED" -lt 25 ]; then
  ok "timeout -k killed the hanging command after ${ELAPSED}s (< 25s)"
else
  bad "timeout did not kill the hanging command (took ${ELAPSED}s)"
fi

echo '== 3. apt re-run: default leaves the file untouched, override rewrites =='
new_sandbox s3
mk_curl; mk_gpg; mk_apt_get
DEF='{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/key.asc","suite":"trixie","components":"main"}'
run_repo_add "$DEF"
RC1=$RC; cp "$APTD/pkgmgr-myrepo.list" "$SB/first.list"
run_repo_add "$DEF"
if [ $RC1 -eq 0 ] && [ $RC -eq 0 ]; then ok 'apt re-run exits 0 both times'; else bad "apt re-run exit first=$RC1 second=$RC"; fi
assert_no_stdout 'apt re-run: stdout stays empty'
if grep -q 'already registered' "$ERRF"; then ok 'apt re-run (default) logs already-registered and skips'; else bad 'apt re-run (default) missing already-registered log'; fi
if [ "$(calls apt-get)" -eq 1 ]; then ok 'apt re-run (default) does not run apt-get update again'; else bad "apt-get called $(calls apt-get) times, expected 1"; fi
if diff -q "$SB/first.list" "$APTD/pkgmgr-myrepo.list" >/dev/null 2>&1; then
  ok 'apt re-run (default) leaves the .list untouched'
else
  bad 'apt re-run (default) changed the .list content'
fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/key.asc","suite":"trixie","components":"main","override":true}'
assert_exit 0 'apt re-run with override exits 0'
if [ "$(calls apt-get)" -eq 2 ]; then ok 'apt re-run with override runs apt-get update again'; else bad "apt-get called $(calls apt-get) times after override, expected 2"; fi
if grep -q 'override requested' "$ERRF"; then ok 'override run logs the override'; else bad 'override run not logged'; fi

echo '== 3b. apt foreign configuration: never touched, with or without override =='
new_sandbox s3b
mk_curl; mk_gpg; mk_apt_get
mkdir -p "$APTD"
printf 'deb https://example.com/deb trixie main\n' > "$APTD/zabbix.list"
printf 'deb https://example.com/deb trixie main\n' > "$SB/apt-main.list"
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/key.asc","suite":"trixie","components":"main"}'
assert_exit 0 'apt foreign config: default run exits 0'
if [ ! -e "$APTD/pkgmgr-myrepo.list" ]; then ok 'apt foreign config: pkgmgr writes no file of its own'; else bad 'apt foreign config: pkgmgr wrote its own file'; fi
if ! called 'apt-get update'; then ok 'apt foreign config: default run registers nothing'; else bad 'apt foreign config: default run ran apt-get update'; fi
if grep -q 'foreign' "$ERRF"; then ok 'apt foreign config is logged as foreign'; else bad 'apt foreign config not logged'; fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/key.asc","suite":"trixie","components":"main","override":true}'
assert_exit 0 'apt foreign config: override run exits 0'
if [ ! -e "$APTD/pkgmgr-myrepo.list" ]; then ok 'apt foreign config: override still writes nothing'; else bad 'apt foreign config: override wrote a file'; fi
if [ "$(cat "$APTD/zabbix.list" 2>/dev/null)" = 'deb https://example.com/deb trixie main' ]; then
  ok 'apt foreign config: zabbix.list untouched even with override'
else
  bad 'apt foreign config: zabbix.list was modified'
fi

echo '== 4. apt key fetch failure exits 1 with a FAILURE log, nothing written =='
new_sandbox s4
mk_curl_fail; mk_gpg; mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://broken/key.asc","suite":"trixie","components":"main"}'
assert_exit 1 'apt key fetch failure exits 1'
assert_no_stdout 'apt key fetch failure: stdout stays empty'
if grep -q 'FAILURE' "$ERRF"; then ok 'apt key fetch failure logs a FAILURE line'; else bad 'apt key fetch failure missing FAILURE log line'; fi
if [ ! -e "$APTD/pkgmgr-myrepo.list" ] && [ ! -e "$KEYS/pkgmgr-myrepo.gpg" ]; then
  ok 'apt key fetch failure: no list/keyring written'
else
  bad 'apt key fetch failure left files behind'
fi

echo '== 4b. apt refresh failure: exit 1 and rollback (fresh + override) =='
new_sandbox s4b
mk_curl; mk_gpg; mk_apt_get_fail
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 1 'apt refresh failure (fresh) exits 1 - not reported as success'
if [ ! -e "$APTD/pkgmgr-myrepo.list" ]; then
  ok 'apt refresh failure (fresh): rolled back - no .list left behind'
else
  bad 'apt refresh failure (fresh): .list was left behind'
fi
if grep -q 'apt-get update failed' "$ERRF"; then ok 'apt refresh failure is logged'; else bad 'apt refresh failure not logged'; fi
# override scenario: previous working config must survive
new_sandbox s4b2
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 0 'apt override-setup initial registration exits 0'
mk_apt_get_fail
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://new.example.com/deb","suite":"trixie","components":"main","override":true}'
assert_exit 1 'apt refresh failure (override) exits 1'
if grep -q 'https://example.com/deb' "$APTD/pkgmgr-myrepo.list" 2>/dev/null \
  && ! grep -q 'new.example.com' "$APTD/pkgmgr-myrepo.list" 2>/dev/null; then
  ok 'apt refresh failure (override): previous working .list survives'
else
  bad "apt refresh failure (override): previous .list lost: $(cat "$APTD/pkgmgr-myrepo.list" 2>/dev/null)"
fi

echo '== 4d. rollback failure is reported HONESTLY (not logged as success) =='
new_sandbox s4d
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 0 'rollback-honesty setup: initial registration exits 0'
# the refresh shim makes the restore impossible (read-only file + dir)
fake apt-get <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
chmod 444 "$FAKE_STATE/apt-sources.d/pkgmgr-myrepo.list" 2>/dev/null
chmod 555 "$FAKE_STATE/apt-sources.d" 2>/dev/null
exit 1
EOF
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://new.example.com/deb","suite":"trixie","components":"main","override":true}'
assert_exit 1 'refresh failure with impossible restore exits 1'
chmod -R u+w "$APTD" 2>/dev/null
if grep -q 'rollback INCOMPLETE' "$ERRF"; then
  ok 'rollback failure is reported as INCOMPLETE (honest), not as success'
else
  bad "rollback failure not reported honestly: $(tail -3 "$ERRF")"
fi

echo '== 4e. apt failed override preserves the previous key + config =='
new_sandbox s4c
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/key.asc","suite":"trixie","components":"main"}'
assert_exit 0 'apt key-override-setup initial registration exits 0'
cp "$KEYS/pkgmgr-myrepo.gpg" "$SB/old.key"; cp "$APTD/pkgmgr-myrepo.list" "$SB/old.list"
mk_curl_fail   # the override's key fetch now fails
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://new.example.com/deb","key_url":"https://broken/key.asc","suite":"trixie","components":"main","override":true}'
assert_exit 1 'apt override with failing key fetch exits 1'
if diff -q "$SB/old.key" "$KEYS/pkgmgr-myrepo.gpg" >/dev/null 2>&1; then
  ok 'apt failed override: previous keyring survives (atomic key writes)'
else
  bad 'apt failed override: keyring was modified'
fi
if diff -q "$SB/old.list" "$APTD/pkgmgr-myrepo.list" >/dev/null 2>&1; then
  ok 'apt failed override: previous .list survives'
else
  bad 'apt failed override: .list was modified'
fi

# ------------------------------------------------------------------- pacman

echo '== 5. pacman: conf + Include in pacman.conf, key import/verify, NO pacman -Sy =='
new_sandbox s5
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
printf '[options]\n' > "$SB/pacman-main.conf"   # an existing main config is REQUIRED
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc","extra_args":""}'
assert_exit 0 'pacman happy path exits 0'
assert_no_stdout 'pacman happy path: stdout stays empty'
assert_file_equals "$PACD/pkgmgr-myrepo.conf" \
  '[pkgmgr-myrepo]
Server = https://example.com/pacman' \
  'pacman writes /etc/pacman.d/pkgmgr-myrepo.conf'
assert_file_equals "$SB/pacman-main.conf" \
  "[options]
Include = $PACD/pkgmgr-myrepo.conf" \
  'pacman maintains the Include line in pacman.conf (pacman.d is not auto-read)'
if called 'pacman-key --add'; then ok 'pacman-key --add called with the key file'; else bad 'pacman-key --add not called'; fi
if called "pacman-key --lsign-key $FPR"; then
  ok 'pacman-key --lsign-key called with the derived fingerprint'
else
  bad 'pacman-key --lsign-key not called with the derived fingerprint'
fi
if called 'pacman-key --finger'; then ok 'pacman verifies the imported key via pacman-key --finger'; else bad 'pacman key verification (--finger) not called'; fi
if called 'pacman -Sy'; then
  bad 'pacman -Sy must NEVER run on its own (partial-upgrade risk)'
else
  ok 'pacman -Sy is never run (sync left to explicit package operations)'
fi
if grep -q 'pacman -Syu' "$ERRF"; then
  ok 'pacman log states the full-upgrade (pacman -Syu) precondition explicitly'
else
  bad 'pacman log does not state the full-upgrade precondition'
fi

echo '== 5b. pacman: pre-existing pacman.conf content is preserved =='
new_sandbox s5b
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
mkdir -p "$SB"
printf '[options]\nHoldPkg = pacman glibc\n' > "$SB/pacman-main.conf"
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman"}'
assert_exit 0 'pacman with pre-existing pacman.conf exits 0'
if grep -qF 'HoldPkg = pacman glibc' "$SB/pacman-main.conf" \
  && grep -qF "Include = $PACD/pkgmgr-myrepo.conf" "$SB/pacman-main.conf"; then
  ok 'pacman: existing pacman.conf content preserved + Include appended'
else
  bad "pacman: pacman.conf wrong: $(cat "$SB/pacman-main.conf")"
fi

echo '== 5c. pacman: missing pacman.conf fails closed (no one-line replacement) =='
new_sandbox s5c
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman"}'
assert_exit 1 'pacman without an existing pacman.conf exits 1'
if grep -q 'refusing to create a replacement' "$ERRF"; then
  ok 'pacman missing pacman.conf: refusal is logged'
else
  bad 'pacman missing pacman.conf: refusal not logged'
fi
if [ ! -e "$PACD/pkgmgr-myrepo.conf" ] && [ ! -e "$SB/pacman-main.conf" ]; then
  ok 'pacman missing pacman.conf: nothing written (rolled back)'
else
  bad 'pacman missing pacman.conf: files were left behind'
fi

echo '== 5d. pacman: a commented-out Include does NOT count as active =='
new_sandbox s5d
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
printf '#Include = %s\n' "$PACD/pkgmgr-myrepo.conf" > "$SB/pacman-main.conf"
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman"}'
assert_exit 0 'pacman with commented-out Include exits 0'
if [ "$(grep -c '^Include = ' "$SB/pacman-main.conf" 2>/dev/null)" -eq 1 ] \
  && grep -q '^#Include = ' "$SB/pacman-main.conf"; then
  ok 'pacman: active Include added alongside the comment (comment not treated as active)'
else
  bad "pacman: Include handling wrong: $(cat "$SB/pacman-main.conf")"
fi

echo '== 6. pacman lsign failure is FATAL and exposes no config =='
new_sandbox s6
mk_curl; mk_gpg; mk_pacman
fake pacman-key <<'EOF'
#!/bin/bash
echo "pacman-key $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "--lsign-key" ]; then
  echo "pacman-key: lsign failed" >&2
  exit 1
fi
exit 0
EOF
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc"}'
assert_exit 1 'pacman lsign failure exits 1 (untrusted key must not expose a config)'
assert_no_stdout 'pacman lsign failure: stdout stays empty'
if grep -q 'lsign' "$ERRF"; then ok 'pacman lsign failure is logged'; else bad 'pacman lsign failure not logged'; fi
if [ ! -e "$PACD/pkgmgr-myrepo.conf" ] && [ ! -e "$SB/pacman-main.conf" ]; then
  ok 'pacman lsign failure: no config exposed (key is imported/verified BEFORE config)'
else
  bad 'pacman lsign failure exposed a config'
fi

echo '== 6b. pacman re-run: default skips, override rewrites, Include stays idempotent =='
new_sandbox s6b
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
printf '[options]\n' > "$SB/pacman-main.conf"
DEF='{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","extra_args":""}'
run_repo_add "$DEF"
run_repo_add "$DEF"
assert_exit 0 'pacman re-run (default) exits 0'
if grep -q 'already registered' "$ERRF"; then ok 'pacman re-run (default) skips with a log line'; else bad 'pacman re-run (default) missing already-registered log'; fi
if [ "$(grep -c '^Include = ' "$SB/pacman-main.conf" 2>/dev/null)" -eq 1 ]; then
  ok 'pacman Include line appears exactly once after re-run (idempotent)'
else
  bad "pacman Include line count wrong: $(cat "$SB/pacman-main.conf" 2>/dev/null)"
fi
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://new.example.com/pacman","extra_args":"","override":true}'
assert_exit 0 'pacman re-run with override exits 0'
if grep -q 'Server = https://new.example.com/pacman' "$PACD/pkgmgr-myrepo.conf"; then
  ok 'pacman override rewrites the conf with the new url'
else
  bad 'pacman override did not rewrite the conf'
fi
if [ "$(grep -c '^Include = ' "$SB/pacman-main.conf" 2>/dev/null)" -eq 1 ]; then
  ok 'pacman Include line still exactly once after override'
else
  bad 'pacman Include line duplicated by the override'
fi
if [ "$(calls pacman)" -eq 0 ]; then
  ok 'pacman binary never invoked (no pacman -Sy anywhere)'
else
  bad "pacman was invoked $(calls pacman) times"
fi

echo '== 6c. pacman key import failure: exit 1, no config exposed =='
new_sandbox s6c
mk_curl; mk_gpg; mk_pacman
fake pacman-key <<'EOF'
#!/bin/bash
echo "pacman-key $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "--add" ]; then
  echo "pacman-key: add failed" >&2
  exit 1
fi
exit 0
EOF
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc"}'
assert_exit 1 'pacman key import failure exits 1'
if [ ! -e "$PACD/pkgmgr-myrepo.conf" ] && [ ! -e "$SB/pacman-main.conf" ]; then
  ok 'pacman key import failure: no config exposed'
else
  bad 'pacman key import failure exposed a config'
fi

echo '== 6d. pacman key verification failure: exit 1, no config exposed =='
new_sandbox s6d
mk_curl; mk_gpg; mk_pacman
fake pacman-key <<'EOF'
#!/bin/bash
echo "pacman-key $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "--finger" ]; then
  echo "pub   rsa4096 2024-01-01 [SC]"
  echo "      0000000000000000000000000000000000000000"
  exit 0
fi
exit 0
EOF
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc"}'
assert_exit 1 'pacman key verification failure exits 1'
if [ ! -e "$PACD/pkgmgr-myrepo.conf" ]; then
  ok 'pacman key verification failure: no config exposed'
else
  bad 'pacman key verification failure exposed a config'
fi

echo '== 6e. pacman Include-update failure rolls back to the previous config =='
new_sandbox s6e
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
printf '[options]\n' > "$SB/pacman-main.conf"
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman"}'
assert_exit 0 'pacman rollback-setup initial registration exits 0'
cp "$PACD/pkgmgr-myrepo.conf" "$SB/old.conf"
mkdir -p "$SB/ro"
printf '[options]\n' > "$SB/ro/pacman.conf"
chmod 555 "$SB/ro"   # read-only dir: temp file + rename impossible
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://new.example.com/pacman","override":true}' \
  PKG_PACMAN_MAIN="$SB/ro/pacman.conf"
assert_exit 1 'pacman Include-update failure exits 1'
chmod 755 "$SB/ro"
if diff -q "$SB/old.conf" "$PACD/pkgmgr-myrepo.conf" >/dev/null 2>&1; then
  ok 'pacman Include-update failure: previous working conf survives (rollback)'
else
  bad "pacman Include-update failure: conf lost: $(cat "$PACD/pkgmgr-myrepo.conf" 2>/dev/null)"
fi
if [ "$(cat "$SB/ro/pacman.conf")" = '[options]' ]; then
  ok 'pacman Include-update failure: pacman.conf in the read-only dir untouched'
else
  bad "pacman Include-update failure: pacman.conf changed: $(cat "$SB/ro/pacman.conf")"
fi

echo '== 6f. pacman failed override (key fetch) preserves previous key/config =='
new_sandbox s6f
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
printf '[options]\n' > "$SB/pacman-main.conf"
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc"}'
assert_exit 0 'pacman key-override-setup initial registration exits 0'
cp "$PACD/pkgmgr-myrepo.conf" "$SB/old.conf"; cp "$SB/pacman-main.conf" "$SB/old.main"
mk_curl_fail
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://new.example.com/pacman","key_url":"https://broken/key.asc","override":true}'
assert_exit 1 'pacman override with failing key fetch exits 1'
if diff -q "$SB/old.conf" "$PACD/pkgmgr-myrepo.conf" >/dev/null 2>&1 \
  && diff -q "$SB/old.main" "$SB/pacman-main.conf" >/dev/null 2>&1; then
  ok 'pacman failed override: previous working key/config survives'
else
  bad 'pacman failed override: previous config was modified'
fi

echo '== 6g. pacman via the no-timeout watchdog: derive_fingerprint stdout preserved =='
new_sandbox s6g
rm -f "$BIN/timeout"   # watchdog path; derive_fingerprint pipes tmo into awk
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
printf '[options]\n' > "$SB/pacman-main.conf"
START=$(date +%s)
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc"}'
ELAPSED=$(( $(date +%s) - START ))
assert_exit 0 'pacman with key via watchdog exits 0'
if called "pacman-key --lsign-key $FPR"; then
  ok 'watchdog path: derive_fingerprint delivered the fingerprint (stdout preserved)'
else
  bad "watchdog path: fingerprint lost: $(grep '^pacman-key' "$CALLS")"
fi
if [ "$ELAPSED" -lt 30 ]; then
  ok "watchdog pacman run completed in ${ELAPSED}s (< 30s - no pipe leak)"
else
  bad "watchdog pacman run took ${ELAPSED}s - pipe leak"
fi

# ---------------------------------------------------------------------- dnf

echo '== 7. dnf: .repo with gpgcheck=1 + gpgkey, then dnf -q makecache =='
new_sandbox s7
mk_dnf
run_repo_add '{"name":"myrepo","manager":"dnf","url":"https://example.com/rpms","key_url":"https://example.com/key.asc","extra_args":""}'
assert_exit 0 'dnf happy path exits 0'
assert_no_stdout 'dnf happy path: stdout stays empty'
assert_file_equals "$DNFD/pkgmgr-myrepo.repo" \
  '[pkgmgr-myrepo]
name=myrepo
baseurl=https://example.com/rpms
enabled=1
gpgcheck=1
gpgkey=https://example.com/key.asc' \
  'dnf writes yum.repos.d/pkgmgr-myrepo.repo with gpgcheck=1 + gpgkey'
if called 'dnf -q makecache'; then ok 'dnf runs dnf -q makecache'; else bad 'dnf did not run dnf -q makecache'; fi

echo '== 8. dnf without key_url omits the gpgcheck/gpgkey lines =='
new_sandbox s8
mk_dnf
run_repo_add '{"name":"norepo","manager":"dnf","url":"https://example.com/rpms","suite":"x"}'
assert_exit 0 'dnf without key_url exits 0'
assert_no_stdout 'dnf without key_url: stdout stays empty'
if [ -f "$DNFD/pkgmgr-norepo.repo" ] \
  && ! grep -q 'gpgkey' "$DNFD/pkgmgr-norepo.repo" \
  && ! grep -q 'gpgcheck' "$DNFD/pkgmgr-norepo.repo"; then
  ok 'dnf without key_url omits gpgcheck + gpgkey'
else
  bad 'dnf without key_url wrote gpg lines'
fi

echo '== 8b. dnf re-run: default skips, override rewrites =='
new_sandbox s8b
mk_dnf
DEF='{"name":"myrepo","manager":"dnf","url":"https://example.com/rpms","key_url":"https://example.com/key.asc","extra_args":""}'
run_repo_add "$DEF"
run_repo_add "$DEF"
assert_exit 0 'dnf re-run (default) exits 0'
if grep -q 'already registered' "$ERRF"; then ok 'dnf re-run (default) skips with a log line'; else bad 'dnf re-run (default) missing already-registered log'; fi
if [ "$(calls dnf)" -eq 1 ]; then ok 'dnf makecache only on the first run'; else bad "dnf called $(calls dnf) times, expected 1"; fi
run_repo_add '{"name":"myrepo","manager":"dnf","url":"https://new.example.com/rpms","extra_args":"","override":true}'
assert_exit 0 'dnf re-run with override exits 0'
if grep -q 'baseurl=https://new.example.com/rpms' "$DNFD/pkgmgr-myrepo.repo"; then
  ok 'dnf override rewrites the .repo with the new url'
else
  bad 'dnf override did not rewrite the .repo'
fi

echo '== 8c. dnf makecache failure: exit 1 and rollback =='
new_sandbox s8c
mk_dnf_fail
run_repo_add '{"name":"myrepo","manager":"dnf","url":"https://example.com/rpms"}'
assert_exit 1 'dnf makecache failure (fresh) exits 1 - not reported as success'
if [ ! -e "$DNFD/pkgmgr-myrepo.repo" ]; then
  ok 'dnf makecache failure (fresh): rolled back - no .repo left behind'
else
  bad 'dnf makecache failure (fresh): .repo was left behind'
fi
new_sandbox s8c2
mk_dnf
run_repo_add '{"name":"myrepo","manager":"dnf","url":"https://example.com/rpms"}'
assert_exit 0 'dnf rollback-setup initial registration exits 0'
mk_dnf_fail
run_repo_add '{"name":"myrepo","manager":"dnf","url":"https://new.example.com/rpms","override":true}'
assert_exit 1 'dnf makecache failure (override) exits 1'
if grep -q 'baseurl=https://example.com/rpms' "$DNFD/pkgmgr-myrepo.repo" 2>/dev/null \
  && ! grep -q 'new.example.com' "$DNFD/pkgmgr-myrepo.repo" 2>/dev/null; then
  ok 'dnf makecache failure (override): previous working .repo survives'
else
  bad "dnf makecache failure (override): previous .repo lost: $(cat "$DNFD/pkgmgr-myrepo.repo" 2>/dev/null)"
fi

# ------------------------------------------------------------------ flatpak

echo '== 9. flatpak: remote-add --if-not-exists with extra_args + ownership state =='
new_sandbox s9
mk_flatpak
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo","key_url":"","suite":"","components":"","extra_args":"--from=myrepo.flatpakrepo --if-exists"}'
assert_exit 0 'flatpak happy path exits 0'
assert_no_stdout 'flatpak happy path: stdout stays empty'
if called 'flatpak remote-add --if-not-exists myrepo https://example.com/repo.flatpakrepo --from=myrepo.flatpakrepo --if-exists'; then
  ok 'flatpak remote-add --if-not-exists called with name, url and word-split extra_args'
else
  bad 'flatpak remote-add call wrong: '"$(grep '^flatpak ' "$CALLS")"
fi
if [ -f "$SB/state/flatpak-remotes.tsv" ] \
  && grep -qF "myrepo	https://example.com/repo.flatpakrepo" "$SB/state/flatpak-remotes.tsv"; then
  ok 'flatpak ownership state recorded (name + url)'
else
  bad "flatpak ownership state missing: $(cat "$SB/state/flatpak-remotes.tsv" 2>/dev/null)"
fi

echo '== 10. flatpak re-run: default skips, override re-points an OWNED remote =='
new_sandbox s10
mk_flatpak
DEF='{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo","extra_args":""}'
run_repo_add "$DEF"
RC1=$RC
run_repo_add "$DEF"
if [ $RC1 -eq 0 ] && [ $RC -eq 0 ]; then ok 'flatpak re-run exits 0 both times'; else bad "flatpak re-run exit first=$RC1 second=$RC"; fi
assert_no_stdout 'flatpak re-run: stdout stays empty'
if grep -q 'already registered' "$ERRF"; then ok 'flatpak re-run (default) skips with a log line'; else bad 'flatpak re-run (default) missing already-registered log'; fi
if [ "$(grep -c '^flatpak remote-add' "$CALLS" 2>/dev/null)" -eq 1 ]; then
  ok 'flatpak remote-add called only once (second run skips)'
else
  bad "flatpak remote-add called $(grep -c '^flatpak remote-add' "$CALLS") times, expected 1"
fi
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://new.example.com/repo.flatpakrepo","extra_args":"","override":true}'
assert_exit 0 'flatpak override re-run exits 0'
if grep -q '^flatpak remote-modify --url=https://new.example.com/repo.flatpakrepo myrepo' "$CALLS"; then
  ok 'flatpak override runs remote-modify with the new url (owned remote)'
else
  bad 'flatpak override remote-modify call wrong: '"$(grep '^flatpak remote-modify' "$CALLS")"
fi
if grep -qF "myrepo	https://new.example.com/repo.flatpakrepo" "$SB/state/flatpak-remotes.tsv" 2>/dev/null; then
  ok 'flatpak ownership state updated to the new url'
else
  bad 'flatpak ownership state not updated'
fi

echo '== 10b. flatpak foreign same-name remote: never modified, fail closed =='
new_sandbox s10b
mk_flatpak
mkdir -p "$SB"
printf 'myrepo\thttps://foreign.example.com/repo\n' > "$SB/flatpak-remotes.state"
# same url as the foreign remote: logged foreign, exit 0, untouched
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://foreign.example.com/repo"}'
assert_exit 0 'flatpak foreign same-url exits 0'
if grep -q 'foreign' "$ERRF"; then ok 'flatpak foreign same-url logged as foreign'; else bad 'flatpak foreign same-url not logged'; fi
if ! called 'flatpak remote-modify' && ! called 'flatpak remote-add'; then
  ok 'flatpak foreign same-url: no modification attempted'
else
  bad 'flatpak foreign same-url: remote was modified'
fi
# different url, no override: fail closed
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://other.example.com/repo"}'
assert_exit 1 'flatpak foreign different-url fails closed (exit 1)'
# different url WITH override: still fail closed - ownership is ambiguous
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://other.example.com/repo","override":true}'
assert_exit 1 'flatpak foreign different-url with override still fails closed'
if ! called 'flatpak remote-modify'; then
  ok 'flatpak foreign remote was never remote-modified'
else
  bad 'flatpak foreign remote was remote-modified'
fi
if [ "$(cat "$SB/flatpak-remotes.state")" = "myrepo	https://foreign.example.com/repo" ]; then
  ok 'flatpak foreign remote state untouched'
else
  bad "flatpak foreign remote state changed: $(cat "$SB/flatpak-remotes.state")"
fi

echo '== 10c. flatpak remote list failure fails closed =='
new_sandbox s10c
mk_flatpak
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo"}' \
  FAKE_FLATPAK_LIST_FAIL=1
assert_exit 1 'flatpak list failure exits 1 (never assumes absent)'
if ! called 'flatpak remote-add'; then
  ok 'flatpak list failure: no remote-add attempted'
else
  bad 'flatpak list failure: remote-add was attempted anyway'
fi
if grep -q 'failing closed' "$ERRF"; then ok 'flatpak list failure logged as failing closed'; else bad 'flatpak list failure not logged'; fi

echo '== 10d. flatpak remote-add failure exits 1 =='
new_sandbox s10d
mk_flatpak
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo"}' \
  FAKE_FLATPAK_ADD_FAIL=1
assert_exit 1 'flatpak remote-add failure exits 1'

echo '== 10e. flatpak state-write failure rolls back the freshly added remote =='
new_sandbox s10e
mk_flatpak
touch "$SB/blocker"   # PKG_STATE_DIR pointing at a regular file: not writable as a dir
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo"}' \
  PKG_STATE_DIR="$SB/blocker"
assert_exit 1 'flatpak state-write failure exits 1'
if called 'flatpak remote-delete myrepo'; then
  ok 'flatpak state-write failure: freshly added remote rolled back (remote-delete)'
else
  bad "flatpak state-write failure: remote left behind: $(grep '^flatpak ' "$CALLS")"
fi
if ! grep -q 'myrepo' "$SB/flatpak-remotes.state" 2>/dev/null; then
  ok 'flatpak state-write failure: no remote left in the flatpak state'
else
  bad 'flatpak state-write failure: remote still present'
fi

echo '== 10f. flatpak state-write failure on override restores the previous url =='
new_sandbox s10f
mk_flatpak
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo"}'
assert_exit 0 'flatpak state-rollback setup: initial registration exits 0'
chmod 555 "$SB/state"   # state file readable (ownership provable) but not writable
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://new.example.com/repo.flatpakrepo","override":true}'
assert_exit 1 'flatpak override with unwritable state exits 1'
chmod 755 "$SB/state"
if [ "$(cat "$SB/flatpak-remotes.state")" = "myrepo	https://example.com/repo.flatpakrepo" ]; then
  ok 'flatpak state-write failure on override: previous url restored'
else
  bad "flatpak state-write failure on override: url not restored: $(cat "$SB/flatpak-remotes.state")"
fi
if [ "$(grep -c '^flatpak remote-modify' "$CALLS" 2>/dev/null)" -eq 2 ]; then
  ok 'flatpak state-write failure on override: modify + restore modify both ran'
else
  bad "flatpak restore modify missing: $(grep '^flatpak remote-modify' "$CALLS")"
fi

# ------------------------------------------------------------- error paths

echo '== 11. unsafe name exits 2 (aligned with repo-add.ps1) =='
new_sandbox s11
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"bad repo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 2 'unsafe name (space) exits 2'
assert_no_stdout 'unsafe name: stdout stays empty'
if grep -q 'unsafe repository name' "$ERRF"; then ok 'unsafe name is logged'; else bad 'unsafe name not logged'; fi
new_sandbox s11b
mk_curl; mk_gpg; mk_apt_get
run_repo_add '{"name":"../etc-passwd","manager":"apt","url":"https://example.com/deb"}'
assert_exit 2 'unsafe name (path traversal) exits 2'
if [ -z "$(find "$SB" -name 'pkgmgr-*' -not -path "$SB/bin/*" 2>/dev/null)" ]; then
  ok 'unsafe name writes no files'
else
  bad 'unsafe name wrote files'
fi

echo '== 12. unknown manager exits 2 =='
new_sandbox s12
mk_apt_get
run_repo_add '{"name":"myrepo","manager":"zypper","url":"https://example.com/repo"}'
assert_exit 2 'unknown manager exits 2'
assert_no_stdout 'unknown manager: stdout stays empty'

echo '== 13. missing python3 exits 2 with a clear log line =='
new_sandbox s13
rm -f "$BIN/python3"   # the only coreutils removed from the sandbox PATH
mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 2 'missing python3 exits 2'
assert_no_stdout 'missing python3: stdout stays empty'
if grep -q 'python3 not found' "$ERRF"; then ok 'missing python3 logs a clear line'; else bad 'missing python3 log line missing'; fi

echo '== 14. unparsable definition exits 2 =='
new_sandbox s14
mk_apt_get
run_repo_add '{"name": "myrepo", broken'
assert_exit 2 'unparsable definition exits 2'
assert_no_stdout 'unparsable definition: stdout stays empty'

echo '== 15. missing definition file exits 2 =='
new_sandbox s15
mk_apt_get
OUT="$(env PATH="$BIN" PKG_LOG_DIR="$LOGS" PKG_APT_DIR="$APTD" \
  PKG_KEYRINGS_DIR="$KEYS" PKG_PACMAN_DIR="$PACD" PKG_DNF_DIR="$DNFD" \
  PKG_APT_MAIN_LIST="$SB/apt-main.list" PKG_PACMAN_MAIN="$SB/pacman-main.conf" \
  PKG_STATE_DIR="$SB/state" FAKE_STATE="$SB" \
  bash "$REPO_ADD" "$SB/def.json" 2>"$ERRF")"
RC=$?
assert_exit 2 'missing definition file exits 2'
assert_no_stdout 'missing definition file: stdout stays empty'

echo '== 16. missing url exits 2 =='
new_sandbox s16
mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","suite":"trixie"}'
assert_exit 2 'missing url exits 2'

echo '== 16b. own registration with a different url: exit 1 unless override =='
new_sandbox s16b
mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main"}'
assert_exit 0 'initial apt registration exits 0'
# server-side url edit: the same repo name now carries a different url -
# the silent idempotent skip must NOT swallow the change
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://new.example.com/deb","suite":"trixie","components":"main"}'
assert_exit 1 'own registration with a different url exits 1'
if grep -q 'registered with a different URL - re-register/override required' "$ERRF"; then
  ok 'url mismatch is logged as requiring re-register/override'
else
  bad 'url mismatch log line missing'
fi
if ! grep -q 'https://new.example.com' "$APTD/pkgmgr-myrepo.list" 2>/dev/null; then
  ok 'the existing .list is left untouched on the mismatch'
else
  bad 'the .list was rewritten despite no override'
fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://new.example.com/deb","suite":"trixie","components":"main","override":true}'
assert_exit 0 'override re-registers the changed url'
if grep -q 'https://new.example.com/deb' "$APTD/pkgmgr-myrepo.list"; then
  ok 'override writes the new url into the .list'
else
  bad 'override did not write the new url'
fi

echo '== 16c. unsafe extra_args token exits 2 =='
new_sandbox s16c
mk_flatpak
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo","extra_args":"--from=myrepo.flatpakrepo --if-exists"}'
assert_exit 0 'well-formed extra_args (--flag --key=value) pass'
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo","extra_args":"--ok http://evil.example/x; rm -rf /"}'
assert_exit 2 'non-flag extra_args token exits 2'
if grep -q 'unsafe extra_args token' "$ERRF"; then ok 'unsafe extra_args token is logged'; else bad 'unsafe extra_args token log line missing'; fi
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo","extra_args":"rm -rf /"}'
assert_exit 2 'positional extra_args token exits 2'
run_repo_add '{"name":"myrepo","manager":"flatpak","url":"https://example.com/repo.flatpakrepo","extra_args":"--ok; rm"}'
assert_exit 2 'flag with unsafe characters exits 2'
if [ "$(grep -c '^flatpak remote-add' "$CALLS" 2>/dev/null)" -eq 1 ]; then
  ok 'flatpak remote-add ran only for the well-formed run'
else
  bad 'flatpak remote-add ran with unsafe extra_args'
fi

echo '== 16d. client-side url/key_url/suite/components validation =='
new_sandbox s16d
mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/with space","suite":"trixie","components":"main"}'
assert_exit 2 'url with whitespace exits 2'
if grep -q 'whitespace' "$ERRF"; then ok 'whitespace url is logged'; else bad 'whitespace url log line missing'; fi
if [ ! -e "$APTD/pkgmgr-myrepo.list" ]; then ok 'no .list written for a whitespace url'; else bad '.list written for a whitespace url'; fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"ftp://example.com/deb","suite":"trixie"}'
assert_exit 2 'non-http(s) url exits 2'
if grep -q 'http(s)' "$ERRF"; then ok 'non-http(s) url is logged'; else bad 'non-http(s) url log line missing'; fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://example.com/my key.asc","suite":"trixie"}'
assert_exit 2 'key_url with whitespace exits 2'
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"tri xie"}'
assert_exit 2 'suite with whitespace exits 2'
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb"}'
assert_exit 2 'apt without suite exits 2'
if grep -q 'suite is required' "$ERRF"; then ok 'missing apt suite is logged'; else bad 'missing apt suite log line missing'; fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","suite":"trixie","components":"main\u000bcontrib"}'
assert_exit 2 'components with a control character exits 2'
if grep -q 'components contains control characters' "$ERRF"; then ok 'components control character is logged'; else bad 'components control character log line missing'; fi
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/\u0001deb","suite":"trixie"}'
assert_exit 2 'url with a control character exits 2'
if grep -q 'control characters' "$ERRF"; then ok 'url control character is logged'; else bad 'url control character log line missing'; fi

# ------------------------------------------------------------ repo-add.ps1

echo '== 17. repo-add.ps1 exists, parses as text and carries the param block =='
if [ -s "$REPO_ADD_PS1" ]; then ok 'repo-add.ps1 is a non-empty file'; else bad 'repo-add.ps1 missing/empty'; fi
if iconv -f UTF-8 -t UTF-8 "$REPO_ADD_PS1" >/dev/null 2>&1; then
  ok 'repo-add.ps1 decodes as UTF-8 text'
else
  bad 'repo-add.ps1 is not valid UTF-8 text'
fi
if grep -q 'param(' "$REPO_ADD_PS1" && grep -q '\$DefFile' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 has a param block with -DefFile'
else
  bad 'repo-add.ps1 param block / -DefFile missing'
fi
if grep -q 'ConvertFrom-Json' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 parses the definition with ConvertFrom-Json'
else
  bad 'repo-add.ps1: ConvertFrom-Json not found'
fi
if grep -q 'A-Za-z0-9._-' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 validates the name with [A-Za-z0-9._-]'
else
  bad 'repo-add.ps1: name validation pattern missing'
fi
if grep -q 'source add' "$REPO_ADD_PS1" && grep -q 'source update' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 runs winget source add and source update'
else
  bad 'repo-add.ps1: winget source add/update commands missing'
fi
if grep -q "'winget'" "$REPO_ADD_PS1"; then
  ok "repo-add.ps1 enforces manager 'winget'"
else
  bad "repo-add.ps1: manager check for 'winget' missing"
fi
if grep -qF "PSObject.Properties['override']" "$REPO_ADD_PS1" && grep -q 'Override' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 parses the override flag from the definition'
else
  bad 'repo-add.ps1: override flag parsing missing'
fi
if grep -qF 'leaving the existing configuration untouched' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 skips existing sources by default'
else
  bad 'repo-add.ps1: default skip for existing sources missing'
fi

echo '== 17b. repo-add.ps1 hardening: fail closed, aligned override, timeouts, logging =='
if grep -qF 'winget source list failed' "$REPO_ADD_PS1" && grep -qF 'failing closed' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 fails closed when winget source list fails'
else
  bad 'repo-add.ps1: fail-closed source list handling missing'
fi
if grep -qF 're-register/override required' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 aligns same-name/different-URL behavior with Linux (exit 1 without override)'
else
  bad 'repo-add.ps1: different-URL refusal message missing'
fi
if grep -qF 'sources.json' "$REPO_ADD_PS1" && grep -q 'PKG_STATE_DIR' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 tracks source ownership in a state file'
else
  bad 'repo-add.ps1: ownership state file missing'
fi
if grep -qF 'foreign' "$REPO_ADD_PS1" && grep -qF 'cannot prove ownership' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 never modifies foreign/ambiguous sources'
else
  bad 'repo-add.ps1: foreign-source protection missing'
fi
if grep -q 'taskkill' "$REPO_ADD_PS1" && grep -q '/T' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 kills the process tree on timeout (taskkill /T)'
else
  bad 'repo-add.ps1: process-tree kill missing'
fi
if grep -qF 'direct invocation' "$REPO_ADD_PS1"; then
  bad 'repo-add.ps1 still has the untimed direct-invocation fallback'
else
  ok 'repo-add.ps1 has no untimed direct-invocation fallback'
fi
if grep -q 'CreateNew' "$REPO_ADD_PS1" && grep -q 'icacls' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 secures logging (TOCTOU-free CreateNew + conditional ACL hardening)'
else
  bad 'repo-add.ps1: secure logging measures missing'
fi
if grep -qF 'https?://' "$REPO_ADD_PS1"; then
  ok 'repo-add.ps1 validates the url scheme client-side'
else
  bad 'repo-add.ps1: url scheme validation missing'
fi

echo '== 17c. pacman full-upgrade precondition is explicit (script + rollout description) =='
if grep -q 'pacman -Syu' "$REPO_ADD"; then
  ok 'repo-add.sh states the pacman -Syu precondition'
else
  bad 'repo-add.sh: pacman -Syu precondition missing'
fi
SERVICES="$ROOT/pkgmgr/backend/pkgmgr/services.py"
if grep -q 'pacman -Syu' "$SERVICES" && grep -q 'invisible to pacman -Si/-S' "$SERVICES"; then
  ok 'services.py rollout package description states the full-upgrade precondition'
else
  bad 'services.py: rollout description lacks the pacman full-upgrade precondition'
fi

# ------------------------------------------------------------------- pwsh
# functional checks under pwsh/powershell when available; skipped otherwise

PSHELL=""
if [ -x /tmp/pwsh/pwsh ]; then PSHELL=/tmp/pwsh/pwsh
elif command -v pwsh >/dev/null 2>&1; then PSHELL=pwsh
elif command -v powershell >/dev/null 2>&1; then PSHELL=powershell
fi

if [ -z "$PSHELL" ]; then
  ok 'pwsh not available, skipped (repo-add.ps1 text checks only)'
else
  echo '== 18. repo-add.ps1 syntax check =='
  if REPO_ADD_PS1_PATH="$REPO_ADD_PS1" "$PSHELL" -NoProfile -Command '
      $errs = $null
      $null = [System.Management.Automation.Language.Parser]::ParseFile(
          $env:REPO_ADD_PS1_PATH, [ref]$null, [ref]$errs)
      if ($errs -and $errs.Count -gt 0) {
          $errs | ForEach-Object { Write-Output $_.Message }
          exit 1
      }
      exit 0
    ' >"$WORK/ps-syntax.out" 2>&1; then
    ok 'repo-add.ps1 parses without syntax errors'
  else
    bad 'repo-add.ps1 syntax errors: '"$(head -n 3 "$WORK/ps-syntax.out")"
  fi

  echo '== 19. repo-add.ps1 functional: add, override states, fail closed =='
  new_sandbox s19
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cat > "$PWBIN/winget.exe" <<'EOF'
#!/bin/bash
echo "winget $*" >> "$FAKE_STATE/calls.log"
STATE="$FAKE_STATE/winget-sources.state"
if [ "$1" = "source" ] && [ "$2" = "list" ]; then
  [ -n "${FAKE_WINGET_LIST_FAIL:-}" ] && exit 1
  echo "Name    Arg"
  echo "------  -------"
  [ -f "$STATE" ] && cat "$STATE"
  exit 0
fi
if [ "$1" = "source" ] && [ "$2" = "add" ]; then
  name=""; arg=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) name="$2"; shift 2 ;;
      --arg) arg="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  [ -n "${FAKE_WINGET_ADD_FAIL:-}" ] && exit 1
  touch "$STATE"
  grep -v -F "$name " "$STATE" > "$STATE.tmp" 2>/dev/null || true
  echo "$name $arg" >> "$STATE.tmp"
  mv "$STATE.tmp" "$STATE"
  # transaction-fixture fault injection (lives in the FAKE only): after a
  # successful mutation, replace the pkgmgr state DIRECTORY with a regular
  # file so the ownership-state write fails although the preflight passed
  [ -n "${FAKE_SABOTAGE_STATE:-}" ] && { rm -rf "${PKG_STATE_DIR:?}"; : > "${PKG_STATE_DIR:?}"; }
  exit 0
fi
if [ "$1" = "source" ] && [ "$2" = "update" ]; then
  name=""; arg=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) name="$2"; shift 2 ;;
      --arg) arg="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  touch "$STATE"
  grep -v -F "$name " "$STATE" > "$STATE.tmp" 2>/dev/null || true
  echo "$name $arg" >> "$STATE.tmp"
  mv "$STATE.tmp" "$STATE"
  [ -n "${FAKE_SABOTAGE_STATE:-}" ] && { rm -rf "${PKG_STATE_DIR:?}"; : > "${PKG_STATE_DIR:?}"; }
  exit 0
fi
if [ "$1" = "source" ] && [ "$2" = "remove" ]; then
  name=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) name="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  [ -n "${FAKE_WINGET_REMOVE_FAIL:-}" ] && exit 1
  grep -v -F "$name " "$STATE" > "$STATE.tmp" 2>/dev/null || true
  mv "$STATE.tmp" "$STATE" 2>/dev/null || true
  exit 0
fi
exit 0
EOF
  chmod +x "$PWBIN/winget.exe"

  run_ps1() { # run_ps1 <def-json-string> [EXTRA_ENV=val ...]
    local def=$1; shift
    printf '%s' "$def" > "$WDEF"
    env PATH="$PWBIN:$PATH" PKG_LOG_DIR="$LOGS" PKG_STATE_DIR="$SB/psstate" \
      FAKE_STATE="$SB" "$@" \
      "$PSHELL" -NoProfile -File "$REPO_ADD_PS1" -DefFile "$WDEF" \
      >"$SB/psout" 2>"$ERRF"
    PSRC=$?
  }

  WDEF_DEF='{"name":"myrepo","manager":"winget","url":"https://example.com/source"}'

  run_ps1 "$WDEF_DEF"
  if [ "$PSRC" -eq 0 ]; then ok 'ps1 fresh source exits 0'; else bad "ps1 fresh source exit $PSRC"; fi
  if grep -qF 'winget source add --name myrepo --arg https://example.com/source --accept-source-agreements' "$CALLS"; then
    ok 'ps1 runs winget source add with name and arg'
  else
    bad 'ps1 source add call wrong: '"$(grep '^winget ' "$CALLS")"
  fi
  if ls "$LOGS"/repo-add-*.log >/dev/null 2>&1; then ok 'ps1 writes a repo-add-*.log'; else bad 'ps1 did not write a log file'; fi
  if [ -f "$SB/psstate/sources.json" ] && grep -q 'myrepo' "$SB/psstate/sources.json"; then
    ok 'ps1 records ownership in the state file'
  else
    bad 'ps1 ownership state file missing'
  fi

  # same name + same url (owned): default run leaves it untouched
  run_ps1 "$WDEF_DEF"
  if [ "$PSRC" -eq 0 ]; then ok 'ps1 existing owned source without override exits 0'; else bad "ps1 existing owned source (default) exit $PSRC"; fi
  if [ "$(grep -c '^winget source update' "$CALLS" 2>/dev/null)" -eq 0 ]; then
    ok 'ps1 existing owned source without override runs no source update'
  else
    bad 'ps1 existing owned source without override unexpectedly updated the source'
  fi

  # same name + different url (owned) without override: exit 1
  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://new.example.com/source"}'
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 owned different-url without override exits 1'; else bad "ps1 owned different-url (no override) exit $PSRC (expected 1)"; fi

  # same name + different url (owned) with override: source update
  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://new.example.com/source","override":true}'
  if [ "$PSRC" -eq 0 ]; then ok 'ps1 owned different-url with override exits 0'; else bad "ps1 owned override exit $PSRC"; fi
  if grep -qF 'winget source update --name myrepo --arg https://new.example.com/source' "$CALLS"; then
    ok 'ps1 runs winget source update with the url alone as the arg'
  else
    bad 'ps1 source update call wrong: '"$(grep '^winget ' "$CALLS")"
  fi

  # foreign source (not in the state file): same url -> exit 0 untouched;
  # different url -> fail closed even with override
  new_sandbox s19b
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  printf 'myrepo https://foreign.example.com/source\n' > "$SB/winget-sources.state"
  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://foreign.example.com/source"}'
  if [ "$PSRC" -eq 0 ]; then ok 'ps1 foreign same-url exits 0'; else bad "ps1 foreign same-url exit $PSRC"; fi
  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://other.example.com/source","override":true}'
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 foreign different-url with override fails closed (exit 1)'; else bad "ps1 foreign different-url exit $PSRC (expected 1)"; fi
  if ! grep -q '^winget source update' "$CALLS" 2>/dev/null; then
    ok 'ps1 never modified the foreign source'
  else
    bad 'ps1 modified the foreign source'
  fi

  # source list failure: fail closed
  new_sandbox s19c
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  run_ps1 "$WDEF_DEF" FAKE_WINGET_LIST_FAIL=1
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 source list failure fails closed (exit 1)'; else bad "ps1 list failure exit $PSRC (expected 1)"; fi
  if ! grep -q '^winget source add' "$CALLS" 2>/dev/null; then
    ok 'ps1 list failure: no source add attempted'
  else
    bad 'ps1 list failure: source add was attempted anyway'
  fi

  # bad input
  new_sandbox s19d
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  run_ps1 '{"name":"bad repo","manager":"winget","url":"https://example.com/source"}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe name exits 2'; else bad "ps1 unsafe name exit $PSRC (expected 2)"; fi

  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://example.com/with space","override":true}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe url (whitespace) exits 2'; else bad "ps1 unsafe url whitespace exit $PSRC (expected 2)"; fi
  run_ps1 '{"name":"myrepo","manager":"winget","url":"--evil-flag","override":true}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe url (leading dash) exits 2'; else bad "ps1 unsafe url leading dash exit $PSRC (expected 2)"; fi
  run_ps1 "{\"name\":\"myrepo\",\"manager\":\"winget\",\"url\":\"https://example.com/\\\"inj\",\"override\":true}"
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe url (quote) exits 2'; else bad "ps1 unsafe url quote exit $PSRC (expected 2)"; fi
  run_ps1 '{"name":"myrepo","manager":"winget","url":"ftp://example.com/source"}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 non-http(s) url exits 2'; else bad "ps1 non-http(s) url exit $PSRC (expected 2)"; fi

  run_ps1 '{"name":"myrepo","manager":"apt","url":"https://example.com/deb"}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 non-winget manager exits 2'; else bad "ps1 non-winget manager exit $PSRC (expected 2)"; fi

  run_ps1 '{"name": broken'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 bad JSON exits 2'; else bad "ps1 bad JSON exit $PSRC (expected 2)"; fi

  env PATH="$PWBIN:$PATH" PKG_LOG_DIR="$LOGS" PKG_STATE_DIR="$SB/psstate" FAKE_STATE="$SB" \
    "$PSHELL" -NoProfile -File "$REPO_ADD_PS1" -DefFile "$SB/missing.json" \
    >"$SB/psout" 2>"$ERRF"
  PSRC=$?
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 missing definition file exits 2'; else bad "ps1 missing def file exit $PSRC (expected 2)"; fi

  # ---- ownership-state transaction: preflight + post-mutation rollback ----
  # s19e: unwritable state path -> preflight refuses BEFORE any mutation
  new_sandbox s19e
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  : > "$SB/psblocker"   # state path is a regular FILE, not a directory
  run_ps1 "$WDEF_DEF" PKG_STATE_DIR="$SB/psblocker"
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 unwritable state path exits 1 (preflight)'; else bad "ps1 preflight exit $PSRC (expected 1)"; fi
  if ! grep -q '^winget source add' "$CALLS" 2>/dev/null && ! grep -q '^winget source update' "$CALLS" 2>/dev/null; then
    ok 'ps1 preflight failure: no source mutation attempted'
  else
    bad 'ps1 preflight failure: a source mutation was attempted anyway'
  fi
  if cat "$LOGS"/repo-add-*.log 2>/dev/null | grep -qF 'nothing was changed'; then
    ok 'ps1 preflight failure reported before any change'
  else
    bad 'ps1 preflight failure message missing'
  fi

  # s19f: add succeeds, state write fails -> rollback removes the new source
  new_sandbox s19f
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  run_ps1 "$WDEF_DEF" FAKE_SABOTAGE_STATE=1
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 add + state-write failure exits 1'; else bad "ps1 add+state-fail exit $PSRC (expected 1)"; fi
  if grep -qF 'winget source add --name myrepo' "$CALLS" && grep -qF 'winget source remove --name myrepo' "$CALLS"; then
    ok 'ps1 add + state-write failure: rollback removed the newly added source'
  else
    bad 'ps1 add+state-fail rollback call missing: '"$(grep '^winget ' "$CALLS")"
  fi
  if ! grep -q '^myrepo ' "$SB/winget-sources.state" 2>/dev/null; then
    ok 'ps1 add + state-write failure: no unrecorded source left in winget'
  else
    bad 'ps1 add+state-fail: source left registered without ownership record'
  fi
  if cat "$LOGS"/repo-add-*.log 2>/dev/null | grep -qF 'rollback completed'; then
    ok 'ps1 add + state-write failure: rollback completion reported'
  else
    bad 'ps1 add+state-fail: rollback completion not reported'
  fi

  # s19g: owned update succeeds, state write fails -> previous URL restored
  new_sandbox s19g
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  mkdir -p "$SB/psstate"
  printf '{"myrepo":"https://old.example.com/source"}' > "$SB/psstate/sources.json"
  printf 'myrepo https://old.example.com/source\n' > "$SB/winget-sources.state"
  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://new.example.com/source","override":true}' FAKE_SABOTAGE_STATE=1
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 update + state-write failure exits 1'; else bad "ps1 update+state-fail exit $PSRC (expected 1)"; fi
  if grep -qF 'winget source update --name myrepo --arg https://new.example.com/source' "$CALLS" &&
     grep -qF 'winget source update --name myrepo --arg https://old.example.com/source' "$CALLS"; then
    ok 'ps1 update + state-write failure: rollback restored the previous URL'
  else
    bad 'ps1 update+state-fail rollback calls wrong: '"$(grep '^winget ' "$CALLS")"
  fi
  if grep -qF 'myrepo https://old.example.com/source' "$SB/winget-sources.state" 2>/dev/null; then
    ok 'ps1 update + state-write failure: winget source is back at the previous URL'
  else
    bad 'ps1 update+state-fail: previous URL not restored'
  fi

  # s19h: add + state-write failure + rollback failure -> honest report
  new_sandbox s19h
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cp "$WORK/s19/psbin/winget.exe" "$PWBIN/winget.exe" 2>/dev/null || true
  run_ps1 "$WDEF_DEF" FAKE_SABOTAGE_STATE=1 FAKE_WINGET_REMOVE_FAIL=1
  if [ "$PSRC" -eq 1 ]; then ok 'ps1 add + state-fail + rollback-fail exits 1'; else bad "ps1 rollback-fail exit $PSRC (expected 1)"; fi
  if cat "$LOGS"/repo-add-*.log 2>/dev/null | grep -qF 'MANUAL INSPECTION REQUIRED'; then
    ok 'ps1 failed rollback reported as MANUAL INSPECTION REQUIRED'
  else
    bad 'ps1 failed rollback not reported honestly'
  fi
  if cat "$LOGS"/repo-add-*.log 2>/dev/null | grep -qF 'rollback completed'; then
    bad 'ps1 claimed rollback success although the rollback failed'
  else
    ok 'ps1 never claims rollback success when the rollback failed'
  fi
fi

# -------------------------------------------------------------------- summary
echo
echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
