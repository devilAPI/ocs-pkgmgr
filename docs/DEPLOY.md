# Production deployment (pkgmgr extension only)

The pkgmgr extension is **self-contained**: this is how you install it on an
existing OCS Inventory **3.x** production server. No core file is modified,
nothing of the OCS server itself is redeployed.

## 0. Requirements

- OCS Inventory 3.x backend + console, running (gunicorn/nginx or similar).
- PostgreSQL credentials of that server (the extension adds its own tables).
- Python venv used by the backend (`/opt/venv` in this example).
- A user with Django model permissions of the extension's models for API use.

## 1. Build the release artifact (on your workstation)

```bash
./release.sh          # -> dist/ocs-pkgmgr-extension-<version>.tar.gz
```

The tarball contains only `pkgmgr/` (backend + frontend + README).

## 2. Install the backend part

```bash
tar xzf dist/ocs-pkgmgr-extension-*.tar.gz -C /tmp
cp -r /tmp/pkgmgr/backend/pkgmgr /opt/ocs-backend/extensions/pkgmgr
```

Enroll through the documented extension lifecycle (the same actions the
web UI's Extensions page performs):

```bash
cd /opt/ocs-backend
/opt/venv/bin/python manage.py extensions install pkgmgr   # registers + migrates
/opt/venv/bin/python manage.py extensions enable pkgmgr
/opt/venv/bin/python manage.py pkgmgr_setup               # template sections + scheduler row
```

Then restart the application server so the new app is loaded.

`pkgmgr_setup` attaches the inventory template sections ("PkgMgr WIN/LIN/MAC")
to the core OS templates — it never creates templates of its own. Without it
the extension runs but no agent reports package data. Optional:

```bash
/opt/venv/bin/python manage.py pkgmgr_setup --assign-to-group 1   # collector bootstrap packages
/opt/venv/bin/python manage.py pkgmgr_refresh_index               # search indexes (winget + brew)
```

## 3. Install the frontend part

```bash
cp -r /tmp/pkgmgr/frontend/pkgmgr /var/www/ocsfrontend/public/extensions/pkgmgr
```

Reload the console; a top-level **PkgMgr** menu entry appears
(permission-gated on `pkgmgr.view_pkgpackage`).

## 4. Permissions

Grant the extension's Django model permissions (`pkgmgr_*` on PkgPackage,
PkgJob, PkgSettings, ...) to the roles that should use it. Read the scope
note in `pkgmgr/README.md` §Permissions first: job permissions equal
fleet-wide software installation rights.

## 5. Scheduled maintenance (optional)

The auto-upgrade schedule runs as a core **Automated action** row —
`pkgmgr_setup` and every Settings save keep it in sync; no extra cron is
needed for it. Housekeeping that is not covered by the platform scheduler:

```cron
30 3 * * *   cd /opt/ocs-backend && /opt/venv/bin/python manage.py pkgmgr_cleanup >> /var/log/ocs-pkgmgr-cleanup.log 2>&1
0  4 * * 0   cd /opt/ocs-backend && /opt/venv/bin/python manage.py pkgmgr_refresh_index >> /var/log/ocs-pkgmgr-index.log 2>&1
```

## 6. Agent fleet rollout (optional)

`pkgmgr_rollout` builds a self-contained bundle for Windows/Linux machines:
the official agent MSI + `install-windows.ps1` (silent `msiexec /qn` with
the official `OCS_*` properties, reboot-3010 handling) and the Linux deb
tar.xz + `install-linux.sh`, all provider collector/runner scripts,
`SHA256SUMS` + `MANIFEST.json` (per-archive verification status) and
`README-ROLLOUT.md`. Every downloaded archive is verified against the
publisher digest from the GitHub release API before any installer script
is generated; both generated installers re-verify before changing
anything on the target. macOS gets provider scripts only (brew, beta,
untested) - no macOS agent archive is bundled.

```bash
cd /opt/ocs-backend && /opt/venv/bin/python manage.py pkgmgr_rollout \
    --url https://ocs.example.com --username agent-api-user
# password read from $OCS_AGENT_PW at deployment time, never bundled
```

Distribute the generated rollout bundle via GPO startup script, Intune,
SSH configuration management, etc. Details: `pkgmgr/README.md` §Agent
fleet rollout.

## 7. Updating / removing

- **Update**: replace `extensions/pkgmgr` with the new tarball contents, run
  `manage.py extensions apply-migrations pkgmgr`, restart the server, copy
  the frontend files again.
- **Remove**: `manage.py extensions uninstall pkgmgr` (add `--erase-data` to
  also drop the extension's tables), remove the frontend folder.
