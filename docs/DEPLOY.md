# Production deployment (extension only)

The winget extension is **self-contained**: this is how you install it on an
existing OCS Inventory **3.x** production server. No core file is modified,
nothing of the OCS server itself is redeployed.

## 0. Requirements

- OCS Inventory 3.x backend + frontend, running (gunicorn/nginx or similar).
- PostgreSQL credentials of that server (extension migrations add tables).
- Python venv used by the backend (`/opt/venv` in this example).

## 1. Build the release artifact (on your workstation)

```bash
./release.sh            # -> dist/ocs-winget-extension-<version>.tar.gz
```

The tarball contains only `winget/` (backend + frontend + scripts + docs).

## 2. Install the backend part

```bash
tar xzf ocs-winget-extension-*.tar.gz -C /tmp
cp -r /tmp/winget/backend/winget /opt/ocs-backend/extensions/winget
```

Enroll through the documented extension flow (as done on your test rig):

```bash
cd /opt/ocs-backend
/opt/venv/bin/python manage.py migrate            # runs extension migrations
/opt/venv/bin/python manage.py winget_setup       # template section + settings
/opt/venv/bin/python manage.py winget_refresh_index   # optional: search index
```

(If your server's extension management is UI-driven — Extensions → Install —
upload the tarball there instead; both paths work, the folder layout is the
same.)

## 3. Install the frontend part

```bash
cp -r /tmp/winget/frontend/winget /var/www/ocsfrontend/public/extensions/winget
```

(For a built SPA deployment, re-run the frontend build or copy into the
served static tree — the module is plain JS, no build step of its own.)

Reload the console; the "Winget" menu entry appears, permission-gated on
`winget.view_wingetpackage`.

## 4. Scheduler (production must-have)

The core `automation` runner executes the extension's scheduled task
(ingestion sweep + automatic upgrades). Add a cron entry on the server:

```cron
*/5 * * * *  cd /opt/ocs-backend && /opt/venv/bin/python manage.py automation >> /var/log/ocs-winget-automation.log 2>&1
```

Optionally run the package cleanup nightly if you do not use the
extension's automation (otherwise each automation run cleans up itself):

```cron
30 3 * * *   cd /opt/ocs-backend && /opt/venv/bin/python manage.py winget_cleanup >> /var/log/ocs-winget-cleanup.log 2>&1
```

Optionally refresh the winget search index weekly:

```cron
0 4 * * 0   cd /opt/ocs-backend && /opt/venv/bin/python manage.py winget_refresh_index >> /var/log/ocs-winget-index.log 2>&1
```

## 5. Roll out the agents

```bash
cd /opt/ocs-backend && /opt/venv/bin/python manage.py winget_rollout \
    --url https://ocs.example.com --username agent-svc
```

Distribute the generated `winget-rollout/` bundle via GPO startup script,
Intune or Ansible (see the bundle's `README-ROLLOUT.md`). Use
`--certificate` for HTTPS with a custom CA. Note: agent MSI releases start
at **3.1.0** (3.0.0 shipped only an .exe).

## 6. Permissions

Create a dedicated API user for the agents (least privilege) and grant
console users the `winget.*` permissions per role
(see `winget/README.md` → Permissions).

## 7. Removal

Disable/uninstall the extension through the same flow used for install;
its tables are removed by the extension uninstall mechanism, and the
frontend folder can simply be deleted.
