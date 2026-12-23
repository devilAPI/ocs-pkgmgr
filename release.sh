#!/usr/bin/env bash
# Build release tarballs containing ONLY the extensions
# (backend + frontend + scripts + docs). No vendor/, no test rig files.
set -euo pipefail

mkdir -p dist

build() {
    local name="$1"
    shift
    local version
    version=$(python3 -c "import json;print(json.load(open('${name}/backend/${name}/extension.json'))['version'])")
    local out="dist/ocs-${name}-extension-${version}.tar.gz"
    tar czf "$out" \
        --exclude='__pycache__' \
        --exclude='*.pyc' \
        --exclude='node_modules' \
        "${name}/README.md" \
        "${name}/backend" \
        "${name}/frontend" \
        "$@"
    echo "built $out"
    tar tzf "$out" | head -5 || true
}

build winget docs/AGENT.md docs/FINDINGS.md docs/DEPLOY.md
build pkgmgr
