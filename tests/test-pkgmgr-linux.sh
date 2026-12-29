#!/bin/bash
# tests/test-pkgmgr-linux.sh - fixture tests for the pkgmgr Linux scripts.
#
# Runs the real collector.sh / runner.sh against a hermetic fake environment:
# a temp bin dir with fake package-manager shims plus symlinks for the
# coreutils the scripts need, a temp cache dir and a temp log dir (env
# overrides PKG_CACHE_DIR / PKG_LOG_DIR). No root and no real package manager
# required - the scripts resolve binaries via `command -v`, so the restricted
# PATH is enough.
#
# Run:  bash tests/test-pkgmgr-linux.sh   (from the repo root)
# Exits non-zero if any check fails.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COLLECTOR="$ROOT/pkgmgr/backend/pkgmgr/scripts/linux/collector.sh"
RUNNER="$ROOT/pkgmgr/backend/pkgmgr/scripts/linux/runner.sh"

[ -f "$COLLECTOR" ] || { echo "missing $COLLECTOR" >&2; exit 1; }
[ -f "$RUNNER" ] || { echo "missing $RUNNER" >&2; exit 1; }

PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok  - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  - %s\n' "$1"; }

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT

# tools the scripts need inside the sandbox PATH (deliberately NO managers)
COREUTILS="bash date find mkdir cat tr awk grep sed sort head tail sleep rm mv chmod mktemp pkill id runuser timeout python3"

new_sandbox() { # $1 sandbox name -> sets SB BIN CACHE LOGS STATE ERRF
  SB="$WORK/$1"
  BIN="$SB/bin"; CACHE="$SB/cache"; LOGS="$SB/logs"; STATE="$SB/state"; ERRF="$SB/stderr"
  mkdir -p "$BIN" "$CACHE" "$LOGS" "$STATE"
  local t p
  for t in $COREUTILS; do
    p="$(command -v "$t" 2>/dev/null)"
    [ -n "$p" ] && ln -sf "$p" "$BIN/$t"
  done
}

fake() { # fake <name>: create an executable shim from stdin
  local name=$1
  rm -f "$BIN/$name"   # replace a symlinked coreutils (id/runuser) if present
  cat > "$BIN/$name"
  chmod +x "$BIN/$name"
}

BUILD_USER=""
BREW_USER=""
run_collector() {
  OUT="$(PATH="$BIN" PKG_CACHE_DIR="$CACHE" PKG_LOG_DIR="$LOGS" \
    PKG_REBOOT_REQUIRED_FILE="$SB/no-reboot" FAKE_STATE="$STATE" \
    OCS_PKGMGR_BUILD_USER="$BUILD_USER" OCS_PKGMGR_BREW_USER="$BREW_USER" \
    bash "$COLLECTOR" "$@" 2>"$ERRF")"
  RC=$?
}

run_runner() {
  OUT="$(PATH="$BIN" PKG_CACHE_DIR="$CACHE" PKG_LOG_DIR="$LOGS" PKG_REBOOT_REQUIRED_FILE="$SB/no-reboot" \
    FAKE_STATE="$STATE" OCS_PKGMGR_BUILD_USER="$BUILD_USER" \
    OCS_PKGMGR_BREW_USER="$BREW_USER" bash "$RUNNER" "$@" 2>>"$ERRF")"
  RC=$?
}

# assert helpers ------------------------------------------------------------
pyassert() { # pyassert <python expression over `rows`> <description>
  local code=$1 desc=$2
  if printf '%s' "$OUT" | python3 -c "
import json, sys
rows = json.load(sys.stdin)
assert $code
" 2>/dev/null; then
    ok "$desc"
  else
    bad "$desc"
  fi
}

is_single_line_json() { # $1 = output: non-empty, one line, a JSON array
  [ -n "$1" ] || return 1
  [ "$(printf '%s\n' "$1" | wc -l)" -eq 1 ] || return 1
  printf '%s' "$1" | python3 -c 'import json,sys; sys.exit(0 if isinstance(json.load(sys.stdin), list) else 1)' 2>/dev/null
}

contains() { case "$OUT" in *"$1"*) return 0 ;; esac; return 1; }

calls() { # number of recorded shim invocations for $1
  local n
  n=$(grep -c "^$1 " "$STATE/calls.log" 2>/dev/null)
  echo "${n:-0}"
}

called() { grep -qF "$1" "$STATE/calls.log" 2>/dev/null; }

# Whole-line match: a prefix such as "nix profile upgrade --all" would also
# match the longer "--all --dry-run" line with the substring helper above.
called_exact() { grep -qxF "$1" "$STATE/calls.log" 2>/dev/null; }

# ---------------------------------------------------------------- fake shims

mk_dpkg() {
  fake dpkg <<'EOF'
#!/bin/bash
# fake dpkg: detection target + --compare-versions emulation
if [ "$1" = "--compare-versions" ]; then
  a=$2; op=$3; b=$4
  lt=0; eq=0
  if [ "$a" = "$b" ]; then eq=1
  elif [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | sed -n '1p')" = "$a" ]; then lt=1
  fi
  if [ "$op" = "lt" ] || [ "$op" = "<<" ]; then [ $lt -eq 1 ] && exit 0; exit 1; fi
  if [ "$op" = "le" ] || [ "$op" = "<=" ]; then if [ $lt -eq 1 ] || [ $eq -eq 1 ]; then exit 0; fi; exit 1; fi
  if [ "$op" = "eq" ] || [ "$op" = "=" ]; then [ $eq -eq 1 ] && exit 0; exit 1; fi
  if [ "$op" = "gt" ] || [ "$op" = ">>" ]; then if [ $lt -eq 0 ] && [ $eq -eq 0 ]; then exit 0; fi; exit 1; fi
  if [ "$op" = "ge" ] || [ "$op" = ">=" ]; then [ $lt -eq 0 ] && exit 0; exit 1; fi
  exit 1
fi
exit 0
EOF
}

mk_dpkg_query() {
  fake dpkg-query <<'EOF'
#!/bin/bash
echo "dpkg-query $*" >> "$FAKE_STATE/calls.log"
last="${!#}"
if [ -n "$last" ] && [ "${last:0:1}" != "-" ]; then
  case "$last" in
    7zip)    echo "24.08" ;;
    bash)    echo "5.2.15" ;;
    firefox) echo "125.0.1" ;;
    heldpkg) echo "1.0" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
printf '7zip\t24.08\nbash\t5.2.15\nfirefox\t125.0.1\nheldpkg\t1.0\n'
exit 0
EOF
}

mk_apt_pending() {
  fake apt <<'EOF'
#!/bin/bash
echo "apt $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "list" ]; then
  echo "Listing..."
  echo "firefox/jammy-updates 126.0.1 [upgradable from: 125.0.1]"
  echo "heldpkg/jammy 2.0 [upgradable from: 1.0]"
  exit 0
fi
exit 0
EOF
}

mk_apt_none() {
  fake apt <<'EOF'
#!/bin/bash
echo "apt $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "list" ]; then
  echo "Listing..."
  exit 0
fi
exit 0
EOF
}

mk_apt_mark() {
  fake apt-mark <<'EOF'
#!/bin/bash
[ "$1" = "showhold" ] && echo "heldpkg"
exit 0
EOF
}

mk_apt_get() {
  fake apt-get <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "--version" ]; then
  echo "apt 2.7.14 (amd64)"
  exit 0
fi
echo "Reading package lists... Done"
echo "Setting up packages ... Done"
exit 0
EOF
}

mk_apt_cache() {
  fake apt-cache <<'EOF'
#!/bin/bash
echo "apt-cache $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "policy" ]; then
  case "$2" in
    7zip)    echo "7zip:"; echo "  Installed: 24.08"; echo "  Candidate: 24.09" ;;
    bash)    echo "bash:"; echo "  Installed: 5.2.15"; echo "  Candidate: 5.2.15" ;;
    firefox) echo "firefox:"; echo "  Candidate: 126.0.1" ;;
    heldpkg) echo "heldpkg:"; echo "  Candidate: 2.0" ;;
    newpkg)  echo "newpkg:"; echo "  Candidate: 1.0" ;;
    # REAL apt-cache policy exits 0 even for unknown ids and prints NO
    # Candidate line - the probe must judge the output, not the exit code
    *) exit 0 ;;
  esac
  exit 0
fi
exit 1
EOF
}

mk_apt_pending_origin() { # pending upgrades incl. 7zip (main repo candidate)
  fake apt <<'EOF'
#!/bin/bash
echo "apt $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "list" ]; then
  echo "Listing..."
  echo "7zip/jammy 24.09 [upgradable from: 24.08]"
  echo "firefox/jammy-updates 126.0.1 [upgradable from: 125.0.1]"
  echo "heldpkg/jammy 2.0 [upgradable from: 1.0]"
  exit 0
fi
exit 0
EOF
}

mk_apt_cache_origin() { # policy output with version tables (real origins)
  fake apt-cache <<'EOF'
#!/bin/bash
echo "apt-cache $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "policy" ]; then
  for p in "${@:2}"; do
    case "$p" in
      7zip)
        printf '7zip:\n  Installed: 24.08\n  Candidate: 24.09\n  Version table:\n *** 24.08 500\n        100 /var/lib/dpkg/status\n     24.09 500\n        500 http://deb.debian.org/debian trixie/main amd64 Packages\n' ;;
      bash)
        printf 'bash:\n  Installed: 5.2.15\n  Candidate: 5.2.15\n' ;;
      firefox)
        printf 'firefox:\n  Installed: 125.0.1\n  Candidate: 126.0.1\n  Version table:\n *** 125.0.1 500\n        100 /var/lib/dpkg/status\n     126.0.1 500\n        500 http://security.debian.org/debian-security trixie-security/updates main amd64 Packages\n' ;;
      heldpkg)
        printf 'heldpkg:\n  Installed: 1.0\n  Candidate: 2.0\n  Version table:\n *** 1.0 500\n        100 /var/lib/dpkg/status\n     2.0 500\n        500 http://example.org/apt custom/main amd64 Packages\n' ;;
      # REAL apt-cache policy exits 0 even for unknown ids (no Candidate
      # line) - judging must happen on the output, not the exit code
      *) exit 0 ;;
    esac
  done
  exit 0
fi
exit 1
EOF
}

apt_set() { # standard fake apt family (with pending upgrades)
  mk_dpkg; mk_dpkg_query; mk_apt_pending; mk_apt_mark; mk_apt_get; mk_apt_cache
}

mk_pacman_basic() {
  fake pacman <<'EOF'
#!/bin/bash
echo "pacman $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  -Qm) exit 0 ;;
  -Q)  printf 'linux 6.6.0\nfirefox 125.0-1\ncachyos-settings 1.0-1\n'; exit 0 ;;
  -Q*) printf 'Name : x\nVersion : 125.0-1\n'; exit 0 ;;
  -Sl) printf 'core linux 6.6.0-1\nextra firefox 125.0-1\ncachyos cachyos-settings 1.0-1\n'; exit 0 ;;
  -Si) case "$2" in
         firefox) printf 'Repository : core\nVersion : 126.0-1\n'; exit 0 ;;
         *) echo "error: target not found: $2" >&2; exit 1 ;;
       esac ;;
  -S)  echo "error: target not found: ${!#}" >&2; exit 1 ;;
  --version) echo "Pacman v6.1.0 - libalpm v13.0.0"; exit 0 ;;
esac
exit 0
EOF
}

mk_pacman_aur() { # with a foreign (AUR) package "yay-thing"
  fake pacman <<'EOF'
#!/bin/bash
echo "pacman $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  -Qm) printf 'yay-thing 1.0\n'; exit 0 ;;
  -Q)  printf 'linux 6.6.0\nfirefox 125.0-1\ncachyos-settings 1.0-1\nyay-thing 1.0\n'; exit 0 ;;
  -Q*) printf 'Name : x\nVersion : 1.0\n'; exit 0 ;;
  -Sl) printf 'core linux 6.6.0-1\nextra firefox 125.0-1\ncachyos cachyos-settings 1.0-1\n'; exit 0 ;;
  -Si) case "$2" in
         firefox) printf 'Repository : core\nVersion : 126.0-1\n'; exit 0 ;;
         *) echo "error: target not found: $2" >&2; exit 1 ;;
       esac ;;
  -S)  echo "error: target not found: ${!#}" >&2; exit 1 ;;
  --version) echo "Pacman v6.1.0 - libalpm v13.0.0"; exit 0 ;;
esac
exit 0
EOF
}

mk_expac() { # expac -S '%n\t%r': preferred one-call name->repo map
  fake expac <<'EOF'
#!/bin/bash
echo "expac $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "-S" ]; then
  printf 'linux\tcore\nfirefox\textra\ncachyos-settings\tcachyos\n'
  exit 0
fi
exit 0
EOF
}

mk_checkupdates() {
  fake checkupdates <<'EOF'
#!/bin/bash
echo "checkupdates $*" >> "$FAKE_STATE/calls.log"
echo "firefox 125.0-1 -> 126.0-1"
exit 0
EOF
}

mk_yay() {
  fake yay <<'EOF'
#!/bin/bash
echo "yay $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  -Qua) echo "yay-thing 1.0 -> 1.1"; exit 0 ;;
  -Si)  printf 'Repository : aur\nName : yay-thing\nVersion : 1.1-1\n'; exit 0 ;;
  -Ss)  echo "aur/yay-thing 1.1-1 (+0|-1)"; exit 0 ;;
  -S)   echo "resolving dependencies..."; echo "Installing yay-thing 1.1-1"; exit 0 ;;
esac
exit 0
EOF
}

mk_flatpak() {
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Flatpak 1.14.7"; exit 0 ;;
  # remote-info: the AVAILABILITY probe (flatpak info only knows installed apps)
  remote-info)
    case "$3" in
      org.mozilla.firefox|org.gnome.Calculator) echo "Version: 125.0.1"; exit 0 ;;
    esac
    echo "error: app not found in flathub" >&2
    exit 1 ;;
  list)
    case " $* " in
      *' --user '*)
        # the duplicate firefox here must be skipped (system wins)
        printf 'org.mozilla.firefox\tFirefox\t125.0.1\tflathub\norg.gnome.Calculator\tCalculator\t46.0\tflathub\n'
        ;;
      *) printf 'org.mozilla.firefox\tFirefox\t125.0.1\tflathub\n' ;;
    esac
    exit 0 ;;
  update)
    case " $* " in
      *' --no-deploy '*|*' --dry-run '*)
        printf '\tID\tArch\tBranch\tRemote\tDownload\n'
        printf '\t1.)\torg.mozilla.firefox\tx86_64\tstable\tflathub\t< 141.5 MB\n'
        ;;
      *) echo "Updating org.mozilla.firefox" ;;
    esac
    exit 0 ;;
esac
exit 0
EOF
}

mk_flatpak_weird() { # app name containing double quotes (manual escaping)
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Flatpak 1.14.7"; exit 0 ;;
  list)
    case " $* " in *' --user '*) exit 0 ;; esac
    printf 'org.example.Weird\tWeird "Quotes" App\t1.0\tflathub\n'
    exit 0 ;;
  update) exit 0 ;;
esac
exit 0
EOF
}

mk_flatpak_probe() { # AVAILABILITY probe fixture: org.example.NewApp is known
  # to the flathub remote (remote-info) but NOT installed (list is empty) -
  # the flatpak-info probe of the old code could never resolve this install
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Flatpak 1.14.7"; exit 0 ;;
  list) exit 0 ;;
  remote-info)
    case "$3" in
      org.example.NewApp)
        echo "ID: org.example.NewApp"
        echo "Version: 1.2.3"
        echo "Ref: app/org.example.NewApp/x86_64/stable"
        exit 0 ;;
    esac
    echo "error: Remote \"flathub\" doesn't have ref app/$3" >&2
    exit 1 ;;
  install) echo "installing ${!#}"; exit 0 ;;
  update) printf '\tID\tArch\tBranch\tRemote\tDownload\n'; exit 0 ;;
esac
exit 1
EOF
}

mk_snap() {
  fake snap <<'EOF'
#!/bin/bash
echo "snap $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  version) echo "snap    2.62.0"; exit 0 ;;
  list)
    if [ "$#" -gt 1 ]; then
      case "$2" in
        firefox) printf 'Name    Version   Rev  Tracking       Publisher   Notes\nfirefox 125.0.1   4032 latest/stable  mozilla+    -\n' ;;
        *) exit 1 ;;
      esac
      exit 0
    fi
    cat <<'SNAPLIST'
Name           Version    Rev   Tracking       Publisher   Notes
firefox        125.0.1    4032  latest/stable  mozilla+    -
core20         20240408   2105  latest/stable  canonical+  -
snapd          2.62       2141  latest/stable  snapd+       snapd
bare           1.0        5     latest/stable  canonical+  base
gnome-42-2208  0.1        123   latest/stable  canonical+  -
SNAPLIST
    exit 0 ;;
  refresh)
    if [ "$2" = "--list" ]; then
      printf 'Name     Version  Rev   Publisher  Notes\nfirefox  126.0    4032  mozilla+   -\n'
      exit 0
    fi
    if [ "$#" -gt 1 ]; then
      # refreshing a single snap (Reinstall mode): never hangs
      echo "snap refresh: refreshing $2"
      exit 0
    fi
    echo "snap refresh: downloading firefox 126.0"
    exec sleep 300 ;;
  info)
    case "$2" in firefox) echo "name: firefox"; exit 0 ;; esac
    exit 1 ;;
  install) echo "snap install: done"; exit 0 ;;
  remove)  echo "snap remove: removed ${!#}"; exit 0 ;;
esac
exit 0
EOF
}

mk_rpm() {
  fake rpm <<'EOF'
#!/bin/bash
echo "rpm $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "-qa" ]; then
  printf 'firefox\t126.0-1.fc40\tupdates\n'
  printf 'coolapp\t1.0-1.fc40\tcopr:copr.fedorainfracloud.org:me:myrepo\n'
  printf 'orphan\t2.0-1.fc40\t(none)\n'
  exit 0
fi
if [ "$1" = "-q" ]; then
  case "${!#}" in firefox) echo "125.0-1.fc40"; exit 0 ;; esac
  exit 1
fi
exit 0
EOF
}

mk_dnf() {
  fake dnf <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "4.18.1"; exit 0 ;;
  -q) printf 'firefox.x86_64 127.0-1.fc40 updates\n'; exit 100 ;;
  info)
    case "$2" in
      firefox) echo "Version      : 127.0-1.fc40"; exit 0 ;;
    esac
    exit 1 ;;
  -y) echo "upgrading..."; exit 0 ;;
esac
exit 0
EOF
}

mk_apk() { # fake apk (apk-tools 2.14): list --installed + apk version
  fake apk <<'EOF'
#!/bin/bash
echo "apk $*" >> "$FAKE_STATE/calls.log"
if [ -f "$FAKE_STATE/apk-fail" ]; then
  echo "ERROR: Unable to lock database: Permission denied" >&2
  exit 1
fi
case "$1" in
  --version) echo "apk-tools 2.14.0, compiled for x86_64."; exit 0 ;;
  version)
    if [ -f "$FAKE_STATE/apk-no-index" ]; then
      echo "WARNING: Ignoring /var/cache/apk/APKINDEX.tar.gz: No such file or directory"
      exit 0
    fi
    printf 'Installed:                Available:\n'
    printf 'musl-1.2.4-r0             < 1.2.4-r1\n'
    printf 'busybox-1.36.1-r5         < 1.36.1-r6\n'
    exit 0
    ;;
  list)
    printf 'alpine-baselayout-3.4.3-r1 Base layout {alpine-baselayout} (GPL-2.0)\n'
    printf 'busybox-1.36.1-r5 Core utilities {busybox} (GPL-2.0)\n'
    printf 'musl-1.2.4-r0 the musl c library {musl} (MIT)\n'
    exit 0
    ;;
  info)
    case "$2" in
      -v)
        case "$3" in
          musl) echo "musl-1.2.4-r0"; exit 0 ;;
        esac
        exit 1
        ;;
    esac
    exit 1
    ;;
  search)
    case "$3" in
      musl|hello) echo "$3-1.0-r0"; exit 0 ;;
    esac
    exit 0
    ;;
  add)
    if [ "${FAKE_STATE:-}" ] && [ -f "$FAKE_STATE/apk-add-fail" ]; then
      echo "ERROR: musl-9.9: temporary error" >&2
      exit 1
    fi
    exit 0
    ;;
  upgrade|del|fix) exit 0 ;;
esac
exit 0
EOF
}

mk_apk_old() { # fake apk-tools < 2.11: no "apk list", only "apk info -v"
  fake apk <<'EOF'
#!/bin/bash
echo "apk $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "apk-tools 2.10.8, compiled for x86_64."; exit 0 ;;
  version) printf 'musl-1.1.24-r2             < 1.1.24-r3\n'; exit 0 ;;
  list) echo "apk: unrecognized command 'list'" >&2; exit 1 ;;
  info)
    case "$2" in
      -v)
        if [ -n "${3:-}" ]; then echo "$3-1.1.24-r2"; exit 0; fi
        printf 'musl-1.1.24-r2\nalpine-baselayout-3.2.0-r0\n'
        exit 0
        ;;
    esac
    exit 1
    ;;
esac
exit 0
EOF
}

mk_pkg() {
  fake pkg <<'EOF'
#!/bin/bash
echo "pkg $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "1.21.3"; exit 0 ;;
  query)
    case "$*" in *%n*) printf 'pkgapp\t1.0\twww/pkgapp\n' ;; *) echo "1.0" ;; esac
    exit 0 ;;
  rquery) echo "1.1"; exit 0 ;;
  upgrade) printf 'The following 1 package(s) will be affected:\nInstalled packages to be UPGRADED:\n\tpkgapp: 1.0 -> 1.1\n'; exit 0 ;;
  info)
    case "$2" in pkgapp) exit 0 ;; esac
    exit 1 ;;
  install) echo "Installing pkgapp-1.1"; exit 0 ;;
esac
exit 0
EOF
}

mk_nix_flakes() { # fake flakes CLI: profile list/install/upgrade/remove
  fake nix <<'EOF'
#!/bin/bash
echo "nix $*" >> "$FAKE_STATE/calls.log"
if [ -f "$FAKE_STATE/nix-fail" ]; then
  echo "error: opening lock file '/nix/var/nix/daemon-socket/socket': No such file or directory" >&2
  exit 1
fi
case "$1" in
  --version) echo "nix (Nix) 2.18.1"; exit 0 ;;
  eval) echo "firefox-126.0"; exit 0 ;;
  profile)
    case "$2" in
      list)
        for arg in "$@"; do
          if [ "$arg" = "--json" ]; then
            printf '%s\n' '{"version":3,"elements":{"hello":{"active":true,"attrPath":"legacyPackages.x86_64-linux.hello","originalUrl":"flake:nixpkgs","storePaths":["/nix/store/0000000000000000000000000000001-hello-2.12.1"],"url":"flake:nixpkgs"},"ripgrep":{"active":true,"attrPath":"legacyPackages.x86_64-linux.ripgrep","originalUrl":"github:BurntSushi/ripgrep","storePaths":["/nix/store/0000000000000000000000000000002-ripgrep-14.1.0"],"url":"github:BurntSushi/ripgrep"}}}'
            exit 0
          fi
        done
        printf 'Name:               hello\n'
        printf 'Flake attribute:    legacyPackages.x86_64-linux.hello\n'
        printf 'Original flake URL: flake:nixpkgs\n'
        printf 'Store paths:        /nix/store/0000000000000000000000000000001-hello-2.12.1\n'
        printf '\n'
        printf 'Name:               ripgrep\n'
        printf 'Flake attribute:    legacyPackages.x86_64-linux.ripgrep\n'
        printf 'Original flake URL: github:BurntSushi/ripgrep\n'
        printf 'Store paths:        /nix/store/0000000000000000000000000000002-ripgrep-14.1.0\n'
        exit 0
        ;;
      upgrade)
        case " $* " in
          *' --dry-run '*)
            echo "these paths will be fetched (0.05 MiB download):"
            echo "  /nix/store/0000000000000000000000000000003-hello-2.12.2"
            exit 0
            ;;
        esac
        exit 0
        ;;
      install|remove) exit 0 ;;
    esac
    ;;
esac
exit 0
EOF
}

mk_nix_classic() { # fake classic CLI (nix-env): "name-version" listing
  fake nix-env <<'EOF'
#!/bin/bash
echo "nix-env $*" >> "$FAKE_STATE/calls.log"
if [ -f "$FAKE_STATE/nix-fail" ]; then
  echo "error: nix-env: no usable profile" >&2
  exit 1
fi
case "$1" in
  --version) echo "nix-env (Nix) 2.15.0"; exit 0 ;;
  --compare-versions) exit 0 ;;
  -qa) echo "firefox-126.0"; exit 0 ;;
  -q) printf 'hello-2.12.1\npython3-3.12.2\n'; exit 0 ;;
  -u)
    case " $* " in
      *' --dry-run '*)
        printf 'upgrading hello-2.12.1 to hello-2.12.2\n'
        echo "  /nix/store/0000000000000000000000000000003-hello-2.12.2"
        exit 0
        ;;
    esac
    exit 0
    ;;
  -iA|-e) exit 0 ;;
esac
exit 0
EOF
}

mk_nix_list_shape() { # nix profile list --json with "elements" as a LIST
  fake nix <<'EOF'
#!/bin/bash
echo "nix $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "nix (Nix) 2.20.5"; exit 0 ;;
  profile)
    case "$2" in
      list)
        for arg in "$@"; do
          if [ "$arg" = "--json" ]; then
            printf '%s\n' '{"version":3,"elements":[{"name":"hello","originalUrl":"flake:nixpkgs","storePaths":["/nix/store/0000000000000000000000000000001-hello-2.12.1"]}]}'
            exit 0
          fi
        done
        exit 1
        ;;
      upgrade) exit 0 ;;
    esac
    ;;
esac
exit 0
EOF
}

mk_nix_failing() { # nix present, every call fails (daemon down / broken install)
  fake nix <<'EOF'
#!/bin/bash
echo "nix $*" >> "$FAKE_STATE/calls.log"
echo "error: opening lock file '/nix/var/nix/daemon-socket/socket': No such file or directory" >&2
exit 1
EOF
}

mk_systemctl() {
  fake systemctl <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  is-active) exit 3 ;;   # inactive (also for nonexistent services)
  stop|kill)
    case "$2" in svc-a|svc-b) exit 0 ;; esac
    exit 5   # nonexistent service - must never be an error for the runner
    ;;
esac
exit 0
EOF
}

mk_brew() { # fake Homebrew/Linuxbrew CLI (formulae wget/ripgrep, cask firefox)
  fake brew <<'EOF'
#!/bin/bash
echo "brew $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "update" ] && [ -f "$FAKE_STATE/brew-update-fail" ]; then
  echo "Error: network unreachable" >&2
  exit 1
fi
case "$1" in
  --version) echo "Homebrew 4.2.21"; exit 0 ;;
  info) exit 0 ;;
  list)
    cask=0; name=""
    for a in "${@:2}"; do
      [ "$a" = "--cask" ] && cask=1
      case "$a" in --*) ;; *) name=$a ;; esac
    done
    if [ $cask -eq 1 ]; then
      if [ -n "$name" ]; then
        case "$name" in firefox) echo "firefox 125.0.1"; exit 0 ;; esac
        exit 1
      fi
      echo "firefox 125.0.1"; exit 0
    fi
    if [ -n "$name" ]; then
      case "$name" in
        wget) echo "wget 1.21.4"; exit 0 ;;
        ripgrep) echo "ripgrep 14.1.0"; exit 0 ;;
      esac
      exit 1
    fi
    printf 'wget 1.21.4\nripgrep 14.1.0\n'; exit 0 ;;
  outdated)
    name=""
    for a in "${@:2}"; do case "$a" in --*) ;; *) name=$a ;; esac; done
    if [ -n "$name" ]; then
      [ "$name" = "wget" ] && echo "wget (1.21.4 -> 1.21.5)"
      exit 0
    fi
    echo "wget (1.21.4 -> 1.21.5)"; exit 0 ;;
  install)
    case " $* " in *' --cask '*) echo "installed cask ${!#}"; exit 0 ;; esac
    echo "installed ${!#}"; exit 0 ;;
  upgrade)
    case " $* " in *' --greedy '*) echo "upgrading outdated packages"; exit 0 ;; esac
    echo "upgrading ${!#}"; exit 0 ;;
  uninstall)
    case " $* " in *' --cask '*) echo "uninstalled cask ${!#}"; exit 0 ;; esac
    echo "uninstalled ${!#}"; exit 0 ;;
  reinstall)
    case " $* " in *' --cask '*) echo "reinstalled cask ${!#}"; exit 0 ;; esac
    echo "reinstalled ${!#}"; exit 0 ;;
  update) echo "Updated Homebrew"; exit 0 ;;
esac
exit 0
EOF
}

mk_flatpak_hint() { # flatpak variant that also has 'firefox' (id shared with apt)
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Flatpak 1.14.7"; exit 0 ;;
  list) printf 'firefox\tFirefox (Flatpak)\t125.0.1\tflathub\n'; exit 0 ;;
  # remote-info: the AVAILABILITY probe (flatpak info only knows installed apps)
  remote-info)
    case "$3" in firefox) echo "Version: 125.0.1"; exit 0 ;; esac
    echo "error: app not found in flathub" >&2
    exit 1 ;;
  info) exit 0 ;;
  uninstall) echo "uninstalled ${!#}"; exit 0 ;;
esac
exit 0
EOF
}

mk_flatpak_user() { # org.gnome.Calculator is a USER install: --system ops fail
  fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Flatpak 1.14.7"; exit 0 ;;
  list) printf 'org.gnome.Calculator\tCalculator\t46.0\tflathub\n'; exit 0 ;;
  # remote-info: the AVAILABILITY probe (flatpak info only knows installed apps)
  remote-info)
    case "$3" in org.gnome.Calculator) echo "Version: 46.0"; exit 0 ;; esac
    echo "error: app not found in flathub" >&2
    exit 1 ;;
  info) exit 0 ;;
  uninstall)
    case " $* " in
      *' --user '*) echo "uninstalled ${!#}"; exit 0 ;;
    esac
    echo "error: ${!#} is not installed system-wide" >&2
    exit 1 ;;
  install)
    case " $* " in
      *' --user '*) echo "installed ${!#}"; exit 0 ;;
    esac
    echo "error: ${!#} is a user installation" >&2
    exit 1 ;;
esac
exit 0
EOF
}

mk_brew_uninstall_caskretry() { # uninstall/reinstall fail with 'No available formula'
  fake brew <<'EOF'
#!/bin/bash
echo "brew $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Homebrew 4.2.21"; exit 0 ;;
  info) exit 0 ;;
  list)
    cask=0; name=""
    for a in "${@:2}"; do
      [ "$a" = "--cask" ] && cask=1
      case "$a" in --*) ;; *) name=$a ;; esac
    done
    if [ $cask -eq 1 ]; then exit 1; fi
    case "$name" in
      slack) echo "slack 1.0"; exit 0 ;;
    esac
    exit 1 ;;
  outdated) exit 0 ;;
  uninstall)
    case " $* " in
      *' --cask '*) echo "uninstalled cask ${!#}"; exit 0 ;;
    esac
    echo "Error: No available formula with the name 'slack'." >&2
    exit 1 ;;
  reinstall)
    case " $* " in
      *' --cask '*) echo "reinstalled cask ${!#}"; exit 0 ;;
    esac
    echo "Error: No available formula with the name 'slack'." >&2
    exit 1 ;;
esac
exit 0
EOF
}

mk_brew_caskretry() { # formula install fails with 'No available formula'
  fake brew <<'EOF'
#!/bin/bash
echo "brew $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Homebrew 4.2.21"; exit 0 ;;
  info) exit 0 ;;
  list)
    name=""
    for a in "${@:2}"; do case "$a" in --*) ;; *) name=$a ;; esac; done
    [ -z "$name" ] && exit 0
    exit 1 ;;
  outdated) exit 0 ;;
  install)
    case " $* " in
      *' --cask '*) echo "Installing Cask visual-studio-code"; exit 0 ;;
    esac
    echo "Error: No available formula with the name 'visual-studio-code'." >&2
    exit 1 ;;
esac
exit 0
EOF
}

mk_brew_taps() { # brew info --json=v2 --installed exposes formula taps
  fake brew <<'EOF'
#!/bin/bash
echo "brew $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Homebrew 4.2.21"; exit 0 ;;
  info)
    if [ "$2" = "--json=v2" ]; then
      printf '{"formulae":[{"name":["wget"],"tap":"homebrew/core"},{"name":["forge","custom-forge"],"tap":"someuser/sometap"}],"casks":[{"token":"firefox","tap":"homebrew/cask"}]}\n'
      exit 0
    fi
    exit 0 ;;
  list)
    cask=0
    for a in "${@:2}"; do [ "$a" = "--cask" ] && cask=1; done
    if [ $cask -eq 1 ]; then echo "firefox 125.0.1"; exit 0; fi
    printf 'wget 1.21.4\nforge 0.9.0\n'; exit 0 ;;
  outdated) echo "wget (1.21.4 -> 1.21.5)"; exit 0 ;;
  install) echo "installed ${!#}"; exit 0 ;;
  upgrade) echo "upgrading ${!#}"; exit 0 ;;
  update) echo "Updated Homebrew"; exit 0 ;;
esac
exit 0
EOF
}

mk_runuser() { # fake runuser: records the delegation and execs the command
  fake runuser <<'EOF'
#!/bin/bash
echo "runuser $*" >> "$FAKE_STATE/calls.log"
# runuser -u <user> -- <cmd> <args...>: fake delegation - run the command
if [ "$1" = "-u" ]; then
  shift 2
  [ "${1:-}" = "--" ] && shift
fi
exec "$@"
EOF
}

mk_root_id() { # emulate EUID 0 for the brew root-delegation checks
  fake id <<'EOF'
#!/bin/bash
# every id call reports uid 0 (root emulation)
echo 0
EOF
}

mk_stat_owner() { # stat -c %U: the owner of every file is 'brewowner'
  fake stat <<'EOF'
#!/bin/bash
echo brewowner
EOF
}

# -------------------------------------------------------------------- checks

echo '== 0. script syntax =='
if bash -n "$COLLECTOR"; then ok 'collector.sh passes bash -n'; else bad 'collector.sh bash -n'; fi
if bash -n "$RUNNER"; then ok 'runner.sh passes bash -n'; else bad 'runner.sh bash -n'; fi
if bash -n "$0"; then ok 'test script passes bash -n'; else bad 'test script bash -n'; fi

echo '== 1. no managers: explicit state for every supported manager =='
new_sandbox c1
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if [ ! -s "$ERRF" ]; then ok 'collector writes nothing to stderr'; else bad 'collector wrote to stderr'; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert 'len(rows) == 9' 'nine supported-manager state rows (Linux providers)'
pyassert "all(r['id'] == '' for r in rows)" 'all no-manager rows are state-only'
pyassert "{r['manager'] for r in rows} == {'apt','apk','dnf','pacman','pkg','flatpak','snap','nix','brew'}" 'every supported manager is represented'
pyassert "all(r['manager_available'] is False for r in rows)" 'undetected managers are explicitly unavailable'
pyassert "rows[0]['id'] == '' and rows[0]['name'] == '' and rows[0]['version'] == '' and rows[0]['available_version'] == ''" 'state-only row has empty id/name/version/available_version'
pyassert "rows[0]['pm_available'] is False and rows[0]['is_upgradable'] is False" 'state-only row: pm_available=false, is_upgradable=false'
pyassert "sorted(rows[0].keys()) == sorted(['id','name','version','available_version','is_upgradable','source','manager','scope','pm_available','pm_version','error','manager_available','manager_version','manager_error'])" 'row has exactly the 14 schema keys'

echo '== 2. fake apt: rows, upgradable version, held package =='
new_sandbox c2
apt_set
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "len([r for r in rows if r['id']]) == 4" 'four dpkg package rows reported'
pyassert "all(r['manager'] == 'apt' and r['source'] == 'repo' and r['scope'] == 'machine' for r in rows if r['id'])" 'all apt package rows have manager=apt source=repo'
pyassert "any(r['id'] == '' and r['manager'] == 'apt' and r['manager_available'] is True for r in rows) or any(r['id'] and r['manager'] == 'apt' and r['manager_available'] is True for r in rows)" 'apt manager state is carried by its rows'
pyassert "any(r['id'] == '' and r['manager'] == 'dnf' and r['manager_available'] is False for r in rows)" 'absent dnf has an explicit unavailable state'
pyassert "len([r for r in rows if r['id'] == 'firefox']) == 1 and [r for r in rows if r['id'] == 'firefox'][0]['available_version'] == '126.0.1' and [r for r in rows if r['id'] == 'firefox'][0]['is_upgradable'] is True" 'firefox row: upgradable with available_version 126.0.1'
pyassert "len([r for r in rows if r['id'] == 'heldpkg']) == 1 and [r for r in rows if r['id'] == 'heldpkg'][0]['is_upgradable'] is False and [r for r in rows if r['id'] == 'heldpkg'][0]['available_version'] == ''" 'held package NOT upgradable'
pyassert "rows[0]['pm_available'] is True and rows[0]['pm_version'] == '2.7.14'" 'pm_available=true, pm_version from primary manager (apt)'
pyassert "list(rows[0].keys()) == ['id','name','version','available_version','is_upgradable','source','manager','scope','pm_available','pm_version','error','manager_available','manager_version','manager_error']" 'row keys in exact schema order'

echo '== 2b. fake apt: true origin for the upgradable set only =='
new_sandbox c2b
mk_dpkg; mk_dpkg_query; mk_apt_pending_origin; mk_apt_mark; mk_apt_get; mk_apt_cache_origin
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "any(r['id'] == '7zip' and r['source'] == 'trixie/main' and r['is_upgradable'] is True and r['available_version'] == '24.09' for r in rows)" 'upgradable 7zip row carries the main-repo origin (trixie/main)'
pyassert "any(r['id'] == 'firefox' and r['source'] == 'trixie-security/updates' and r['is_upgradable'] is True for r in rows)" 'upgradable firefox row carries the security-repo origin'
pyassert "any(r['id'] == 'bash' and r['source'] == 'repo' for r in rows)" 'non-upgradable row keeps the generic source=repo'
pyassert "any(r['id'] == 'heldpkg' and r['source'] == 'repo' and r['is_upgradable'] is False for r in rows)" 'held package keeps source=repo (never upgradable)'
if [ "$(calls apt-cache)" -eq 1 ]; then ok 'one batched apt-cache policy call for the upgradable set'; else bad "apt-cache policy called $(calls apt-cache) times"; fi
if ! called 'apt-cache policy bash'; then ok 'apt-cache policy NOT called for non-upgradable packages'; else bad 'apt-cache policy called for a non-upgradable package'; fi

echo '== 3. pacman + flatpak + snap together =='
new_sandbox c3
mk_pacman_basic; mk_checkupdates; mk_flatpak; mk_snap
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "any(r['id'] == 'firefox' and r['manager'] == 'pacman' and r['source'] == 'extra' and r['is_upgradable'] is True and r['available_version'] == '126.0-1' for r in rows)" 'pacman row with manager=pacman source=extra (real repo) and new version'
pyassert "any(r['id'] == 'linux' and r['manager'] == 'pacman' and r['source'] == 'core' for r in rows)" 'pacman row from the core repo shows source=core'
pyassert "any(r['id'] == 'cachyos-settings' and r['manager'] == 'pacman' and r['source'] == 'cachyos' for r in rows)" 'pacman row from a CUSTOM repo shows the real repo name (cachyos)'
pyassert "any(r['id'] == 'org.mozilla.firefox' and r['manager'] == 'flatpak' and r['source'] == 'flathub' and r['scope'] == 'machine' and r['is_upgradable'] is True for r in rows)" 'flatpak system row with source=flathub, upgradable'
pyassert "sum(1 for r in rows if r['id'] == 'org.mozilla.firefox') == 1" 'duplicate user-install flatpak skipped (one row)'
pyassert "any(r['id'] == 'org.gnome.Calculator' and r['manager'] == 'flatpak' and r['scope'] == 'user' for r in rows)" 'flatpak user install tagged scope=user'
pyassert "any(r['id'] == 'firefox' and r['manager'] == 'snap' and r['source'] == 'snap' and r['available_version'] == '126.0' and r['is_upgradable'] is True for r in rows)" 'snap row with manager=snap source=snap and new version'
pyassert "not any(r['id'] in ('snapd', 'bare') for r in rows)" 'only exact snapd/bare infrastructure snaps skipped'
pyassert "any(r['id'] == 'core20' and r['manager'] == 'snap' for r in rows) and any(r['id'] == 'gnome-42-2208' and r['manager'] == 'snap' for r in rows)" 'core20 and gnome user/base snaps are retained'
pyassert "rows[0]['pm_available'] is True and rows[0]['pm_version'] == '6.1.0'" 'pm_version from pacman (highest priority present)'
pyassert "not any(r['manager'] == 'apt' and r['id'] for r in rows)" 'no apt PACKAGE rows without apt'
pyassert "any(r['manager'] == 'apt' and r['id'] == '' and r['manager_available'] is False for r in rows)" 'absent apt has explicit state-only unavailable row'

echo '== 4. pacman AUR pending (yay + OCS_PKGMGR_BUILD_USER) =='
new_sandbox c4
mk_pacman_aur; mk_checkupdates; mk_yay
BUILD_USER=builder
run_collector
BUILD_USER=""
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'yay-thing' and r['source'] == 'aur' and r['is_upgradable'] is True and r['available_version'] == '1.1' for r in rows)" 'AUR row with source=aur and pending version'
if called 'yay -Qua'; then ok 'yay -Qua invoked for AUR detection'; else bad 'yay -Qua invoked for AUR detection'; fi
new_sandbox c4b
mk_pacman_aur; mk_checkupdates; mk_yay
run_collector
pyassert "any(r['id'] == 'yay-thing' and r['source'] == 'aur' and r['is_upgradable'] is False for r in rows)" 'without build user: AUR package not upgradable'
pyassert "rows[0]['error'] == ''" 'no error when OCS_PKGMGR_BUILD_USER is unset'
if ! called 'yay'; then ok 'yay NOT invoked without OCS_PKGMGR_BUILD_USER'; else bad 'yay NOT invoked without OCS_PKGMGR_BUILD_USER'; fi
new_sandbox c4c
mk_pacman_aur; mk_checkupdates
run_collector
pyassert "any(r['id'] == 'yay-thing' and r['source'] == 'local' for r in rows)" 'foreign package without yay shows source=local'
pyassert "any(r['id'] == 'cachyos-settings' and r['source'] == 'cachyos' for r in rows)" 'repo packages still show the real repo name without yay'
pyassert "rows[0]['error'] == ''" 'no error on the foreign-without-yay scan'

echo '== 4d. pacman: expac preferred over pacman -Sl =='
new_sandbox c4d
mk_pacman_aur; mk_checkupdates; mk_expac
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'firefox' and r['manager'] == 'pacman' and r['source'] == 'extra' for r in rows)" 'repo names come from expac (firefox -> extra)'
pyassert "any(r['id'] == 'cachyos-settings' and r['source'] == 'cachyos' for r in rows)" 'custom repo name from expac (cachyos-settings -> cachyos)'
if called 'expac -S'; then ok 'expac -S invoked once for the repo map'; else bad 'expac -S invoked for the repo map'; fi
if ! called 'pacman -Sl'; then ok 'pacman -Sl NOT called when expac is available'; else bad 'pacman -Sl called despite expac'; fi

echo '== 5. cache: identical output, no re-scan =='
new_sandbox c5
apt_set
run_collector
OUT1="$OUT"
if [ $RC -eq 0 ]; then ok 'first scan exits 0'; else bad "first scan exit $RC"; fi
if [ "$(calls dpkg-query)" -eq 1 ]; then ok 'first scan invoked dpkg-query once'; else bad "first scan dpkg-query call count $(calls dpkg-query)"; fi
if [ -f "$CACHE/last-scan.json" ]; then ok 'scan cached to last-scan.json'; else bad 'scan cached to last-scan.json'; fi
run_collector
if [ "$OUT" = "$OUT1" ]; then ok 'second run returns identical output'; else bad 'second run returns identical output'; fi
if [ "$(calls dpkg-query)" -eq 1 ]; then ok 'cache hit: dpkg-query NOT invoked again'; else bad "cache hit: dpkg-query called $(calls dpkg-query) times"; fi

echo '== 6. runner Install with fake apt =='
new_sandbox c6
apt_set
run_runner -Mode Install -PackageId 7zip
if [ $RC -eq 0 ]; then ok 'Install exits 0'; else bad "Install exit $RC"; fi
if contains 'SUCCESS'; then ok 'Install prints SUCCESS'; else bad "Install output: $OUT"; fi
if called 'apt-get -y install 7zip'; then ok 'apt-get called with -y install <id>'; else bad 'apt-get called with -y install <id>'; fi
if [ ! -s "$ERRF" ]; then ok 'runner writes nothing to stdout but the summary'; else bad 'unexpected runner output'; fi

echo '== 7. runner UpgradeAll with no pending updates =='
new_sandbox c7
mk_dpkg; mk_dpkg_query; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache
run_runner -Mode UpgradeAll
if [ $RC -eq 0 ]; then ok 'UpgradeAll exits 0'; else bad "UpgradeAll exit $RC"; fi
if [ "$OUT" = "ALREADY-UP-TO-DATE" ]; then ok 'prints ALREADY-UP-TO-DATE'; else bad "UpgradeAll output: $OUT"; fi
if ! called 'dist-upgrade'; then ok 'no upgrade performed'; else bad 'dist-upgrade performed despite no pending updates'; fi

echo '== 8. runner with unknown package id =='
new_sandbox c8
apt_set
run_runner -Mode Install -PackageId no-such-package
if [ $RC -eq 1 ]; then ok 'unknown package exits 1'; else bad "unknown package exit $RC"; fi
if contains 'FAILURE exit=1'; then ok 'prints FAILURE exit=1'; else bad "unknown package output: $OUT"; fi

echo '== 9. runner with no managers at all =='
new_sandbox c9
run_runner -Mode UpgradeAll
if [ $RC -eq 2 ]; then ok 'no managers exits 2'; else bad "no managers exit $RC"; fi
if contains 'FAILURE exit=2'; then ok 'prints FAILURE exit=2'; else bad "no managers output: $OUT"; fi

echo '== 10. timeout kills a hung refresh =='
new_sandbox c10
mk_snap
T0=$(date +%s)
run_runner -Mode UpgradeAll -Manager snap -TimeoutSeconds 2
T1=$(date +%s)
if [ $RC -eq 1 ]; then ok 'hung refresh exits 1'; else bad "hung refresh exit $RC"; fi
if contains 'FAILURE exit=124'; then ok 'prints FAILURE exit=124 (timeout)'; else bad "hung refresh output: $OUT"; fi
if [ $((T1 - T0)) -le 5 ]; then ok "finished within 5s wall clock (took $((T1 - T0))s)"; else bad "timeout not enforced, took $((T1 - T0))s"; fi

echo '== 11. runner -StopServices (nonexistent service never an error) =='
new_sandbox c11
apt_set
mk_systemctl
run_runner -Mode Install -PackageId 7zip -StopServices svc-a,does-not-exist
if [ $RC -eq 0 ]; then ok 'Install with StopServices exits 0'; else bad "Install with StopServices exit $RC"; fi
if contains 'SUCCESS'; then ok 'prints SUCCESS despite nonexistent service'; else bad "StopServices output: $OUT"; fi
if called 'systemctl stop svc-a' && called 'systemctl stop does-not-exist' && called 'systemctl kill svc-a'; then
  ok 'both services stopped+killed'
else
  bad 'both services stopped+killed'
fi

echo '== 12. dnf + pkg rows (GA providers) =='
new_sandbox c12
mk_rpm; mk_dnf; mk_pkg
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'firefox' and r['manager'] == 'dnf' and r['source'] == 'updates' and r['available_version'] == '127.0-1.fc40' and r['is_upgradable'] is True for r in rows)" 'dnf row with real repoid (updates) and pending version'
pyassert "any(r['id'] == 'coolapp' and r['manager'] == 'dnf' and r['source'] == 'copr:copr.fedorainfracloud.org:me:myrepo' for r in rows)" 'dnf row from a copr repo shows the copr repo id'
pyassert "any(r['id'] == 'orphan' and r['manager'] == 'dnf' and r['source'] == 'repo' for r in rows)" 'dnf row with (none) FROM_REPO degrades to source=repo'
pyassert "any(r['id'] == 'pkgapp' and r['manager'] == 'pkg' and r['source'] == 'www/pkgapp' and r['available_version'] == '1.1' and r['is_upgradable'] is True for r in rows)" 'pkg row with ports origin (www/pkgapp) and pending version'
pyassert "rows[0]['pm_version'] == '4.18.1'" 'pm_version from dnf (beats pkg)'

echo '== 13. runner AUR install via yay =='
new_sandbox c13
mk_pacman_aur; mk_checkupdates; mk_yay
BUILD_USER=builder
run_runner -Mode Install -PackageId yay-thing
BUILD_USER=""
if [ $RC -eq 0 ]; then ok 'AUR install exits 0'; else bad "AUR install exit $RC"; fi
if contains 'SUCCESS'; then ok 'prints SUCCESS'; else bad "AUR install output: $OUT"; fi
if called 'yay -S --noconfirm --needed yay-thing'; then ok 'install retried via yay'; else bad 'install retried via yay'; fi
new_sandbox c13b
mk_pacman_aur; mk_checkupdates
run_runner -Mode Install -PackageId yay-thing
if [ $RC -eq 1 ]; then ok 'AUR install without build user exits 1'; else bad "AUR install without build user exit $RC"; fi
if contains 'FAILURE'; then ok 'prints FAILURE'; else bad "AUR without build user output: $OUT"; fi

echo '== 14. manual JSON escaping without python3 =='
new_sandbox c14
mk_flatpak_weird
rm -f "$BIN/python3"
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0 without python3'; else bad "collector exit $RC without python3"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON (manual escaping)'; else bad 'output is single-line JSON (manual escaping)'; fi
pyassert "any(r['id'] == 'org.example.Weird' and r['name'] == 'Weird \"Quotes\" App' for r in rows)" 'quoted app name round-trips through manual escaping'

echo '== 15. runner idempotency and log retention =='
new_sandbox c15
apt_set
run_runner -Mode Upgrade -PackageId bash
if [ $RC -eq 0 ]; then ok 'Upgrade of satisfied package exits 0'; else bad "Upgrade of satisfied package exit $RC"; fi
if [ "$OUT" = "ALREADY-SATISFIED: bash" ]; then ok 'prints ALREADY-SATISFIED: bash'; else bad "idempotent upgrade output: $OUT"; fi
if ! called 'apt-get install -y --only-upgrade bash'; then ok 'no apt-get upgrade performed'; else bad 'apt-get upgrade performed on satisfied package'; fi
touch "$LOGS/pkgmgr-action-20200101-000000.log"
touch -d '40 days ago' "$LOGS/pkgmgr-action-20200101-000000.log"
run_runner -Mode Install -PackageId 7zip
if [ ! -e "$LOGS/pkgmgr-action-20200101-000000.log" ]; then ok 'old action log purged'; else bad 'old action log purged'; fi
if ls "$LOGS"/pkgmgr-action-*.log >/dev/null 2>&1; then ok 'fresh action log written'; else bad 'fresh action log written'; fi

echo '== 16. fake brew: formulae + casks rows =='
new_sandbox c16
mk_brew
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "len([r for r in rows if r['id']]) == 3 and all(r['manager'] == 'brew' and r['scope'] == 'machine' for r in rows if r['id'])" 'all brew package rows have manager=brew scope=machine'
pyassert "any(r['id'] == 'wget' and r['name'] == 'wget' and r['source'] == 'homebrew' and r['version'] == '1.21.4' and r['available_version'] == '1.21.5' and r['is_upgradable'] is True for r in rows)" 'brew formula row with pending version'
pyassert "any(r['id'] == 'ripgrep' and r['source'] == 'homebrew' and r['is_upgradable'] is False and r['available_version'] == '' for r in rows)" 'up-to-date formula NOT marked upgradable'
pyassert "any(r['id'] == 'firefox' and r['source'] == 'cask' and r['version'] == '125.0.1' and r['is_upgradable'] is False for r in rows)" 'cask row with source=cask'
pyassert "rows[0]['pm_available'] is True and rows[0]['pm_version'] == 'Homebrew 4.2.21'" 'pm_available=true, pm_version = first line of brew --version'
pyassert "rows[0]['error'] == ''" 'no error on a healthy brew machine'

echo '== 16b. fake brew: formula taps as source (homebrew/core, custom tap) =='
new_sandbox c16b
mk_brew_taps
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "any(r['id'] == 'wget' and r['manager'] == 'brew' and r['source'] == 'homebrew/core' for r in rows)" 'formula from homebrew/core carries the tap as source'
pyassert "any(r['id'] == 'forge' and r['manager'] == 'brew' and r['source'] == 'someuser/sometap' for r in rows)" 'formula from a CUSTOM tap carries the tap as source'
pyassert "any(r['id'] == 'firefox' and r['manager'] == 'brew' and r['source'] == 'cask' for r in rows)" 'cask keeps source=cask even though its tap is known'
if called 'brew info --json=v2 --installed'; then ok 'ONE brew info --json=v2 --installed call collects the taps'; else bad 'brew info --json=v2 --installed invoked'; fi
if [ "$(calls brew)" -eq 5 ]; then ok 'tap lookup adds exactly one brew call to the scan'; else bad "brew call count $(calls brew) (expected 5)"; fi

echo '== 17. brew as root: delegation via OCS_PKGMGR_BREW_USER =='
new_sandbox c17
mk_brew; mk_runuser; mk_root_id
BREW_USER=brewuser
run_collector
BREW_USER=""
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'wget' and r['manager'] == 'brew' and r['is_upgradable'] is True for r in rows)" 'brew rows collected through the delegated user'
if called 'runuser -u brewuser --'; then ok 'brew delegated via runuser -u brewuser --'; else bad 'brew delegated via runuser -u brewuser --'; fi
if called 'brew list --cask --versions'; then ok 'cask listing ran (as the resolved user)'; else bad 'cask listing ran (as the resolved user)'; fi

echo '== 18. brew as root: user resolved from the brew binary owner =='
new_sandbox c18
mk_brew; mk_runuser; mk_root_id; mk_stat_owner
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'wget' and r['manager'] == 'brew' for r in rows)" 'brew rows collected without OCS_PKGMGR_BREW_USER'
if called 'runuser -u brewowner --'; then ok 'owner from stat -c %U used as the brew user'; else bad 'owner from stat -c %U used as the brew user'; fi

echo '== 19. brew as root without a usable user: state-only row =='
new_sandbox c19
mk_brew; mk_root_id
run_collector
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "len(rows) == 1 and rows[0]['id'] == '' and rows[0]['pm_available'] is False and rows[0]['is_upgradable'] is False" 'single state-only row with pm_available=false'
pyassert "'OCS_PKGMGR_BREW_USER' in rows[0]['error']" 'error mentions OCS_PKGMGR_BREW_USER'
if ! called 'brew list'; then ok 'no brew invocation without a usable user'; else bad 'brew invoked without a usable user'; fi

echo '== 20. runner brew install with cask retry =='
new_sandbox c20
mk_brew_caskretry
run_runner -Mode Install -PackageId visual-studio-code -Manager brew
if [ $RC -eq 0 ]; then ok 'cask install exits 0'; else bad "cask install exit $RC"; fi
if contains 'SUCCESS'; then ok 'prints SUCCESS'; else bad "cask install output: $OUT"; fi
if called 'brew install visual-studio-code'; then ok 'formula install attempted first'; else bad 'formula install attempted first'; fi
if called 'brew install --cask visual-studio-code'; then ok 'install retried with --cask'; else bad 'install retried with --cask'; fi

echo '== 21. runner brew UpgradeAll: update non-fatal, upgrade --greedy =='
new_sandbox c21
mk_brew
touch "$STATE/brew-update-fail"
run_runner -Mode UpgradeAll -Manager brew
if [ $RC -eq 0 ]; then ok 'UpgradeAll exits 0 (failing brew update is non-fatal)'; else bad "UpgradeAll exit $RC"; fi
if contains 'SUCCESS'; then ok 'prints SUCCESS'; else bad "UpgradeAll output: $OUT"; fi
if called 'brew update'; then ok 'brew update ran'; else bad 'brew update ran'; fi
if called 'brew upgrade --greedy'; then ok 'brew upgrade --greedy ran'; else bad 'brew upgrade --greedy ran'; fi
new_sandbox c21b
mk_brew
run_runner -Mode UpgradeAll
if [ $RC -eq 0 ]; then ok 'UpgradeAll auto-detects brew (brew-only machine)'; else bad "auto UpgradeAll exit $RC"; fi
if contains 'SUCCESS: brew UpgradeAll completed'; then ok 'prints SUCCESS: brew UpgradeAll completed'; else bad "auto UpgradeAll output: $OUT"; fi

echo '== 22. runner brew idempotency =='
new_sandbox c22
mk_brew
run_runner -Mode Install -PackageId ripgrep -Manager brew
if [ $RC -eq 0 ]; then ok 'already-installed install exits 0'; else bad "idempotent install exit $RC"; fi
if [ "$OUT" = 'ALREADY-SATISFIED: ripgrep' ]; then ok 'prints ALREADY-SATISFIED: ripgrep'; else bad "idempotent install output: $OUT"; fi
if grep -q 'already installed at >= available version' "$LOGS"/pkgmgr-action-*.log 2>/dev/null; then
  ok 'log notes the idempotent skip'
else
  bad 'log notes the idempotent skip'
fi
if ! called 'brew install ripgrep'; then ok 'no brew install performed'; else bad 'brew install performed on installed package'; fi
run_runner -Mode Upgrade -PackageId ripgrep -Manager brew
if [ $RC -eq 0 ]; then ok 'already-up-to-date upgrade exits 0'; else bad "idempotent upgrade exit $RC"; fi
if [ "$OUT" = 'ALREADY-SATISFIED: ripgrep' ]; then ok 'up-to-date upgrade prints ALREADY-SATISFIED'; else bad "idempotent upgrade output: $OUT"; fi
if ! called 'brew upgrade'; then ok 'no brew upgrade performed'; else bad 'brew upgrade performed on up-to-date package'; fi
run_runner -Mode Upgrade -PackageId wget -Manager brew
if [ $RC -eq 0 ]; then ok 'outdated upgrade exits 0'; else bad "outdated upgrade exit $RC"; fi
if contains 'SUCCESS'; then ok 'prints SUCCESS'; else bad "outdated upgrade output: $OUT"; fi
if called 'brew upgrade wget'; then ok 'brew upgrade <id> performed'; else bad 'brew upgrade <id> performed'; fi

echo '== 23. runner brew as root: delegation via runuser =='
new_sandbox c23
mk_brew; mk_runuser; mk_root_id
BREW_USER=brewuser
run_runner -Mode Upgrade -PackageId wget -Manager brew
BREW_USER=""
if [ $RC -eq 0 ]; then ok 'brew upgrade as root exits 0 (delegated)'; else bad "delegated upgrade exit $RC"; fi
if contains 'SUCCESS'; then ok 'prints SUCCESS'; else bad "delegated upgrade output: $OUT"; fi
if called 'runuser -u brewuser --'; then ok 'brew delegated via runuser -u brewuser --'; else bad 'brew delegated via runuser -u brewuser --'; fi
if called 'brew upgrade wget'; then ok 'upgrade ran through the delegated user'; else bad 'upgrade ran through the delegated user'; fi

echo '== 24. runner brew as root without a usable user exits 2 =='
new_sandbox c24
mk_brew; mk_root_id
run_runner -Mode UpgradeAll -Manager brew
if [ $RC -eq 2 ]; then ok 'root without usable brew user exits 2'; else bad "root without usable user exit $RC"; fi
if contains 'FAILURE exit=2'; then ok 'prints FAILURE exit=2'; else bad "root without usable user output: $OUT"; fi
if contains 'OCS_PKGMGR_BREW_USER'; then ok 'summary/log mentions OCS_PKGMGR_BREW_USER'; else bad 'summary/log mentions OCS_PKGMGR_BREW_USER'; fi
new_sandbox c24b
mk_brew; mk_root_id
run_runner -Mode UpgradeAll
if [ $RC -eq 2 ]; then ok 'auto-detected brew-only machine without user exits 2'; else bad "auto brew-only exit $RC"; fi

echo '== 25. brew --no-cache still honored =='
new_sandbox c25
mk_brew
run_collector
OUT1="$OUT"
if [ "$(calls brew)" -eq 5 ]; then ok 'first scan invoked brew 5 times'; else bad "first scan brew calls: $(calls brew)"; fi
run_collector
if [ "$OUT" = "$OUT1" ]; then ok 'cached scan returns identical output'; else bad 'cached scan output differs'; fi
if [ "$(calls brew)" -eq 5 ]; then ok 'cache hit: brew NOT invoked again'; else bad "cache hit: brew called $(calls brew) times"; fi
run_collector --no-cache
if [ "$(calls brew)" -eq 10 ]; then ok '--no-cache forces a fresh scan'; else bad "--no-cache: brew called $(calls brew) times"; fi
if [ "$OUT" = "$OUT1" ]; then ok 'fresh scan output matches'; else bad 'fresh scan output differs'; fi

echo '== 26. runner Uninstall with fake apt =='
new_sandbox c26
apt_set
run_runner -Mode Uninstall -PackageId 7zip
if [ $RC -eq 0 ]; then ok 'Uninstall exits 0'; else bad "Uninstall exit $RC"; fi
if contains 'SUCCESS'; then ok 'Uninstall prints SUCCESS'; else bad "Uninstall output: $OUT"; fi
if called 'apt-get remove -y 7zip'; then ok 'apt-get called with remove -y <id>'; else bad 'apt-get called with remove -y <id>'; fi
if ! called 'apt-get purge'; then ok 'apt-get remove does NOT purge'; else bad 'apt-get purge performed'; fi
if [ ! -s "$ERRF" ]; then ok 'runner writes nothing to stdout but the summary'; else bad 'unexpected runner output'; fi

echo '== 27. runner Uninstall of an absent package =='
new_sandbox c27
apt_set
run_runner -Mode Uninstall -PackageId no-such-package
if [ $RC -eq 0 ]; then ok 'Uninstall of absent package exits 0'; else bad "absent Uninstall exit $RC"; fi
if [ "$OUT" = "ALREADY-ABSENT: no-such-package" ]; then ok 'prints ALREADY-ABSENT: no-such-package'; else bad "absent Uninstall output: $OUT"; fi
if ! called 'apt-get remove'; then ok 'no apt-get remove performed'; else bad 'apt-get remove performed on absent package'; fi
if grep -q 'not installed - nothing to remove' "$LOGS"/pkgmgr-action-*.log 2>/dev/null; then
  ok 'log notes the idempotent uninstall skip'
else
  bad 'log notes the idempotent uninstall skip'
fi

echo '== 28. runner Reinstall with fake apt =='
new_sandbox c28
apt_set
run_runner -Mode Reinstall -PackageId 7zip
if [ $RC -eq 0 ]; then ok 'Reinstall exits 0'; else bad "Reinstall exit $RC"; fi
if contains 'SUCCESS'; then ok 'Reinstall prints SUCCESS'; else bad "Reinstall output: $OUT"; fi
if called 'apt-get install -y --reinstall 7zip'; then ok 'apt-get called with install -y --reinstall <id>'; else bad 'apt-get called with install -y --reinstall <id>'; fi
run_runner -Mode Reinstall -PackageId newpkg
if [ $RC -eq 0 ]; then ok 'Reinstall of absent package exits 0'; else bad "absent Reinstall exit $RC"; fi
if contains 'SUCCESS'; then ok 'absent Reinstall prints SUCCESS'; else bad "absent Reinstall output: $OUT"; fi
if called 'apt-get -y install newpkg'; then ok 'Reinstall of absent package runs a plain install'; else bad 'Reinstall of absent package runs a plain install'; fi
if ! called 'apt-get install -y --reinstall newpkg'; then ok 'no --reinstall flag on the fresh install'; else bad '--reinstall used on a fresh install'; fi

echo '== 29. runner Uninstall/Reinstall: pacman, dnf, snap, pkg =='
new_sandbox c29a
mk_pacman_basic
run_runner -Mode Uninstall -PackageId firefox
if [ $RC -eq 0 ]; then ok 'pacman Uninstall exits 0'; else bad "pacman Uninstall exit $RC"; fi
if called 'pacman -R --noconfirm firefox'; then ok 'pacman called with -R --noconfirm <id>'; else bad 'pacman called with -R --noconfirm <id>'; fi
if ! called 'pacman -Rns'; then ok 'pacman uninstall keeps dependencies (no -Rns)'; else bad 'pacman -Rns used'; fi
new_sandbox c29b
mk_pacman_aur; mk_checkupdates; mk_yay
BUILD_USER=builder
run_runner -Mode Reinstall -PackageId yay-thing
BUILD_USER=""
if [ $RC -eq 0 ]; then ok 'AUR Reinstall exits 0'; else bad "AUR Reinstall exit $RC"; fi
if called 'yay -S --noconfirm --needed yay-thing'; then ok 'AUR Reinstall retried via yay'; else bad 'AUR Reinstall retried via yay'; fi
new_sandbox c29c
mk_rpm; mk_dnf
run_runner -Mode Uninstall -PackageId firefox
if [ $RC -eq 0 ]; then ok 'dnf Uninstall exits 0'; else bad "dnf Uninstall exit $RC"; fi
if called 'dnf -y remove firefox'; then ok 'dnf called with -y remove <id>'; else bad 'dnf called with -y remove <id>'; fi
run_runner -Mode Reinstall -PackageId firefox
if [ $RC -eq 0 ]; then ok 'dnf Reinstall exits 0'; else bad "dnf Reinstall exit $RC"; fi
if called 'dnf -y reinstall firefox'; then ok 'dnf called with -y reinstall <id>'; else bad 'dnf called with -y reinstall <id>'; fi
new_sandbox c29d
mk_snap
run_runner -Mode Uninstall -PackageId firefox
if [ $RC -eq 0 ]; then ok 'snap Uninstall exits 0'; else bad "snap Uninstall exit $RC"; fi
if called 'snap remove firefox'; then ok 'snap called with remove <id>'; else bad 'snap called with remove <id>'; fi
run_runner -Mode Reinstall -PackageId firefox
if [ $RC -eq 0 ]; then ok 'snap Reinstall exits 0'; else bad "snap Reinstall exit $RC"; fi
if called 'snap refresh firefox'; then ok 'snap Reinstall re-deploys via refresh <id>'; else bad 'snap Reinstall re-deploys via refresh <id>'; fi
new_sandbox c29e
mk_pkg
run_runner -Mode Uninstall -PackageId pkgapp
if [ $RC -eq 0 ]; then ok 'pkg Uninstall exits 0'; else bad "pkg Uninstall exit $RC"; fi
if called 'pkg delete -y pkgapp'; then ok 'pkg called with delete -y <id>'; else bad 'pkg called with delete -y <id>'; fi
run_runner -Mode Reinstall -PackageId pkgapp
if [ $RC -eq 0 ]; then ok 'pkg Reinstall exits 0'; else bad "pkg Reinstall exit $RC"; fi
if called 'pkg install -fy pkgapp'; then ok 'pkg called with install -fy <id>'; else bad 'pkg called with install -fy <id>'; fi

echo '== 30. runner flatpak Uninstall/Reinstall (manager hint + user retry) =='
new_sandbox c30
apt_set
mk_flatpak_hint
run_runner -Mode Uninstall -PackageId firefox -Manager flatpak
if [ $RC -eq 0 ]; then ok 'flatpak-hint Uninstall exits 0'; else bad "flatpak-hint Uninstall exit $RC"; fi
if contains 'SUCCESS'; then ok 'flatpak-hint Uninstall prints SUCCESS'; else bad "flatpak-hint Uninstall output: $OUT"; fi
if called 'flatpak uninstall -y --system firefox'; then ok 'flatpak uninstall -y --system <id> called'; else bad 'flatpak uninstall -y --system <id> called'; fi
if ! called 'apt-get remove'; then ok 'manager hint: apt-get remove NOT called'; else bad 'manager hint ignored: apt uninstall attempted'; fi
run_runner -Mode Uninstall -PackageId firefox
if called 'apt-get remove -y firefox'; then ok 'auto-probe (no hint) resolves apt first'; else bad 'auto-probe should resolve apt for firefox'; fi
new_sandbox c30b
mk_flatpak_user
run_runner -Mode Uninstall -PackageId org.gnome.Calculator -Manager flatpak
if [ $RC -eq 0 ]; then ok 'flatpak user-install Uninstall exits 0'; else bad "flatpak user Uninstall exit $RC"; fi
if called 'flatpak uninstall -y --system org.gnome.Calculator' && called 'flatpak uninstall -y --user org.gnome.Calculator'; then
  ok 'system uninstall retried with --user'
else
  bad 'system uninstall not retried with --user'
fi
run_runner -Mode Reinstall -PackageId org.gnome.Calculator -Manager flatpak
if [ $RC -eq 0 ]; then ok 'flatpak user-install Reinstall exits 0'; else bad "flatpak user Reinstall exit $RC"; fi
if called 'flatpak install -y --user --reinstall org.gnome.Calculator'; then ok 'system reinstall retried with --user'; else bad 'system reinstall not retried with --user'; fi
new_sandbox c30c
mk_flatpak
run_runner -Mode Uninstall -PackageId org.mozilla.firefox
if [ $RC -eq 0 ]; then ok 'flatpak Uninstall exits 0'; else bad "flatpak Uninstall exit $RC"; fi
if contains 'SUCCESS'; then ok 'flatpak Uninstall prints SUCCESS'; else bad "flatpak Uninstall output: $OUT"; fi

echo '== 31. runner brew Uninstall/Reinstall =='
new_sandbox c31
mk_brew
run_runner -Mode Uninstall -PackageId wget -Manager brew
if [ $RC -eq 0 ]; then ok 'brew Uninstall exits 0'; else bad "brew Uninstall exit $RC"; fi
if contains 'SUCCESS'; then ok 'brew Uninstall prints SUCCESS'; else bad "brew Uninstall output: $OUT"; fi
if called 'brew uninstall wget'; then ok 'brew uninstall <id> performed'; else bad 'brew uninstall <id> performed'; fi
run_runner -Mode Uninstall -PackageId firefox -Manager brew
if [ $RC -eq 0 ]; then ok 'brew cask Uninstall exits 0'; else bad "brew cask Uninstall exit $RC"; fi
if called 'brew uninstall --cask firefox'; then ok 'installed cask uninstalled with --cask'; else bad 'installed cask uninstalled with --cask'; fi
run_runner -Mode Uninstall -PackageId visual-studio-code -Manager brew
if [ $RC -eq 0 ]; then ok 'brew Uninstall of absent package exits 0'; else bad "brew absent Uninstall exit $RC"; fi
if [ "$OUT" = 'ALREADY-ABSENT: visual-studio-code' ]; then ok 'brew absent Uninstall prints ALREADY-ABSENT'; else bad "brew absent Uninstall output: $OUT"; fi
if ! called 'brew uninstall visual-studio-code'; then ok 'no brew uninstall performed'; else bad 'brew uninstall performed on absent package'; fi
run_runner -Mode Reinstall -PackageId wget -Manager brew
if [ $RC -eq 0 ]; then ok 'brew Reinstall exits 0'; else bad "brew Reinstall exit $RC"; fi
if called 'brew reinstall wget'; then ok 'brew reinstall <id> performed'; else bad 'brew reinstall <id> performed'; fi
run_runner -Mode Reinstall -PackageId firefox -Manager brew
if [ $RC -eq 0 ]; then ok 'brew cask Reinstall exits 0'; else bad "brew cask Reinstall exit $RC"; fi
if called 'brew reinstall --cask firefox'; then ok 'installed cask reinstalled with --cask'; else bad 'installed cask reinstalled with --cask'; fi
run_runner -Mode Reinstall -PackageId visual-studio-code -Manager brew
if [ $RC -eq 0 ]; then ok 'brew Reinstall of absent package exits 0'; else bad "brew absent Reinstall exit $RC"; fi
if called 'brew install visual-studio-code'; then ok 'brew Reinstall of absent package falls back to install'; else bad 'brew Reinstall of absent package falls back to install'; fi
if ! called 'brew reinstall visual-studio-code'; then ok 'no brew reinstall on absent package'; else bad 'brew reinstall performed on absent package'; fi
new_sandbox c31b
mk_brew_uninstall_caskretry
run_runner -Mode Uninstall -PackageId slack -Manager brew
if [ $RC -eq 0 ]; then ok 'brew uninstall cask retry exits 0'; else bad "brew uninstall cask retry exit $RC"; fi
if called 'brew uninstall slack' && called 'brew uninstall --cask slack'; then
  ok 'brew uninstall retried with --cask on No available formula'
else
  bad 'brew uninstall --cask retry missing'
fi
run_runner -Mode Reinstall -PackageId slack -Manager brew
if [ $RC -eq 0 ]; then ok 'brew reinstall cask retry exits 0'; else bad "brew reinstall cask retry exit $RC"; fi
if called 'brew reinstall slack' && called 'brew reinstall --cask slack'; then
  ok 'brew reinstall retried with --cask on No available formula'
else
  bad 'brew reinstall --cask retry missing'
fi

echo '== 32. runner brew Uninstall as root: delegation via runuser =='
new_sandbox c32
mk_brew; mk_runuser; mk_root_id
BREW_USER=brewuser
run_runner -Mode Uninstall -PackageId wget -Manager brew
BREW_USER=""
if [ $RC -eq 0 ]; then ok 'brew Uninstall as root exits 0 (delegated)'; else bad "delegated Uninstall exit $RC"; fi
if called 'runuser -u brewuser --'; then ok 'brew uninstall delegated via runuser -u brewuser --'; else bad 'brew uninstall delegated via runuser'; fi
if called 'brew uninstall wget'; then ok 'uninstall ran through the delegated user'; else bad 'uninstall ran through the delegated user'; fi

echo '== 33. runner invalid mode / manager rejection =='
new_sandbox c33
apt_set
run_runner -Mode Destroy -PackageId 7zip
if [ $RC -eq 1 ]; then ok 'invalid mode exits 1'; else bad "invalid mode exit $RC"; fi
if contains 'FAILURE exit=1'; then ok 'invalid mode prints FAILURE exit=1'; else bad "invalid mode output: $OUT"; fi
run_runner -Mode Install -PackageId 7zip -Manager rpm
if [ $RC -eq 1 ]; then ok 'invalid manager exits 1'; else bad "invalid manager exit $RC"; fi
if contains 'FAILURE exit=1'; then ok 'invalid manager prints FAILURE exit=1'; else bad "invalid manager output: $OUT"; fi
run_runner -Mode Uninstall
if [ $RC -eq 1 ]; then ok 'Uninstall without -PackageId exits 1'; else bad "Uninstall without PackageId exit $RC"; fi
run_runner -Mode Reinstall
if [ $RC -eq 1 ]; then ok 'Reinstall without -PackageId exits 1'; else bad "Reinstall without PackageId exit $RC"; fi

echo '== 34. apt probe judges Candidate output (real apt-cache exits 0 for unknown ids) =='
new_sandbox c34
apt_set
run_runner -Mode Install -PackageId org.example.NewApp
if [ $RC -eq 1 ]; then ok 'unknown-to-apt package (policy exit 0, no Candidate) exits 1'; else bad "unknown-to-apt Install exit $RC"; fi
if contains 'FAILURE exit=1'; then ok 'unknown-to-apt Install prints FAILURE exit=1'; else bad "unknown-to-apt Install output: $OUT"; fi
if ! called 'apt-get -y install org.example.NewApp'; then ok 'apt-get install NOT called for a package with no Candidate'; else bad 'apt probe wrongly resolved a no-Candidate package to apt'; fi
if called 'apt-cache policy org.example.NewApp'; then ok 'apt probe ran apt-cache policy (and judged the output)'; else bad 'apt probe did not run apt-cache policy'; fi
# multi-manager machine: apt does not know the package (no Candidate, exit 0),
# flatpak does - the install must resolve to flatpak, not silently to apt
new_sandbox c34b
apt_set
mk_flatpak_probe
run_runner -Mode Install -PackageId org.example.NewApp
if [ $RC -eq 0 ]; then ok 'multi-manager Install resolves to flatpak (apt has no Candidate)'; else bad "multi-manager Install exit $RC"; fi
if contains 'SUCCESS'; then ok 'multi-manager Install prints SUCCESS'; else bad "multi-manager Install output: $OUT"; fi
if called 'flatpak install -y --noninteractive org.example.NewApp'; then ok 'install went to flatpak'; else bad 'install did not go to flatpak'; fi
if ! called 'apt-get -y install org.example.NewApp'; then ok 'apt-get install NOT called (probe judged Candidate, not exit code)'; else bad 'apt probe grabbed a package apt does not know'; fi

echo '== 35. flatpak availability probe uses remote-info (not installed-only flatpak info) =='
new_sandbox c35
mk_flatpak_probe
run_runner -Mode Install -PackageId org.example.NewApp
if [ $RC -eq 0 ]; then ok 'flatpak Install of a remote-only app exits 0'; else bad "flatpak remote-only Install exit $RC"; fi
if contains 'SUCCESS'; then ok 'flatpak remote-only Install prints SUCCESS'; else bad "flatpak remote-only Install output: $OUT"; fi
if called 'flatpak remote-info flathub org.example.NewApp'; then ok 'availability probe is flatpak remote-info flathub <id>'; else bad 'availability probe did not use flatpak remote-info'; fi
if called 'flatpak install -y --noninteractive org.example.NewApp'; then ok 'flatpak install performed'; else bad 'flatpak install not performed'; fi
run_runner -Mode Install -PackageId org.example.Missing
if [ $RC -eq 1 ]; then ok 'flatpak Install of an unknown app exits 1'; else bad "flatpak unknown Install exit $RC"; fi
if contains 'FAILURE exit=1'; then ok 'flatpak unknown Install prints FAILURE exit=1'; else bad "flatpak unknown Install output: $OUT"; fi
if ! called 'flatpak install -y --noninteractive org.example.Missing'; then ok 'no flatpak install for an unknown app'; else bad 'flatpak install performed for an unknown app'; fi

# ---------------------------------------------------------------- regressions
mk_dpkg_query_fail() {
  fake dpkg-query <<'EOS'
#!/bin/bash
echo "dpkg-query $*" >> "$FAKE_STATE/calls.log"
echo 'simulated dpkg database failure' >&2
exit 1
EOS
}
mk_dpkg_query_malformed() {
  fake dpkg-query <<'EOS'
#!/bin/bash
echo "dpkg-query $*" >> "$FAKE_STATE/calls.log"
echo 'this is not a tab-separated package row'
exit 0
EOS
}
mk_dpkg_query_hang() {
  fake dpkg-query <<'EOS'
#!/bin/bash
echo "dpkg-query $*" >> "$FAKE_STATE/calls.log"
sleep 300
EOS
}
mk_flatpak_upgradeall() {
  fake flatpak <<'EOS'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo 'Flatpak 1.14.7'; exit 0 ;;
  remotes) echo 'flathub'; exit 0 ;;
  update)
    case " $* " in
      *' --no-deploy '*)
        printf '\tID\tArch\tBranch\tRemote\n\t1.)\torg.example.App\tx86_64\tstable\tflathub\n'
        exit 0
        ;;
      *)
        [ ! -f "$FAKE_STATE/flatpak-fail" ] || exit 7
        echo 'flatpak upgrade completed'
        exit 0
        ;;
    esac
    ;;
  list|info|remote-info) exit 1 ;;
esac
exit 0
EOS
}
mk_apt_get_fail() {
  fake apt-get <<'EOS'
#!/bin/bash
echo "apt-get $*" >> "$FAKE_STATE/calls.log"
[ "$1" = '--version' ] && { echo 'apt 2.7.14 (amd64)'; exit 0; }
echo 'simulated apt transaction failure' >&2
exit 42
EOS
}
mk_systemctl_stuck() {
  fake systemctl <<'EOS'
#!/bin/bash
echo "systemctl $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  is-active) exit 0 ;; # still active, even after stop/kill
  stop|kill) exit 0 ;;
esac
exit 0
EOS
}
mk_yay_hang() {
  fake yay <<'EOS'
#!/bin/bash
echo "yay $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  -Si) sleep 300 ;;
  -Qua) exit 0 ;;
  -S) exit 0 ;;
esac
exit 0
EOS
}
mk_flatpak_custom_remote() {
  fake flatpak <<'EOS'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo 'Flatpak 1.14.7'; exit 0 ;;
  remotes) printf 'custom\n'; exit 0 ;;
  remote-info)
    [ "$2" = 'custom' ] || exit 1
    [ "$3" = 'org.example.Custom' ] || exit 1
    printf 'ID: org.example.Custom\nVersion: 2.0\n'
    exit 0
    ;;
  list|info) exit 1 ;;
  update) exit 0 ;;
  install) echo 'installed custom remote app'; exit 0 ;;
esac
exit 1
EOS
}

echo '== 36. collector provider states and cache safety =='
new_sandbox c36healthy
apt_set
run_collector --no-cache
pyassert "any(r['manager'] == 'apt' and r['id'] and r['manager_available'] is True and r['manager_version'] == '2.7.14' and r['manager_error'] == '' for r in rows)" 'apt package rows carry complete manager state'
pyassert "not any(r['manager'] == 'apt' and r['id'] == '' for r in rows)" 'no redundant apt state row beside package rows'
pyassert "all(any(r['manager'] == m for r in rows) for m in ('apt','apk','dnf','pacman','pkg','flatpak','snap','nix','brew'))" 'complete scan represents every supported provider'
# Removing the provider is different from a transient failure: a clean sweep
# must explicitly mark it unavailable.
rm -f "$BIN/dpkg" "$BIN/dpkg-query" "$BIN/apt" "$BIN/apt-mark" "$BIN/apt-get" "$BIN/apt-cache"
run_collector --no-cache
pyassert "any(r['manager'] == 'apt' and r['id'] == '' and r['manager_available'] is False and r['manager_error'] == '' for r in rows)" 'removed apt provider is explicitly unavailable'
pyassert "not any(r['manager'] == 'apt' and r['id'] for r in rows)" 'removed apt provider has no package rows'

new_sandbox c36transient
mk_dpkg; mk_dpkg_query_fail; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache
run_collector --no-cache
pyassert "len(rows) == 1 and rows[0]['manager'] == 'apt' and rows[0]['id'] == '' and rows[0]['manager_available'] is True and 'dpkg-query' in rows[0]['manager_error']" 'transient apt failure retains detected state and precise error'
pyassert "not any(r['manager'] == 'dnf' for r in rows)" 'partial scan does not claim undetected providers are absent'
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'failed scan is not cached'; else bad 'failed scan was cached'; fi
new_sandbox c36ambiguous
mk_dpkg; mk_dpkg_query_malformed; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache
run_collector --no-cache
pyassert "any(r['manager'] == 'apt' and 'no parseable' in r['manager_error'] for r in rows)" 'ambiguous package output has a manager-specific error'
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'ambiguous scan is not cached'; else bad 'ambiguous scan was cached'; fi

new_sandbox c36loggrowth
apt_set
run_collector --no-cache
run_collector --no-cache
if [ "$(find "$LOGS" -maxdepth 1 -type f | wc -l)" -eq 1 ]; then ok 'collector reuses one safely opened fixed log'; else bad 'collector created per-run log files'; fi
new_sandbox c36concurrent
apt_set
( run_collector --no-cache; rc=$?; printf '%s' "$OUT" >"$SB/out1"; echo "$rc" >"$SB/rc1" ) & p1=$!
( run_collector --no-cache; rc=$?; printf '%s' "$OUT" >"$SB/out2"; echo "$rc" >"$SB/rc2" ) & p2=$!
wait "$p1"; wait "$p2"
if [ "$(cat "$SB/rc1")" -eq 0 ] && [ "$(cat "$SB/rc2")" -eq 0 ] && cmp -s "$SB/out1" "$SB/out2"; then ok 'concurrent collectors return identical valid scans'; else bad 'concurrent collector output mismatch'; fi
if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$CACHE/last-scan.json" 2>/dev/null; then ok 'concurrent cache replacement leaves valid JSON'; else bad 'concurrent cache is invalid'; fi
if [ -z "$(find "$CACHE" -maxdepth 1 -name '.last-scan.json.*' -print)" ]; then ok 'concurrent cache writes leave no shared temp file'; else bad 'cache temp file leaked'; fi

echo '== 37. multi-manager UpgradeAll and APT safety =='
new_sandbox c37both
apt_set; mk_flatpak_upgradeall
run_runner -Mode UpgradeAll
if [ $RC -eq 0 ] && contains 'SUCCESS: apt,flatpak UpgradeAll completed'; then ok 'UpgradeAll runs every applicable manager'; else bad "multi-manager UpgradeAll output: $OUT (rc=$RC)"; fi
if called 'apt-get -y --no-remove upgrade' && called 'flatpak update -y --noninteractive'; then ok 'both provider upgrades were invoked'; else bad 'one provider upgrade was skipped'; fi
if called 'Dpkg::Options::=--force-confdef' && called 'Dpkg::Options::=--force-confold' && ! called 'dist-upgrade'; then ok 'APT uses non-removing upgrade and explicit conffile policy'; else bad 'APT upgrade policy is missing or unsafe'; fi
new_sandbox c37hint
apt_set; mk_flatpak_upgradeall
run_runner -Mode UpgradeAll -Manager flatpak
if [ $RC -eq 0 ] && contains 'SUCCESS: flatpak UpgradeAll completed' && ! called 'apt list' && ! called 'apt-get'; then ok 'explicit -Manager restricts UpgradeAll'; else bad "manager-restricted UpgradeAll: $OUT"; fi
new_sandbox c37second
mk_dpkg; mk_dpkg_query; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache; mk_flatpak_upgradeall
run_runner -Mode UpgradeAll
if [ $RC -eq 0 ] && called 'flatpak update -y --noninteractive' && ! contains 'ALREADY-UP-TO-DATE'; then ok 'later provider updates are not hidden by first up-to-date manager'; else bad "later provider was skipped: $OUT"; fi
new_sandbox c37failure
apt_set; mk_apt_get_fail; mk_flatpak_upgradeall
run_runner -Mode UpgradeAll
if [ $RC -eq 1 ] && contains 'FAILURE exit=42' && called 'flatpak update -y --noninteractive'; then ok 'UpgradeAll aggregates failure but continues later providers'; else bad "UpgradeAll failure aggregation: $OUT (rc=$RC)"; fi
if grep -q 'FAILURE exit=42' "$ERRF"; then ok 'failure marker and log tail reach agent stderr'; else bad 'failure marker missing from stderr'; fi
new_sandbox c37reboot
apt_set; mk_flatpak_upgradeall
touch "$SB/no-reboot"
run_runner -Mode UpgradeAll
if [ $RC -eq 194 ] && contains 'REBOOT-REQUIRED' && grep -q 'REBOOT-REQUIRED' "$ERRF"; then ok 'Unix reboot status is 194 (3010 mod 256); stderr marker is authoritative'; else bad "reboot marker/status missing (rc=$RC out=$OUT)"; fi
new_sandbox c37absent
apt_set
run_runner -Mode Upgrade -PackageId newpkg -Manager apt
if [ $RC -eq 1 ] && contains 'FAILURE' && ! called 'apt-get install -y --only-upgrade newpkg'; then ok 'APT upgrade of an uninstalled package fails before transaction'; else bad "absent APT upgrade reported success: $OUT"; fi

new_sandbox c37customremote
mk_flatpak_custom_remote
run_runner -Mode Install -PackageId org.example.Custom -Manager flatpak
if [ $RC -eq 0 ] && called 'flatpak remote-info custom org.example.Custom' && ! called 'flatpak remote-info flathub'; then ok 'Flatpak probes use configured non-flathub remotes'; else bad "custom Flatpak remote was not used: $OUT"; fi

echo '== 38. timeout, stop, and secure-directory regressions =='
new_sandbox c38fast
apt_set
rm -f "$BIN/timeout"
T0=$(date +%s); run_runner -Mode Install -PackageId 7zip -Manager apt; T1=$(date +%s)
if [ $RC -eq 0 ] && [ $((T1-T0)) -le 2 ] && [ ! -s "$ERRF" ]; then ok 'fast command without timeout returns immediately with clean success stderr'; else bad "fast no-timeout command failed or hung: $OUT"; fi
new_sandbox c38hang
mk_snap
rm -f "$BIN/timeout"
T0=$(date +%s); run_runner -Mode UpgradeAll -Manager snap -TimeoutSeconds 2; T1=$(date +%s)
if [ $RC -eq 1 ] && contains 'FAILURE exit=124' && [ $((T1-T0)) -le 5 ] && grep -q 'FAILURE exit=124' "$ERRF"; then ok 'hanging command without timeout is killed and reported on stderr'; else bad "no-timeout watchdog failed: $OUT"; fi
new_sandbox c38collectorhang
mk_dpkg; mk_dpkg_query_hang; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache
rm -f "$BIN/timeout"
export OCS_PKGMGR_TIMEOUT=2
T0=$(date +%s); run_collector --no-cache; T1=$(date +%s)
unset OCS_PKGMGR_TIMEOUT
if [ $RC -eq 0 ] && [ $((T1-T0)) -le 5 ] && is_single_line_json "$OUT" && pyassert "any('dpkg-query' in r['manager_error'] for r in rows)" 'collector watchdog reports timeout'; then ok 'collector no-timeout hang is bounded without pipe inheritance'; else bad 'collector no-timeout watchdog hung or lost JSON'; fi
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'timed-out collector scan is not cached'; else bad 'timed-out collector scan was cached'; fi
new_sandbox c38aur
mk_pacman_aur; mk_yay_hang
BUILD_USER=builder
T0=$(date +%s); run_runner -Mode Install -PackageId yay-thing -TimeoutSeconds 2; T1=$(date +%s)
BUILD_USER=""
if [ $RC -eq 1 ] && [ $((T1-T0)) -le 5 ] && called 'yay -Si'; then ok 'AUR helper honors TimeoutSeconds'; else bad "AUR helper ignored timeout: $OUT"; fi
new_sandbox c38stop
apt_set; mk_systemctl_stuck
fake sleep <<'EOS'
#!/bin/bash
exit 0
EOS
run_runner -Mode Install -PackageId 7zip -StopServices svc-a
if [ $RC -eq 1 ] && ! called 'apt-get -y install 7zip' && grep -q 'still active' "$LOGS"/pkgmgr-action-*.log; then ok 'StopServices aborts when service remains active'; else bad "stuck service did not abort: $OUT"; fi
for mode in 0755 0705 0775 0777; do
  new_sandbox "c38mode$mode"
  mk_dpkg; mk_dpkg_query; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache
  chmod "$mode" "$LOGS"
  run_runner -Mode UpgradeAll -Manager apt
  case "$mode" in
    0755|0705)
      if [ $RC -eq 0 ] && contains 'ALREADY-UP-TO-DATE'; then ok "log mode $mode is owner-safe"; else bad "safe log mode $mode rejected: $OUT"; fi
      ;;
    *)
      if [ $RC -eq 1 ] && contains 'secure logging unavailable' && ! called 'apt list'; then ok "log mode $mode fails closed before changes"; else bad "unsafe log mode $mode was accepted: $OUT"; fi
      ;;
  esac
done
new_sandbox c38symlink
mk_dpkg; mk_dpkg_query; mk_apt_none; mk_apt_mark; mk_apt_get; mk_apt_cache
mv "$LOGS" "$SB/real-logs"
ln -s "$SB/real-logs" "$LOGS"
run_runner -Mode UpgradeAll -Manager apt
if [ $RC -eq 1 ] && contains 'secure logging unavailable' && ! called 'apt list'; then ok 'symlink log directory fails closed'; else bad 'symlink log directory was followed'; fi
new_sandbox c38collectorlog
apt_set
chmod 0777 "$LOGS"
run_collector --no-cache
pyassert "'secure logging unavailable' in rows[0]['error']" 'collector refuses an insecure log directory'
if ! called 'dpkg-query' && [ ! -e "$CACHE/last-scan.json" ]; then ok 'insecure collector log prevents scan and cache'; else bad 'collector scanned despite insecure log'; fi

echo '== 39. brew prerelease comparison =='
new_sandbox c39versions
python3 - "$RUNNER" "$SB/version-functions.sh" <<'PY'
from pathlib import Path
import sys
s=Path(sys.argv[1]).read_text()
a=s.index('brew_numeric_compare() {')
b=s.index('\nversion_ge() {',a)+1
Path(sys.argv[2]).write_text(s[a:b])
PY
. "$SB/version-functions.sh"
if brew_version_ge 1.2.3 1.2.3-beta; then ok 'brew release is newer than its prerelease'; else bad 'brew prerelease ordering is wrong'; fi
if ! brew_version_ge 1.2.3-beta 1.2.3; then ok 'brew prerelease is older than release'; else bad 'brew prerelease compared as newer'; fi
if brew_version_ge 1.2.3-beta.10 1.2.3-beta.2; then ok 'brew prerelease numeric segments compare naturally'; else bad 'brew prerelease numeric comparison failed'; fi
if brew_version_ge 1.2.3_1 1.2.3 && brew_version_ge 1.2.3 1.2.3.0; then ok 'brew revisions and trailing zero segments compare correctly'; else bad 'brew revision comparison failed'; fi


echo '== 40. runner token validation and path-traversal rejection =='
new_sandbox c40tokens
mk_apt_get
fake apt-cache <<'EOF'
#!/bin/bash
echo "apt-cache $*" >> "$FAKE_STATE/calls.log"
if [ "$1" = "policy" ]; then
  printf '%s:\n' "$2"
  printf '  Installed: (none)\n  Candidate: 1.0\n'
  exit 0
fi
exit 1
EOF
long255=$(python3 -c 'print("a" * 255)')
long256=$(python3 -c 'print("a" * 256)')
for token in '-y' '--purge' '~root' '../../tmp/x' '@../..' '@scope/../x' '@scope/.' '/tmp/x' '../tmp/x' '..\tmp\x' '@scope\pkg' '@scope/pkg/extra' '@scope//pkg' '@/pkg' '@scope/' '.' '..' '@scope' '@' '@@scope/package' '@scope/@package' '@scope/-package' '@scope/~package' '@./pkg' '@../pkg' '@scope/..' "$long256"; do
  : >"$STATE/calls.log"; : >"$ERRF"
  run_runner -Mode Install -PackageId "$token" -Manager apt
  if [ $RC -eq 2 ] && contains 'FAILURE exit=2' && grep -q 'FAILURE exit=2' "$ERRF" && [ ! -s "$STATE/calls.log" ]; then
    ok "unsafe PackageId [$token] exits 2 before any manager call"
  else
    bad "unsafe PackageId [$token] was accepted or reached a manager (rc=$RC out=$OUT)"
  fi
done
for token in '@scope/pkg' 'name+test' 'name:test' 'name~test' 'name@test' '.pkg' "$long255"; do
  : >"$STATE/calls.log"; : >"$ERRF"
  run_runner -Mode Install -PackageId "$token" -Manager apt
  if [ $RC -eq 0 ] && contains 'SUCCESS' && [ ! -s "$ERRF" ] && called "apt-get -y install $token"; then
    ok "valid PackageId [$token] is preserved through the manager call"
  else
    bad "valid PackageId [$token] was rejected or changed (rc=$RC out=$OUT)"
  fi
done
for token in '-y' '--purge' '~root' '../svc' '@scope/pkg' '..\svc' '.' '..' 'name+test' 'name:test' 'name~test' 'name@test' 'approved@+:~' '@svc' '.svc' "$long256"; do
  : >"$STATE/calls.log"; : >"$ERRF"
  run_runner -Mode Install -PackageId 7zip -Manager apt -StopServices "$token"
  if [ $RC -eq 2 ] && contains 'FAILURE exit=2' && grep -q 'FAILURE exit=2' "$ERRF" && [ ! -s "$STATE/calls.log" ]; then
    ok "unsafe StopServices token [$token] exits 2 before any manager call"
  else
    bad "unsafe StopServices token [$token] was accepted or reached a manager (rc=$RC out=$OUT)"
  fi
done
mk_systemctl
for token in 'svc' 'name-test' 'name_test' 'name.test' 'Name123' "$long255"; do
  : >"$STATE/calls.log"; : >"$ERRF"
  run_runner -Mode Install -PackageId 7zip -Manager apt -StopServices "$token"
  if [ $RC -eq 0 ] && contains 'SUCCESS' && [ ! -s "$ERRF" ] && called "systemctl stop $token"; then
    ok "valid StopServices token [$token] is not silently skipped"
  else
    bad "valid StopServices token [$token] was rejected or skipped (rc=$RC out=$OUT)"
  fi
done


echo '== 41. shared runner/collector token contract vectors =='
contract255=$(python3 -c 'print("a" * 255)')
contract256=$(python3 -c 'print("a" * 256)')
scoped255=$(python3 -c 'print("@" + "s" * 121 + "/" + "p" * 132)')
scoped256=$(python3 -c 'print("@" + "s" * 122 + "/" + "p" * 132)')
run_package_contract_vectors() {
  local label=$1 token shown
  for token in 'pkg' 'name+test' 'name:test' 'name~test' 'name@test' '@scope/pkg' '@scope.name/pkg.name' '.pkg' "$contract255" "$scoped255"; do
    shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
    if valid_package_token "$token"; then ok "$label accepts package [$shown]"; else bad "$label rejects valid package [$shown]"; fi
  done
  for token in '' "$contract256" "$scoped256" '-y' '--purge' '~root' '/tmp/x' '../tmp/x' '../../tmp/x' '..\tmp\x' '@scope\pkg' '@scope' '@' '@@scope/package' '@scope/@package' '@scope/-package' '@scope/~package' '@scope/pkg/extra' '@scope//pkg' '@/pkg' '@scope/' '@../..' '@scope/../x' '@scope/.' '@scope/..' '@./pkg' '@../pkg' '.' '..' 'name space' $'name\n' 'päckage'; do
    shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
    if valid_package_token "$token"; then bad "$label accepts invalid package [$shown]"; else ok "$label rejects package [$shown]"; fi
  done
}
run_service_contract_vectors() {
  local label=$1 token shown
  for token in 'svc' 'name-test' 'name_test' 'name.test' 'Name123' "$contract255"; do
    shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
    if valid_service_token "$token"; then ok "$label accepts service [$shown]"; else bad "$label rejects valid service [$shown]"; fi
  done
  for token in '' "$contract256" '-svc' '~svc' '.svc' '.' '..' '@svc' 'name+test' 'name:test' 'name~test' 'name@test' 'approved@+:~' '@scope/pkg' '../svc' '/svc' '..\svc' 'name space' $'name\n' 'svc*'; do
    shown=$(printf '%q' "$token"); [ ${#shown} -le 60 ] || shown="${shown:0:57}..."
    if valid_service_token "$token"; then bad "$label accepts invalid service [$shown]"; else ok "$label rejects service [$shown]"; fi
  done
}
extract_between() { # file output start-marker end-marker
  python3 - "$1" "$2" "$3" "$4" <<'PY'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
a = s.index(sys.argv[3])
b = s.index(sys.argv[4], a + len(sys.argv[3]))
Path(sys.argv[2]).write_text(s[a:b])
PY
}
extract_between "$RUNNER" "$SB/contract-runner-package.sh" 'valid_package_segment() {' 'valid_service_token() {'
. "$SB/contract-runner-package.sh"
run_package_contract_vectors 'Linux runner'
extract_between "$RUNNER" "$SB/contract-runner-service.sh" 'valid_service_token() {' 'validate_runner_tokens() {'
. "$SB/contract-runner-service.sh"
run_service_contract_vectors 'Linux runner'
extract_between "$COLLECTOR" "$SB/contract-collector-package.sh" 'valid_package_segment() {' 'add_row() {'
. "$SB/contract-collector-package.sh"
run_package_contract_vectors 'Linux collector'


echo '== 42. collector package-ID enforcement and legacy-cache rejection =='
new_sandbox c42rows
fake brew <<'EOF'
#!/bin/bash
echo "brew $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo 'Homebrew 4.2.21'; exit 0 ;;
  info) printf '{"formulae":[]}\n'; exit 0 ;;
  outdated) exit 0 ;;
  list)
    for arg in "$@"; do [ "$arg" = '--cask' ] && exit 0; done
    printf '%s\n' \
      'name+test 1.0' 'name:test 1.0' 'name~test 1.0' 'name@test 1.0' \
      '@scope/pkg 1.0' '@scope.name/pkg.name 1.0' '.pkg 1.0' \
      '@@scope/package 1.0' '@scope/@package 1.0' '@scope 1.0' '../bad 1.0'
    exit 0
    ;;
esac
exit 1
EOF
run_collector --no-cache
pyassert "all(any(r['id'] == x for r in rows) for x in ('name+test','name:test','name~test','name@test','@scope/pkg','@scope.name/pkg.name','.pkg'))" 'collector emits every valid special/scoped package ID'
pyassert "not any(r['id'] in ('@@scope/package','@scope/@package','@scope','../bad') for r in rows)" 'collector omits every unsafe package ID row'
pyassert "any(r['manager'] == 'brew' and 'unsafe package id' in r['manager_error'] for r in rows)" 'unsafe collector ID makes provider state explicitly ambiguous'
pyassert "not any(r['manager'] in ('apt','apk','dnf','pacman','pkg','flatpak','snap','nix') for r in rows)" 'ambiguous collector scan does not claim other providers absent'
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'collector scan with unsafe IDs is not cached'; else bad 'unsafe collector scan was cached'; fi

new_sandbox c42cache
apt_set
run_collector --no-cache
for badid in '../bad' 7; do
  python3 - "$CACHE/last-scan.json" "$badid" <<'PY'
import json, sys
p = sys.argv[1]
rows = json.load(open(p))
bad = sys.argv[2]
value = 7 if bad == '7' else bad
for row in rows:
    if row.get('id'):
        row['id'] = value
        break
with open(p, 'w') as f:
    json.dump(rows, f, separators=(',', ':'))
PY
  : >"$STATE/calls.log"
  run_collector
  if called 'dpkg-query'; then
    ok "legacy cache ID [$badid] triggers a fresh scan"
  else
    bad "legacy cache ID [$badid] was reused instead of rescanned"
  fi
  pyassert "not any(r['id'] == '../bad' or r['id'] == 7 for r in rows)" "legacy cache ID [$badid] is absent from fresh output"
done


echo '== 43. successful runner action invalidates the stale collector cache =='
# The collector keeps its payload for up to 24h; after a successful change the
# cached scan describes the pre-action machine, so the next inventory would
# keep reporting the old version. The runner must drop that file.
new_sandbox c43success
apt_set
printf '[]' >"$CACHE/last-scan.json"
run_runner -Mode Install -PackageId 7zip
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'cache invalidation: Install succeeds'; else bad "cache invalidation Install: $OUT (rc=$RC)"; fi
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'cache invalidation: successful Install removed the cached scan'; else bad 'cache invalidation: stale scan survived a successful Install'; fi

new_sandbox c43upgradeall
apt_set
printf '[]' >"$CACHE/last-scan.json"
run_runner -Mode UpgradeAll
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'cache invalidation: UpgradeAll succeeds'; else bad "cache invalidation UpgradeAll: $OUT (rc=$RC)"; fi
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'cache invalidation: UpgradeAll removed the cached scan'; else bad 'cache invalidation: UpgradeAll kept the stale scan'; fi

new_sandbox c43failure
apt_set
printf '[]' >"$CACHE/last-scan.json"
run_runner -Mode Install -PackageId no-such-package
if [ $RC -eq 1 ]; then ok 'cache invalidation: failing Install exits 1'; else bad "cache invalidation failure exit $RC"; fi
if [ -e "$CACHE/last-scan.json" ]; then ok 'cache invalidation: failed action keeps the cached scan'; else bad 'cache invalidation: failed action dropped the cached scan'; fi

new_sandbox c43reboot
apt_set
printf '[]' >"$CACHE/last-scan.json"
touch "$SB/no-reboot"
run_runner -Mode Install -PackageId 7zip
if [ $RC -eq 194 ]; then ok 'cache invalidation: reboot-pending action reports 194'; else bad "cache invalidation reboot exit $RC"; fi
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'cache invalidation: reboot-pending success also removed the cached scan'; else bad 'cache invalidation: reboot-pending success kept the stale scan'; fi

echo '== 44. UpgradeAll blacklist (policy file) =='
# The blacklist is enforced with each provider's own exclusion mechanism for
# the duration of the action and released afterwards.
new_sandbox c44apt
apt_set
fake apt-mark <<'EOF'
#!/bin/bash
echo "apt-mark $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  showhold) exit 0 ;;
  hold)     echo "held" ; exit 0 ;;
  unhold)   echo "unheld" ; exit 0 ;;
esac
exit 0
EOF
printf 'bash\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apt -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'blacklist: apt UpgradeAll succeeds'; else bad "blacklist apt: $OUT (rc=$RC)"; fi
if called 'apt-mark hold bash'; then ok 'blacklist: blacklisted apt package is held before the upgrade'; else bad 'blacklist: apt package was not held before the upgrade'; fi
if grep -q 'apt-mark showhold' "$STATE/calls.log"; then ok 'blacklist: pre-existing holds are inspected first'; else bad 'blacklist: pre-existing holds were not inspected'; fi
if called 'apt-get -y --no-remove upgrade'; then ok 'blacklist: apt upgrade still runs after locking'; else bad 'blacklist: apt upgrade was skipped'; fi
if called 'apt-mark unhold bash'; then ok 'blacklist: the hold is released after the action'; else bad 'blacklist: the hold was left behind'; fi

new_sandbox c44apthold
apt_set
fake apt-mark <<'EOF'
#!/bin/bash
echo "apt-mark $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  showhold) echo "heldpkg" ; exit 0 ;;
esac
exit 0
EOF
printf 'heldpkg\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apt -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ]; then ok 'blacklist: already-held package does not fail the run'; else bad "blacklist already-held: $OUT (rc=$RC)"; fi
if ! called 'apt-mark unhold'; then ok 'blacklist: an operator hold is never released by the runner'; else bad 'blacklist: the runner released an operator hold'; fi

new_sandbox c44aptfail
apt_set
fake apt-mark <<'EOF'
#!/bin/bash
echo "apt-mark $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  showhold) exit 0 ;;
  hold) exit 1 ;;
esac
exit 0
EOF
printf 'bash\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apt -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 1 ] && contains 'FAILURE'; then ok 'blacklist: a failed hold refuses the upgrade'; else bad "blacklist hold failure: $OUT (rc=$RC)"; fi
if ! called 'apt-get -y --no-remove upgrade'; then ok 'blacklist: no package is upgraded when the lock cannot be applied'; else bad 'blacklist: upgrade ran although the lock failed'; fi

new_sandbox c44invalid
apt_set
printf 'bash\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apt -UpgradePolicyFile "$SB/missing/policy.txt"
if [ $RC -eq 1 ] && contains 'policy file is not a regular file'; then ok 'blacklist: an unreadable policy file fails closed'; else bad "blacklist missing policy: $OUT (rc=$RC)"; fi
printf 'bash\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apt -UpgradePolicyFile "../etc/passwd"
if [ $RC -eq 1 ] && contains 'policy file path is not absolute'; then ok 'blacklist: a relative policy path is refused'; else bad "blacklist relative policy: $OUT (rc=$RC)"; fi

new_sandbox c44mode
apt_set
printf 'bash\n' >"$SB/policy.txt"
run_runner -Mode Install -PackageId 7zip -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] && ! called 'apt-mark hold'; then ok 'blacklist: a non-UpgradeAll mode ignores the policy file'; else bad "blacklist other mode: $OUT (rc=$RC)"; fi

new_sandbox c44pacman
mk_pacman_basic; mk_pacman_aur; mk_expac
printf 'firefox\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager pacman -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ]; then ok 'blacklist: pacman UpgradeAll succeeds'; else bad "blacklist pacman: $OUT (rc=$RC)"; fi
if called 'pacman -Syu --noconfirm --ignore firefox'; then ok 'blacklist: pacman excludes the package with --ignore (no persistent state)'; else bad 'blacklist: pacman --ignore missing'; fi

new_sandbox c44flatpak
mk_flatpak
fake flatpak <<'EOF'
#!/bin/bash
echo "flatpak $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "Flatpak 1.14.7"; exit 0 ;;
  list) printf 'org.mozilla.firefox\tFirefox\t125.0.1\tflathub\n'; exit 0 ;;
  mask)   exit 0 ;;
  unmask) exit 0 ;;
  update)
    case " $* " in
      *' --no-deploy '*|*' --dry-run '*)
        printf '\tID\tArch\tBranch\tRemote\tDownload\n'
        printf '\t1.)\torg.mozilla.firefox\tx86_64\tstable\tflathub\t< 141.5 MB\n'
        ;;
      *) echo "Updating org.mozilla.firefox" ;;
    esac
    exit 0 ;;
esac
exit 0
EOF
printf 'org.mozilla.firefox\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager flatpak -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ]; then ok 'blacklist: flatpak UpgradeAll succeeds'; else bad "blacklist flatpak: $OUT (rc=$RC)"; fi
if called 'flatpak mask org.mozilla.firefox'; then ok 'blacklist: flatpak masks the excluded app'; else bad 'blacklist: flatpak mask was not applied'; fi
if called 'flatpak unmask org.mozilla.firefox'; then ok 'blacklist: flatpak mask is removed afterwards'; else bad 'blacklist: flatpak mask was left behind'; fi

new_sandbox c44pkg
mk_pkg
printf 'somethings\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager pkg -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] || ! called 'pkg upgrade -y'; then ok 'blacklist: pkg never upgrades when the exclusion cannot be enforced'; else bad "blacklist pkg: $OUT (rc=$RC)"; fi

echo '== 45. nix flakes: rows, versions from store paths, source =='
new_sandbox c45
mk_nix_flakes
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "any(r['id'] == 'hello' and r['manager'] == 'nix' and r['name'] == 'hello' and r['version'] == '2.12.1' and r['available_version'] == '2.12.2' and r['is_upgradable'] is True and r['source'] == 'nixpkgs' and r['scope'] == 'machine' for r in rows)" 'nix flakes row: store-derived versions, pending upgrade, nixpkgs source'
pyassert "any(r['id'] == 'ripgrep' and r['version'] == '14.1.0' and r['is_upgradable'] is False and r['available_version'] == '' and r['source'] == 'flake' for r in rows)" 'non-nixpkgs flake keeps source=flake and stays not upgradable'
pyassert "all(r['manager_available'] is True and r['manager_version'] == '2.18.1' and r['manager_error'] == '' for r in rows if r['manager'] == 'nix')" 'nix rows carry complete manager state'
pyassert "not any(r['manager'] == 'nix' and r['id'] == '' for r in rows)" 'no redundant nix state row beside package rows'
pyassert "rows[0]['pm_version'] == '2.18.1' and rows[0]['pm_available'] is True" 'nix is the primary manager when it is the only one'
pyassert "all(r['is_upgradable'] is False for r in rows if r['id'] in ('firefox',) or r['manager'] != 'nix')" 'no other provider claims a nix pending upgrade'
if called 'nix profile list --json'; then ok 'installed set comes from nix profile list --json'; else bad 'nix profile list --json was used'; fi
if [ "$(grep -c '^nix profile upgrade' "$STATE/calls.log" 2>/dev/null)" -eq 1 ]; then ok 'pending upgrades cost exactly one dry run'; else bad "dry run count $(grep -c '^nix profile upgrade' "$STATE/calls.log" 2>/dev/null)"; fi
if called 'nix profile upgrade --all --dry-run'; then ok 'the dry run is the --all form first'; else bad 'nix profile upgrade --all --dry-run was used'; fi
if [ -s "$CACHE/last-scan.json" ]; then ok 'a complete nix scan is cached'; else bad 'a complete nix scan was not cached'; fi
if ! grep -q 'runuser' "$STATE/calls.log" 2>/dev/null; then ok 'no nix call is delegated through runuser (nix read-only, no root)'; else bad 'nix invoked through runuser'; fi

echo '== 46. nix without python3: text profile list fallback =='
new_sandbox c46
mk_nix_flakes
rm -f "$BIN/python3"
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0 without python3'; else bad "collector exit $RC without python3"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON (manual escaping)'; else bad 'output is single-line JSON (manual escaping)'; fi
pyassert "any(r['id'] == 'hello' and r['version'] == '2.12.1' and r['available_version'] == '2.12.2' and r['is_upgradable'] is True for r in rows)" 'text listing yields the same rows as the JSON one'
pyassert "any(r['id'] == 'ripgrep' and r['version'] == '14.1.0' for r in rows)" 'every element of the text listing is parsed'
if ! called 'nix profile list --json'; then ok 'the JSON listing is skipped without python3'; else bad 'JSON listing attempted without python3'; fi

echo '== 47. nix classic CLI (nix-env): rows, python3 name, upgrade detection =='
new_sandbox c47
mk_nix_classic
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'hello' and r['manager'] == 'nix' and r['version'] == '2.12.1' and r['available_version'] == '2.12.2' and r['is_upgradable'] is True and r['source'] == 'nix-env' for r in rows)" 'classic row with a store-derived pending version'
pyassert "any(r['id'] == 'python3' and r['version'] == '3.12.2' and r['is_upgradable'] is False for r in rows)" 'name/version split keeps python3 (first hyphen before a digit)'
if called 'nix-env -u --dry-run'; then ok 'classic mode uses nix-env -u --dry-run'; else bad 'nix-env -u --dry-run was used'; fi
if ! called 'nix profile'; then ok 'the flakes CLI is not touched when it is absent'; else bad 'flakes CLI used although absent'; fi

echo '== 48. nix profile list --json: elements as a list (alternate shape) =='
new_sandbox c48
mk_nix_list_shape
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'hello' and r['version'] == '2.12.1' and r['manager'] == 'nix' for r in rows)" 'both documented elements shapes are parsed'

echo '== 49. nix present but failing: honest manager_error, no invented version =='
new_sandbox c49
mk_nix_failing
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'the scan still exits 0'; else bad "failing nix exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "len(rows) == 1 and rows[0]['id'] == '' and rows[0]['manager'] == 'nix' and rows[0]['manager_available'] is True and 'nix profile list failed' in rows[0]['manager_error']" 'a broken nix keeps detected state plus the real error'
pyassert "not any(r['is_upgradable'] for r in rows)" 'no available version is invented when nix cannot answer'
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'a failing nix scan is not cached'; else bad 'a failing nix scan was cached'; fi

echo '== 50. nix absent: unavailable state row, the scan stays clean =='
new_sandbox c50
apt_set
run_collector --no-cache
pyassert "any(r['manager'] == 'nix' and r['id'] == '' and r['manager_available'] is False and r['manager_error'] == '' for r in rows)" 'absent nix is explicitly unavailable without an error'
pyassert "rows[0]['error'] == ''" 'a missing nix never turns the scan into an error'

echo '== 51. runner nix: install, upgrade, uninstall, reinstall, upgrade-all =='
new_sandbox c51
mk_nix_flakes
run_runner -Mode Install -PackageId firefox -Manager nix
if [ $RC -eq 0 ] && contains 'SUCCESS: nix Install firefox'; then ok 'nix Install exits 0 with the runner summary'; else bad "nix Install: $OUT (rc=$RC)"; fi
if called 'nix profile install nixpkgs#firefox'; then ok 'install uses nix profile install nixpkgs#<attr>'; else bad 'install did not use nix profile install'; fi
run_runner -Mode Upgrade -PackageId hello -Manager nix
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'nix Upgrade of a pending package exits 0'; else bad "nix Upgrade: $OUT (rc=$RC)"; fi
if called_exact 'nix profile upgrade hello'; then ok 'upgrade names the profile element'; else bad 'upgrade did not name the element'; fi
run_runner -Mode Upgrade -PackageId ripgrep -Manager nix
if [ "$OUT" = 'ALREADY-SATISFIED: ripgrep' ]; then ok 'an up-to-date nix package is ALREADY-SATISFIED'; else bad "nix idempotent upgrade: $OUT"; fi
if ! called_exact 'nix profile upgrade ripgrep'; then ok 'no upgrade runs for an up-to-date nix package'; else bad 'nix upgraded an up-to-date package'; fi
run_runner -Mode Uninstall -PackageId hello -Manager nix
if [ $RC -eq 0 ] && called 'nix profile remove hello'; then ok 'uninstall uses nix profile remove <name>'; else bad "nix Uninstall: $OUT (rc=$RC)"; fi
run_runner -Mode Uninstall -PackageId nosuchpkg -Manager nix
if [ "$OUT" = 'ALREADY-ABSENT: nosuchpkg' ]; then ok 'uninstall of an absent nix package is ALREADY-ABSENT'; else bad "nix Uninstall absent: $OUT"; fi
run_runner -Mode Reinstall -PackageId hello -Manager nix
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'reinstall re-realises the package (no nix reinstall verb)'; else bad "nix Reinstall: $OUT (rc=$RC)"; fi
run_runner -Mode UpgradeAll -Manager nix
if [ $RC -eq 0 ] && contains 'SUCCESS: nix UpgradeAll'; then ok 'nix UpgradeAll exits 0'; else bad "nix UpgradeAll: $OUT (rc=$RC)"; fi
if called_exact 'nix profile upgrade --all'; then ok 'UpgradeAll without a blacklist uses profile upgrade --all'; else bad 'nix UpgradeAll did not use --all'; fi

echo '== 52. runner nix: classic CLI fallback (nix-env) =='
new_sandbox c52
mk_nix_classic
run_runner -Mode Install -PackageId firefox -Manager nix
if [ $RC -eq 0 ] && called 'nix-env -iA nixpkgs.firefox'; then ok 'install falls back to nix-env -iA nixpkgs.<attr>'; else bad "nix classic install: $OUT (rc=$RC)"; fi
run_runner -Mode Upgrade -PackageId hello -Manager nix
if [ $RC -eq 0 ] && called_exact 'nix-env -u hello'; then ok 'upgrade falls back to nix-env -u <name>'; else bad "nix classic upgrade: $OUT (rc=$RC)"; fi
run_runner -Mode Uninstall -PackageId hello -Manager nix
if [ $RC -eq 0 ] && called 'nix-env -e hello'; then ok 'uninstall falls back to nix-env -e <name>'; else bad "nix classic uninstall: $OUT (rc=$RC)"; fi
run_runner -Mode UpgradeAll -Manager nix
if [ $RC -eq 0 ] && called_exact 'nix-env -u'; then ok 'UpgradeAll falls back to nix-env -u'; else bad "nix classic UpgradeAll: $OUT (rc=$RC)"; fi

echo '== 53. runner nix: unusable or absent nix never reports success =='
new_sandbox c53
mk_nix_failing
run_runner -Mode Install -PackageId firefox -Manager nix
if [ $RC -eq 1 ] && contains 'FAILURE'; then ok 'a failing nix install exits 1'; else bad "failing nix install: $OUT (rc=$RC)"; fi
if ! contains 'SUCCESS'; then ok 'a failing nix install never claims SUCCESS'; else bad 'failing nix install claimed SUCCESS'; fi
new_sandbox c53b
run_runner -Mode Install -PackageId firefox -Manager nix
if [ $RC -eq 2 ]; then ok '-Manager nix without nix installed exits 2'; else bad "-Manager nix without nix: $OUT (rc=$RC)"; fi

echo '== 54. runner nix: UpgradeAll blacklist names only the allowed packages =='
new_sandbox c54
mk_nix_flakes
printf 'hello\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager nix -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'blacklist: nix UpgradeAll succeeds'; else bad "blacklist nix: $OUT (rc=$RC)"; fi
if called_exact 'nix profile upgrade ripgrep'; then ok 'blacklist: only the non-blacklisted package is named'; else bad 'blacklist: the allowed package was not upgraded'; fi
if ! called_exact 'nix profile upgrade hello'; then ok 'blacklist: the blacklisted package is never named'; else bad 'blacklist: the blacklisted package was upgraded'; fi
if ! called_exact 'nix profile upgrade --all'; then ok 'blacklist: --all is never used while a blacklist exists'; else bad 'blacklist: --all upgraded everything'; fi
if ! grep -q 'nix profile pin\|nix-env --pin' "$STATE/calls.log" 2>/dev/null; then ok 'blacklist: no machine-visible lock is applied (nothing to release)'; else bad 'blacklist: an unexpected nix lock was applied'; fi
new_sandbox c54all
mk_nix_flakes
printf 'hello\nripgrep\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager nix -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'blacklist: all-blacklisted UpgradeAll succeeds without work'; else bad "blacklist all: $OUT (rc=$RC)"; fi
if ! called_exact 'nix profile upgrade hello' && ! called_exact 'nix profile upgrade ripgrep' && ! called_exact 'nix profile upgrade --all'; then ok 'blacklist: nothing is upgraded when everything is blacklisted'; else bad 'blacklist: something was upgraded although everything is blacklisted'; fi
new_sandbox c54fail
mk_nix_failing
printf 'hello\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager nix -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 1 ] && contains 'FAILURE'; then ok 'blacklist: an unreadable nix inventory refuses the upgrade'; else bad "blacklist nix failure: $OUT (rc=$RC)"; fi
if ! called_exact 'nix profile upgrade hello' && ! called_exact 'nix profile upgrade --all'; then ok 'blacklist: no upgrade runs when the blacklist cannot be enforced'; else bad 'blacklist: an upgrade ran without enforcement'; fi

echo '== 55. dnf operations: install, upgrade, upgrade-all, blacklist =='
new_sandbox c55
mk_rpm; mk_dnf
run_runner -Mode Install -PackageId firefox -Manager dnf
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'dnf Install exits 0'; else bad "dnf Install: $OUT (rc=$RC)"; fi
if called 'dnf -y install firefox'; then ok 'dnf Install runs dnf -y install <id>'; else bad 'dnf Install command wrong'; fi
run_runner -Mode Upgrade -PackageId firefox -Manager dnf
if [ $RC -eq 0 ] && called 'dnf -y upgrade firefox'; then ok 'dnf Upgrade runs dnf -y upgrade <id>'; else bad "dnf Upgrade: $OUT (rc=$RC)"; fi
run_runner -Mode UpgradeAll -Manager dnf
if [ $RC -eq 0 ] && called 'dnf -y upgrade'; then ok 'dnf UpgradeAll runs dnf -y upgrade'; else bad "dnf UpgradeAll: $OUT (rc=$RC)"; fi
new_sandbox c55lock
mk_rpm; mk_dnf
fake dnf <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "4.18.1"; exit 0 ;;
  -q)
    case "$2" in
      check-update) printf 'firefox.x86_64 127.0-1.fc40 updates\n'; exit 100 ;;
      versionlock)
        case "$3" in
          list) exit 0 ;;
          add) echo "Adding versionlock on: $4"; exit 0 ;;
          delete) echo "Removing versionlock on: $4"; exit 0 ;;
        esac
        exit 0
        ;;
    esac
    exit 0
    ;;
  -y) exit 0 ;;
esac
exit 0
EOF
printf 'firefox\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager dnf -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ]; then ok 'blacklist: dnf UpgradeAll with versionlock succeeds'; else bad "blacklist dnf: $OUT (rc=$RC)"; fi
if called 'dnf -q versionlock add firefox'; then ok 'blacklist: dnf versionlocks the excluded package'; else bad 'blacklist: dnf versionlock add missing'; fi
if called 'dnf -q versionlock delete firefox'; then ok 'blacklist: the versionlock is released afterwards'; else bad 'blacklist: the dnf versionlock was left behind'; fi
if called 'dnf -y upgrade'; then ok 'blacklist: the dnf upgrade still runs'; else bad 'blacklist: the dnf upgrade was skipped'; fi
new_sandbox c55nolock
mk_rpm
fake dnf <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  --version) echo "4.18.1"; exit 0 ;;
  -q)
    case "$2" in
      check-update) printf 'firefox.x86_64 127.0-1.fc40 updates\n'; exit 100 ;;
      versionlock) echo "No such command: versionlock" >&2; exit 1 ;;
    esac
    exit 0
    ;;
  -y) exit 0 ;;
esac
exit 0
EOF
printf 'firefox\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager dnf -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 1 ] && contains 'FAILURE'; then ok 'blacklist: a missing dnf versionlock plugin refuses the upgrade'; else bad "blacklist dnf nolock: $OUT (rc=$RC)"; fi
if ! called 'dnf -y upgrade'; then ok 'blacklist: nothing is upgraded without the versionlock plugin'; else bad 'blacklist: dnf upgraded without its exclusion mechanism'; fi

echo '== 56. pkg operations: install, upgrade-all =='
new_sandbox c56
mk_pkg
run_runner -Mode Install -PackageId pkgapp -Manager pkg
if [ $RC -eq 0 ] && called 'pkg install -y pkgapp'; then ok 'pkg Install runs pkg install -y <id> (upgrades in place)'; else bad "pkg Install: $OUT (rc=$RC)"; fi
run_runner -Mode Upgrade -PackageId pkgapp -Manager pkg
if [ $RC -eq 0 ] && called 'pkg install -y pkgapp'; then ok 'pkg Upgrade uses the same install-in-place verb'; else bad "pkg Upgrade: $OUT (rc=$RC)"; fi
run_runner -Mode UpgradeAll -Manager pkg
if [ $RC -eq 0 ] && called 'pkg upgrade -y'; then ok 'pkg UpgradeAll runs pkg upgrade -y'; else bad "pkg UpgradeAll: $OUT (rc=$RC)"; fi

echo '== 57. apk rows: installed list, pending upgrades, empty scope =='
new_sandbox c57
mk_apk
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0'; else bad "collector exit $RC"; fi
if is_single_line_json "$OUT"; then ok 'output is single-line JSON'; else bad 'output is single-line JSON'; fi
pyassert "any(r['id'] == 'musl' and r['manager'] == 'apk' and r['version'] == '1.2.4-r0' and r['available_version'] == '1.2.4-r1' and r['is_upgradable'] is True for r in rows)" 'apk row with pending repository version'
pyassert "any(r['id'] == 'busybox' and r['version'] == '1.36.1-r5' and r['available_version'] == '1.36.1-r6' and r['is_upgradable'] is True for r in rows)" 'second apk pending upgrade parsed'
pyassert "any(r['id'] == 'alpine-baselayout' and r['version'] == '3.4.3-r1' and r['is_upgradable'] is False and r['available_version'] == '' for r in rows)" 'apk package without a newer version is not upgradable'
pyassert "all(r['scope'] == '' for r in rows if r['manager'] == 'apk')" 'apk rows carry an empty scope (no machine/user distinction)'
pyassert "all(r['source'] == 'apk' for r in rows if r['manager'] == 'apk')" 'apk rows use source=apk'
pyassert "rows[0]['manager_version'] == '2.14.0' and rows[0]['manager_available'] is True and rows[0]['manager_error'] == ''" 'apk version reported without trailing punctuation, no error'
if called 'apk list --installed'; then ok 'installed set comes from apk list --installed'; else bad 'apk list --installed was used'; fi
if called "apk version -l <"; then ok 'pending upgrades come from apk version -l <'; else bad 'apk version -l < was used'; fi
if ! called 'apk update'; then ok 'the scan never runs apk update (no cache write, no root)'; else bad 'the scan ran apk update'; fi

echo '== 58. apk fallback for apk-tools < 2.11 (apk info -v) =='
new_sandbox c58
mk_apk_old
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0 with the old CLI'; else bad "collector exit $RC"; fi
pyassert "any(r['id'] == 'musl' and r['version'] == '1.1.24-r2' and r['available_version'] == '1.1.24-r3' and r['is_upgradable'] is True for r in rows)" 'apk info -v fallback still reports installed versions and upgrades'
pyassert "any(r['id'] == 'alpine-baselayout' and r['version'] == '3.2.0-r0' for r in rows)" 'fallback lists every installed package'
if called 'apk info -v'; then ok 'the fallback ran apk info -v'; else bad 'apk info -v fallback missing'; fi

echo '== 59. apk index missing: honest manager_error, never an invented version =='
new_sandbox c59
mk_apk
touch "$STATE/apk-no-index"
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'collector exits 0 without an index'; else bad "collector exit $RC"; fi
pyassert "any(r['manager'] == 'apk' and 'package index missing' in r['manager_error'] for r in rows)" 'a missing apk index is reported instead of pretending up-to-date'
pyassert "all(r['is_upgradable'] is False for r in rows if r['manager'] == 'apk')" 'no available version is invented without an index'
if [ ! -e "$CACHE/last-scan.json" ]; then ok 'the index-less scan is not cached'; else bad 'the index-less scan was cached'; fi

echo '== 60. apk absent / failing: state rows, never a scan error =='
new_sandbox c60
run_collector --no-cache
pyassert "any(r['manager'] == 'apk' and r['id'] == '' and r['manager_available'] is False and r['manager_error'] == '' for r in rows)" 'absent apk is explicitly unavailable without an error'
new_sandbox c60b
mk_apk
touch "$STATE/apk-fail"
run_collector --no-cache
if [ $RC -eq 0 ]; then ok 'a failing apk still exits 0'; else bad "failing apk exit $RC"; fi
pyassert "any(r['manager'] == 'apk' and r['manager_available'] is True and 'apk version' in r['manager_error'] for r in rows)" 'a failing apk keeps the real error on its state row'
pyassert "not any(r['is_upgradable'] for r in rows if r['manager'] == 'apk')" 'a failing apk invents no upgrade'

echo '== 61. runner apk: install, upgrade, uninstall, reinstall, upgrade-all =='
new_sandbox c61
mk_apk
run_runner -Mode Install -PackageId musl -Manager apk
if [ $RC -eq 0 ] && contains 'SUCCESS: apk Install musl'; then ok 'apk Install exits 0 with the runner summary'; else bad "apk Install: $OUT (rc=$RC)"; fi
if called 'apk add --no-interactive --no-progress musl'; then ok 'install uses apk add --no-interactive --no-progress'; else bad 'apk install command wrong'; fi
run_runner -Mode Upgrade -PackageId musl -Manager apk
if [ $RC -eq 0 ] && called 'apk add --upgrade --no-interactive --no-progress musl'; then ok 'upgrade names the package with --upgrade'; else bad "apk Upgrade: $OUT (rc=$RC)"; fi
run_runner -Mode Uninstall -PackageId musl -Manager apk
if [ $RC -eq 0 ] && called 'apk del --no-progress musl'; then ok 'uninstall uses apk del'; else bad "apk Uninstall: $OUT (rc=$RC)"; fi
run_runner -Mode Uninstall -PackageId absentpkg -Manager apk
if [ "$OUT" = 'ALREADY-ABSENT: absentpkg' ]; then ok 'uninstall of an absent apk package is ALREADY-ABSENT'; else bad "apk absent uninstall: $OUT"; fi
run_runner -Mode Reinstall -PackageId musl -Manager apk
if [ $RC -eq 0 ] && called 'apk fix musl'; then ok 'reinstall uses apk fix (no reinstall verb)'; else bad "apk Reinstall: $OUT (rc=$RC)"; fi
run_runner -Mode UpgradeAll -Manager apk
if [ $RC -eq 0 ] && called 'apk upgrade --available --no-interactive --no-progress'; then ok 'UpgradeAll uses apk upgrade --available'; else bad "apk UpgradeAll: $OUT (rc=$RC)"; fi
new_sandbox c61b
mk_apk
touch "$STATE/apk-add-fail"
run_runner -Mode Install -PackageId musl -Manager apk
if [ $RC -eq 1 ] && contains 'FAILURE'; then ok 'a failing apk install exits 1'; else bad "failing apk install: $OUT (rc=$RC)"; fi
if ! contains 'SUCCESS'; then ok 'a failing apk install never claims SUCCESS'; else bad 'failing apk install claimed SUCCESS'; fi

echo '== 62. runner apk: UpgradeAll honours the blacklist by naming packages =='
new_sandbox c62
mk_apk
printf 'musl\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apk -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'blacklist: apk UpgradeAll succeeds'; else bad "blacklist apk: $OUT (rc=$RC)"; fi
if called 'apk add --upgrade --no-interactive --no-progress busybox'; then ok 'blacklist: only the non-blacklisted upgradable package is named'; else bad 'blacklist: the allowed apk package was not upgraded'; fi
if ! called 'apk upgrade --available'; then ok 'blacklist: --available is never used while a blacklist exists'; else bad 'blacklist: apk upgraded everything'; fi
if ! called 'apk add --upgrade --no-interactive --no-progress musl'; then ok 'blacklist: the blacklisted apk package is never named'; else bad 'blacklist: the blacklisted apk package was upgraded'; fi
new_sandbox c62all
mk_apk
printf 'musl\nbusybox\n' >"$SB/policy.txt"
run_runner -Mode UpgradeAll -Manager apk -UpgradePolicyFile "$SB/policy.txt"
if [ $RC -eq 0 ] && contains 'SUCCESS'; then ok 'blacklist: all-blacklisted apk UpgradeAll succeeds without work'; else bad "blacklist all apk: $OUT (rc=$RC)"; fi
if ! called 'apk upgrade --available' && ! called 'apk add --upgrade'; then ok 'blacklist: nothing is upgraded when everything is blacklisted'; else bad 'blacklist: apk upgraded although everything is blacklisted'; fi

echo '== 63. the Linux runner rejects Windows-only providers =='
new_sandbox c63
mk_apk
run_runner -Mode Install -PackageId musl -Manager choco
if [ $RC -eq 1 ]; then ok 'the Linux runner rejects -Manager choco'; else bad "Linux runner accepted -Manager choco (rc=$RC)"; fi
if contains 'invalid -Manager'; then ok 'the rejection names the valid managers'; else bad 'no invalid -Manager diagnosis'; fi

# ----------------------------------------------- quick scan script contract
# The scan script must always say something: the deployment engine reports a
# silent command as "Unknown error: No output", which hid the real cause (a
# machine without any supported package manager produced exactly that).
SCAN_SCRIPT="$ROOT/pkgmgr/backend/pkgmgr/scripts/linux/pkgmgr-scan.sh"
if [ -f "$SCAN_SCRIPT" ]; then
  out=$(bash "$SCAN_SCRIPT" 2>&1); rc=$?
  case "$out" in
    *"pkgmgr-scan: starting"*) ok 'quick scan: announces its start on stdout' ;;
    *) bad "quick scan start line: $out" ;;
  esac
  if [ $rc -ne 0 ]; then ok 'quick scan: no token fails instead of running blind'; else bad 'quick scan: no token exited 0'; fi
  case "$out" in
    *"pkgmgr-scan: failed:"*) ok 'quick scan: a failure names its reason' ;;
    *) bad "quick scan failure text: $out" ;;
  esac

  LONE="$WORK/scan-lone"
  mkdir -p "$LONE"
  cp "$SCAN_SCRIPT" "$LONE/pkgmgr-scan.sh"
  out=$(bash "$LONE/pkgmgr-scan.sh" --token deadbeef 2>&1); rc=$?
  case "$out" in
    *"collector not found"*) ok 'quick scan: a missing collector is reported, never silent' ;;
    *) bad "quick scan missing collector: $out" ;;
  esac
  if [ $rc -ne 0 ]; then ok 'quick scan: missing collector fails'; else bad 'quick scan: missing collector exited 0'; fi
else
  bad 'quick scan script is missing from the tree'
fi

# -------------------------------------------------------------------- summary
echo
echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
