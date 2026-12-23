#!/bin/bash
# tests/test-pkgmgr-repos.sh - fixture tests for the pkgmgr repository
# registration scripts (linux/repo-add.sh and win/repo-add.ps1).
#
# Runs the real repo-add.sh against a hermetic fake environment copied from
# tests/test-pkgmgr-linux.sh: a temp bin dir with fake package-manager shims
# plus symlinks for the coreutils the script needs (python3 is REAL - the
# JSON parsing must work), a temp log dir and temp target dirs (env
# overrides PKG_LOG_DIR / PKG_APT_DIR / PKG_KEYRINGS_DIR / PKG_PACMAN_DIR /
# PKG_DNF_DIR keep the run away from /etc and /usr/share). No root and no
# real package manager required.
#
# repo-add.ps1 is checked as text (param block, winget commands, name
# validation) and, when pwsh/powershell is available, syntax-checked and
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
trap 'rm -rf "$WORK"' EXIT

# tools the script needs inside the sandbox PATH (deliberately NO managers)
COREUTILS="bash date mkdir cat tr awk grep sed sort head tail rm timeout python3 mktemp"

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

run_repo_add() { # run_repo_add <def-json-string>: runs repo-add.sh on it
  printf '%s' "$1" > "$SB/def.json"
  OUT="$(PATH="$BIN" PKG_LOG_DIR="$LOGS" PKG_APT_DIR="$APTD" \
    PKG_KEYRINGS_DIR="$KEYS" PKG_PACMAN_DIR="$PACD" PKG_DNF_DIR="$DNFD" \
    PKG_APT_MAIN_LIST="$SB/apt-main.list" PKG_PACMAN_MAIN="$SB/pacman-main.conf" \
    FAKE_STATE="$SB" bash "$REPO_ADD" "$SB/def.json" 2>"$ERRF")"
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

mk_flatpak() {
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
STATE="$FAKE_STATE/flatpak-remotes.state"
case "$1" in
  remotes)
    [ -f "$STATE" ] && cat "$STATE"
    exit 0
    ;;
  remote-add)
    name=""
    for a in "${@:2}"; do
      case "$a" in --*) ;; *) [ -z "$name" ] && name="$a" ;; esac
    done
    touch "$STATE"
    grep -qx "$name" "$STATE" 2>/dev/null || echo "$name" >> "$STATE"
    exit 0
    ;;
  remote-modify)
    exit 0
    ;;
esac
exit 0
EOF
}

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

echo '== 4. apt key fetch failure exits 1 with a FAILURE log =='
new_sandbox s4
mk_curl_fail; mk_gpg; mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/deb","key_url":"https://broken/key.asc","suite":"trixie","components":"main"}'
assert_exit 1 'apt key fetch failure exits 1'
assert_no_stdout 'apt key fetch failure: stdout stays empty'
if grep -q 'FAILURE' "$ERRF"; then ok 'apt key fetch failure logs a FAILURE line'; else bad 'apt key fetch failure missing FAILURE log line'; fi

# ------------------------------------------------------------------- pacman

echo '== 5. pacman: conf, pacman-key add + lsign, pacman -Sy =='
new_sandbox s5
mk_curl; mk_gpg; mk_pacman; mk_pacman_key
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","key_url":"https://example.com/key.asc","extra_args":""}'
assert_exit 0 'pacman happy path exits 0'
assert_no_stdout 'pacman happy path: stdout stays empty'
assert_file_equals "$PACD/pkgmgr-myrepo.conf" \
  '[pkgmgr-myrepo]
Server = https://example.com/pacman' \
  'pacman writes /etc/pacman.d/pkgmgr-myrepo.conf'
if called 'pacman-key --add'; then ok 'pacman-key --add called with the key file'; else bad 'pacman-key --add not called'; fi
if called 'pacman-key --lsign-key ABCD1234EF567890ABCDEF0123456789ABCDEF01'; then
  ok 'pacman-key --lsign-key called with the derived fingerprint'
else
  bad 'pacman-key --lsign-key not called with the derived fingerprint'
fi
if called 'pacman -Sy'; then ok 'pacman runs pacman -Sy'; else bad 'pacman did not run pacman -Sy'; fi

echo '== 6. pacman lsign failure is non-fatal (warning only) =='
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
assert_exit 0 'pacman lsign failure still exits 0'
assert_no_stdout 'pacman lsign failure: stdout stays empty'
if grep -q 'lsign' "$ERRF"; then ok 'pacman lsign failure is logged'; else bad 'pacman lsign failure not logged'; fi
if called 'pacman -Sy'; then ok 'pacman -Sy still runs after lsign failure'; else bad 'pacman -Sy skipped after lsign failure'; fi

echo '== 6b. pacman re-run: default skips, override rewrites =='
new_sandbox s6b
mk_curl; mk_gpg; mk_pacman
DEF='{"name":"myrepo","manager":"pacman","url":"https://example.com/pacman","extra_args":""}'
run_repo_add "$DEF"
run_repo_add "$DEF"
assert_exit 0 'pacman re-run (default) exits 0'
if grep -q 'already registered' "$ERRF"; then ok 'pacman re-run (default) skips with a log line'; else bad 'pacman re-run (default) missing already-registered log'; fi
if [ "$(calls pacman)" -eq 1 ]; then ok 'pacman -Sy only on the first run'; else bad "pacman called $(calls pacman) times, expected 1"; fi
run_repo_add '{"name":"myrepo","manager":"pacman","url":"https://new.example.com/pacman","extra_args":"","override":true}'
assert_exit 0 'pacman re-run with override exits 0'
if grep -q 'Server = https://new.example.com/pacman' "$PACD/pkgmgr-myrepo.conf"; then
  ok 'pacman override rewrites the conf with the new url'
else
  bad 'pacman override did not rewrite the conf'
fi

# ---------------------------------------------------------------------- dnf

echo '== 7. dnf: .repo with gpgkey, then dnf -q makecache =='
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
gpgkey=https://example.com/key.asc' \
  'dnf writes yum.repos.d/pkgmgr-myrepo.repo with gpgkey'
if called 'dnf -q makecache'; then ok 'dnf runs dnf -q makecache'; else bad 'dnf did not run dnf -q makecache'; fi

echo '== 8. dnf without key_url omits the gpgkey line =='
new_sandbox s8
mk_dnf
run_repo_add '{"name":"norepo","manager":"dnf","url":"https://example.com/rpms"}'
assert_exit 0 'dnf without key_url exits 0'
assert_no_stdout 'dnf without key_url: stdout stays empty'
if [ -f "$DNFD/pkgmgr-norepo.repo" ] && ! grep -q 'gpgkey' "$DNFD/pkgmgr-norepo.repo"; then
  ok 'dnf without key_url omits gpgkey'
else
  bad 'dnf without key_url wrote a gpgkey line'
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

# ------------------------------------------------------------------ flatpak

echo '== 9. flatpak: remote-add --if-not-exists with extra_args =='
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

echo '== 10. flatpak re-run: default skips, override re-points via remote-modify =='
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
  ok 'flatpak override runs remote-modify with the new url'
else
  bad 'flatpak override remote-modify call wrong: '"$(grep '^flatpak remote-modify' "$CALLS")"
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
OUT="$(PATH="$BIN" PKG_LOG_DIR="$LOGS" PKG_APT_DIR="$APTD" \
  PKG_KEYRINGS_DIR="$KEYS" PKG_PACMAN_DIR="$PACD" PKG_DNF_DIR="$DNFD" \
  PKG_APT_MAIN_LIST="$SB/apt-main.list" PKG_PACMAN_MAIN="$SB/pacman-main.conf" \
  FAKE_STATE="$SB" bash "$REPO_ADD" "$SB/def.json" 2>"$ERRF")"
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

echo '== 16d. apt url containing whitespace exits 2 =='
new_sandbox s16d
mk_apt_get
run_repo_add '{"name":"myrepo","manager":"apt","url":"https://example.com/with space","suite":"trixie","components":"main"}'
assert_exit 2 'apt url with whitespace exits 2'
if grep -q 'whitespace' "$ERRF"; then ok 'apt whitespace url is logged'; else bad 'apt whitespace url log line missing'; fi
if [ ! -e "$APTD/pkgmgr-myrepo.list" ]; then ok 'no .list written for a whitespace url'; else bad '.list written for a whitespace url'; fi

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

# ------------------------------------------------------------------- pwsh
# functional checks under pwsh/powershell when available; skipped otherwise

PSHELL=""
for c in pwsh powershell; do
  if command -v "$c" >/dev/null 2>&1; then PSHELL="$c"; break; fi
done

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

  echo '== 19. repo-add.ps1 functional: add, update, bad input =='
  new_sandbox s19
  PWBIN="$SB/psbin"; WDEF="$SB/wdef.json"
  mkdir -p "$PWBIN"
  cat > "$PWBIN/winget.exe" <<'EOF'
#!/bin/bash
echo "winget $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "source" ] && [ "$2" = "list" ]; then
  echo "Name    Arg"
  if [ -f "$FAKE_STATE/winget-source-exists" ]; then
    echo "myrepo https://example.com/source"
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "$PWBIN/winget.exe"

  run_ps1() { # run_ps1 <def-json-string>: runs repo-add.ps1 on it
    printf '%s' "$1" > "$WDEF"
    PATH="$PWBIN:$PATH" PKG_LOG_DIR="$LOGS" FAKE_STATE="$SB" \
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
  if ls "$LOGS"/repo-add-*.log >/dev/null 2>&1; then ok 'ps1 writes a repo-add-<timestamp>.log'; else bad 'ps1 did not write a log file'; fi

  touch "$SB/winget-source-exists"   # now winget source list reports it
  run_ps1 "$WDEF_DEF"
  if [ "$PSRC" -eq 0 ]; then ok 'ps1 existing source without override exits 0 (left untouched)'; else bad "ps1 existing source (default) exit $PSRC"; fi
  if ! grep -qF 'winget source update' "$CALLS"; then
    ok 'ps1 existing source without override runs no source update'
  else
    bad 'ps1 existing source without override unexpectedly updated the source'
  fi

  printf '%s' '{"name":"myrepo","manager":"winget","url":"https://example.com/source","extra_args":"--trust-level existing","override":true}' > "$WDEF"
  run_ps1 "$(cat "$WDEF")"
  if [ "$PSRC" -eq 0 ]; then ok 'ps1 existing source with override exits 0'; else bad "ps1 existing source exit $PSRC"; fi
  if grep -qF 'winget source update --name myrepo --arg https://example.com/source' "$CALLS"; then
    ok 'ps1 runs winget source update with the url alone as the arg'
  else
    bad 'ps1 source update call wrong: '"$(grep '^winget ' "$CALLS")"
  fi
  if grep -qF 'winget source update --name myrepo --arg https://example.com/source --trust-level existing' "$CALLS"; then
    bad 'ps1 must NOT append extra_args to the winget arg (injection channel)'
  else
    ok 'ps1 does not append extra_args to the winget arg'
  fi
  if grep -q 'extra_args ignored for winget' "$ERRF" || grep -rq 'extra_args ignored for winget' "$LOGS"; then
    ok 'ps1 logs that extra_args is ignored for winget'
  else
    bad 'ps1 missing the extra_args-ignored log line'
  fi

  run_ps1 '{"name":"bad repo","manager":"winget","url":"https://example.com/source"}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe name exits 2'; else bad "ps1 unsafe name exit $PSRC (expected 2)"; fi

  run_ps1 '{"name":"myrepo","manager":"winget","url":"https://example.com/with space","override":true}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe url (whitespace) exits 2'; else bad "ps1 unsafe url whitespace exit $PSRC (expected 2)"; fi
  run_ps1 '{"name":"myrepo","manager":"winget","url":"--evil-flag","override":true}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe url (leading dash) exits 2'; else bad "ps1 unsafe url leading dash exit $PSRC (expected 2)"; fi
  run_ps1 "{\"name\":\"myrepo\",\"manager\":\"winget\",\"url\":\"https://example.com/\\\"inj\",\"override\":true}"
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 unsafe url (quote) exits 2'; else bad "ps1 unsafe url quote exit $PSRC (expected 2)"; fi

  run_ps1 '{"name":"myrepo","manager":"apt","url":"https://example.com/deb"}'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 non-winget manager exits 2'; else bad "ps1 non-winget manager exit $PSRC (expected 2)"; fi

  run_ps1 '{"name": broken'
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 bad JSON exits 2'; else bad "ps1 bad JSON exit $PSRC (expected 2)"; fi

  PATH="$PWBIN:$PATH" PKG_LOG_DIR="$LOGS" FAKE_STATE="$SB" \
    "$PSHELL" -NoProfile -File "$REPO_ADD_PS1" -DefFile "$SB/missing.json" \
    >"$SB/psout" 2>"$ERRF"
  PSRC=$?
  if [ "$PSRC" -eq 2 ]; then ok 'ps1 missing definition file exits 2'; else bad "ps1 missing def file exit $PSRC (expected 2)"; fi
fi

# -------------------------------------------------------------------- summary
echo
echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
