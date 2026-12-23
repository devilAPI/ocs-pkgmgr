#!/usr/bin/env bash
# Build release tarballs containing ONLY the extensions
# (backend + frontend + scripts + docs). No vendor/, no test rig files.
#
# Artifacts are written ATOMICALLY (temp file in dist/ + rename, so a
# failed build never leaves a partial tarball at the final path) and every
# tarball gets a SHA256 checksum file (also written atomically).
set -euo pipefail

command -v sha256sum >/dev/null 2>&1 || { echo "sha256sum not found" >&2; exit 1; }

mkdir -p dist

TMP_FILES=()
cleanup() {
  local f
  for f in ${TMP_FILES[@]+"${TMP_FILES[@]}"}; do
    [ -n "$f" ] && rm -f "$f" 2>/dev/null
  done
}
trap cleanup EXIT

build() {
    local name="$1"
    shift
    local version
    version=$(python3 -c "import json;print(json.load(open('${name}/backend/${name}/extension.json'))['version'])")
    local out="dist/ocs-${name}-extension-${version}.tar.gz"
    local tmp
    tmp=$(mktemp "dist/.ocs-${name}-extension-XXXXXX.tar.gz")
    TMP_FILES+=("$tmp")
    tar czf "$tmp" \
        --exclude='__pycache__' \
        --exclude='*.pyc' \
        --exclude='node_modules' \
        "${name}/README.md" \
        "${name}/backend" \
        "${name}/frontend" \
        install.sh \
        "$@"
    # atomic publish: rename only after the tarball is complete
    mv -f "$tmp" "$out"
    echo "built $out"
    tar tzf "$out" | head -5 || true
    # SHA256 checksum, also written atomically
    local sum_tmp
    sum_tmp=$(mktemp "dist/.ocs-${name}-sha256-XXXXXX")
    TMP_FILES+=("$sum_tmp")
    ( cd dist && sha256sum "ocs-${name}-extension-${version}.tar.gz" ) > "$sum_tmp"
    mv -f "$sum_tmp" "$out.sha256"
    echo "wrote $out.sha256"
}


build pkgmgr
