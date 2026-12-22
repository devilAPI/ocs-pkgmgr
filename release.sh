#!/usr/bin/env bash
# Build a release tarball containing ONLY the winget extension
# (backend + frontend + scripts + docs). No vendor/, no test rig files.
set -euo pipefail

VERSION=$(python3 -c "import json;print(json.load(open('winget/backend/winget/extension.json'))['version'])")
OUT="dist/ocs-winget-extension-${VERSION}.tar.gz"

mkdir -p dist
tar czf "$OUT" \
    --exclude='__pycache__' \
    --exclude='*.pyc' \
    --exclude='node_modules' \
    winget/README.md \
    winget/backend \
    winget/frontend \
    docs/AGENT.md docs/FINDINGS.md docs/DEPLOY.md

echo "built $OUT"
tar tzf "$OUT" | head -20
