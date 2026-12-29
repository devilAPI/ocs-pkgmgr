#!/bin/bash
# pkgmgr quick scan - refresh package data without a full inventory.
#
# Runs the staged pkgmgr collector (apt/pacman/flatpak/snap/dnf/pkg/brew) and
# POSTs the rows to <ocs-server>/pkgmgr/scan/ together with this machine's name
# and agent serial.  The server ingests them exactly like an inventory section,
# so installed packages, pending upgrades and "last scan" refresh without a
# reboot and without a full inventory run.
#
# Usage: pkgmgr-scan.sh --token <token> [--url <ocs-server-url>]
# Exit:  0 posted · 1 collector or post failed · 2 usage error
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COLLECTOR="$SCRIPT_DIR/collector.sh"
TOKEN="${PKGMGR_SCAN_TOKEN:-}"
SERVER_URL=""
TIMEOUT=120

usage() {
  echo "usage: $0 --token <token> [--url <ocs-server-url>]" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --token) [ $# -ge 2 ] || usage; TOKEN=$2; shift 2 ;;
    --url) [ $# -ge 2 ] || usage; SERVER_URL=$2; shift 2 ;;
    --timeout) [ $# -ge 2 ] || usage; TIMEOUT=$2; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

# Always announce the start: a silent command is reported by the deployment
# engine as "Unknown error: No output", which hid the real cause.
echo "pkgmgr-scan: starting on $(uname -n 2>/dev/null || echo 'unknown host')"
[ -n "$TOKEN" ] || { echo "pkgmgr-scan: failed: no scan token supplied; refusing to run"; exit 1; }
[ -x "$COLLECTOR" ] || [ -f "$COLLECTOR" ] || {
  echo "pkgmgr-scan: failed: collector not found at $COLLECTOR - the pkgmgr bootstrap or an earlier quick scan must stage it"
  exit 1
}

AGENT_DIR="${OCS_AGENT_DIR:-/etc/ocsinventory-agent}"
if [ -z "$SERVER_URL" ] && [ -f "$AGENT_DIR/config.json" ]; then
  SERVER_URL=$(sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$AGENT_DIR/config.json" | head -n1)
fi
if [ -z "$SERVER_URL" ]; then
  echo "pkgmgr-scan: failed: no OCS server URL found in $AGENT_DIR/config.json"
  exit 1
fi
ENDPOINT="${SERVER_URL%/}/pkgmgr/scan/"

SERIAL=""
if [ -f "$AGENT_DIR/serialNumber.json" ]; then
  SERIAL=$(sed -n 's/.*"serial"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$AGENT_DIR/serialNumber.json" | head -n1)
fi
MACHINE_NAME=$(uname -n)
[ -n "$MACHINE_NAME" ] || { echo "pkgmgr-scan: failed: cannot determine this machine name"; exit 1; }

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/pkgmgr-scan.XXXXXX") || exit 1
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT INT TERM

if ! runuser_out=$(timeout "$TIMEOUT" /bin/bash "$COLLECTOR" 2>"$WORKDIR/collector.err"); then
  head_txt=$(head -c 300 "$WORKDIR/collector.err" 2>/dev/null | tr '\n' ' ')
  echo "pkgmgr-scan: failed: collector failed: $head_txt"
  exit 1
fi
printf '%s' "$runuser_out" > "$WORKDIR/rows.json"
if [ ! -s "$WORKDIR/rows.json" ]; then
  echo "pkgmgr-scan: failed: collector produced no output (no supported package manager, or the collector failed to start)"
  exit 1
fi

# Build the request body without shell quoting games: prefer python3, fall back
# to jq, and finally to awk string escaping.
build_body() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$WORKDIR/rows.json" "$MACHINE_NAME" "$SERIAL" <<'PY'
import json, sys
rows_path, name, serial = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    rows = json.load(open(rows_path, encoding="utf-8"))
except Exception:
    rows = []
if not isinstance(rows, list):
    rows = [rows]
json.dump({"name": name, "serial": serial, "rows": rows}, sys.stdout)
PY
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    jq -n --arg name "$MACHINE_NAME" --arg serial "$SERIAL" \
      --slurpfile rows "$WORKDIR/rows.json" \
      '{name: $name, serial: $serial, rows: $rows[0]}'
    return 0
  fi
  return 1
}

if ! build_body > "$WORKDIR/body.json" || [ ! -s "$WORKDIR/body.json" ]; then
  echo "pkgmgr-scan: failed: cannot build the request body (needs python3 or jq)"
  exit 1
fi

ROW_COUNT=$(grep -o '"id"' "$WORKDIR/rows.json" 2>/dev/null | wc -l | tr -d ' ')
if [ "$ROW_COUNT" = "0" ]; then
  echo "pkgmgr-scan: failed: collector returned no package rows for this machine"
  exit 1
fi
if command -v curl >/dev/null 2>&1; then
  STATUS=$(curl -sS -o "$WORKDIR/resp.txt" -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    -H "X-PkgMgr-Scan-Token: $TOKEN" \
    --max-time "$TIMEOUT" --data-binary "@$WORKDIR/body.json" "$ENDPOINT" 2>"$WORKDIR/curl.err")
  rc=$?
elif command -v wget >/dev/null 2>&1; then
  wget -q -O "$WORKDIR/resp.txt" --header 'Content-Type: application/json' \
    --header "X-PkgMgr-Scan-Token: $TOKEN" --post-file="$WORKDIR/body.json" "$ENDPOINT"
  rc=$?
  STATUS=$([ $rc -eq 0 ] && echo 200 || echo 0)
else
  echo "pkgmgr-scan: failed: neither curl nor wget is available"
  exit 1
fi

if [ $rc -ne 0 ] || [ "$STATUS" != "200" ]; then
  err=$(head -c 300 "$WORKDIR/resp.txt" 2>/dev/null | tr '\n' ' ')
  [ -n "$err" ] || err=$(head -c 300 "$WORKDIR/curl.err" 2>/dev/null | tr '\n' ' ')
  echo "pkgmgr-scan: failed: POST $ENDPOINT failed (status $STATUS): $err"
  exit 1
fi

resp=$(head -c 300 "$WORKDIR/resp.txt" 2>/dev/null | tr '\n' ' ')
echo "pkgmgr-scan: posted $ROW_COUNT row(s) to $ENDPOINT -> $resp"
exit 0
