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
the extension runs but no agent reports package data. The WIN section invokes
the combined `pkgmgr-collector.ps1` wrapper (winget + WSL2 brew); the
bootstrap packages stage both collectors, both runners and the wrapper on
Windows (`collector.sh`/`runner.sh` on Linux, `brew-collector.sh`/
`brew-runner.sh` on macOS). Optional:

```bash
/opt/venv/bin/python manage.py pkgmgr_setup --assign-to-group 1   # collector bootstrap packages
/opt/venv/bin/python manage.py pkgmgr_refresh_index               # winget search index
```

(The brew search index is refreshed from the Settings tab — that API call
refreshes both the winget and the brew index; the management command above
refreshes the winget index only.)

`pkgmgr_setup` **reconciles** existing bootstrap actions/files: unchanged
successful Results are preserved and only real content/action changes
re-arm the affected Results. When upgrading script content, use the safe
flow — stage first, verify, then switch:

```bash
/opt/venv/bin/python manage.py pkgmgr_setup --bootstrap-only --assign-to-group 1
# wait until the bootstrap Results are successful on the target machines
/opt/venv/bin/python manage.py pkgmgr_setup --assign-to-group 1
```

On Windows, the bootstrap validates the staging tree before changing it
and applies explicit .NET ACLs recursively. Only SYSTEM, Administrators
and the agent identity receive full control; inherited Users write access
is removed. After a script upgrade, verify both the bootstrap Result and
the collector output before enabling the new template. A forced ingestion
check for one asset is:

```bash
/opt/venv/bin/python manage.py pkgmgr_ingest --asset <id> --force
```

The Windows collectors use separate winget/Brew cache files and bounded
UTF-8/UTF-16 decoding. A WSL error or ambiguous winget scope must not
produce NUL-filled JSON or discard otherwise valid inventory rows.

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

### Assigning the collector bootstrap

- `manage.py pkgmgr_setup --bootstrap-only --assign-to-group <id>` assigns
  the collector bootstrap packages to one machine group.
- `manage.py pkgmgr_setup --bootstrap-only --assign-to-all` assigns them to
  **every OS-matching asset** — deliberately explicit, since it pushes
  executable scripts through the deployment engine.
- **New agents are covered automatically**: the hourly
  `pkgmgrInventoryIngest` task reconciles the bootstrap packages against
  all assets after every ingest, so machines that join the fleet later
  receive the collectors without any manual step. The reconcile is
  idempotent — existing successful Results are never reset.

## 6. Agent fleet rollout (optional)

`pkgmgr_rollout` builds a self-contained bundle for Windows/Linux machines:
the official agent MSI + `install-windows.ps1` (silent `msiexec /qn` with
the official `OCS_*` properties, reboot-3010 handling) and the Linux deb
tar.xz + `install-linux.sh`, all provider collector/runner scripts,
`SHA256SUMS` + `MANIFEST.json` (per-archive verification status) and
`README-ROLLOUT.md`. Every downloaded archive is verified against the
publisher digest from the GitHub release API before any installer script
is generated; both generated installers re-verify before changing
anything on the target. macOS gets provider scripts only (brew, not yet
verified on real hardware): no macOS agent archive is bundled — deliberately, even though
upstream publishes a macOS agent asset; install the agent manually on
macOS.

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
  the frontend files again, then run `manage.py pkgmgr_setup` — it
  reconciles the bootstrap packages (unchanged successful Results are
  preserved; only real script/action changes re-arm affected Results). If
  the collector/runner scripts changed, use the safe flow from §2:
  `pkgmgr_setup --bootstrap-only --assign-to-group <id>`, wait for
  successful bootstrap Results, then a normal `pkgmgr_setup` to switch
  templates/schedulers.
- **Remove**: `manage.py extensions uninstall pkgmgr` (add `--erase-data` to
  also drop the extension's tables), remove the frontend folder.

## install.sh live-system behavior (production-review pass)

- `--restart` only restarts units it can prove belong to this backend:
  a system-wide `/usr/bin/python3` never counts as ownership evidence,
  and unit-name matching is word-boundary scoped (`docs.service` etc. do
  not match).
- Backups default to a sibling directory of the extensions dir (survives
  tmpfs/reboot cleanup); `/tmp` is only a warned fallback.
- Ctrl-C / SIGTERM / SIGHUP trigger the same rollback as a failure;
  backend and frontend files are staged inside the target tree and
  swapped with an atomic rename, so a live worker never imports a
  half-written module.
- A rerun after a crash mid-upgrade detects the still-enrolled
  extension and takes the `apply-migrations` path; downgrade attempts
  fail with the captured migration output instead of guessing.
- Non-systemd hosts (docker, supervisord, sysv) get an explicit "no
  services were restarted — restart manually" warning.

---

## Live-install caveats and their fixes (field notes from a real apt install)

These were all hit (and fixed) while installing into a production-style
Debian host running the official `ocsinventory-server` 3.1.0 apt packages
(backend `/usr/share/ocsinventory-backend`, venv `/usr/lib/ocsinventory-backend/venv`,
built-SPA console `/usr/share/ocsinventory-frontend`, DB env in
`/usr/share/ocsinventory-backend/.env`). Recorded so the next
non-standard layout is debuggable in minutes instead of a round trip.

### 1. Route smoke check failed on a healthy install

**Symptom:** `pkgmgr routes are not mounted/reversible` listing
`pkginstalled-detail`, `pkgjob-refresh`, ... — the installer rolled back
a perfectly good install.
**Cause:** the fail-closed smoke check called `reverse(name)` **without
arguments**; detail and detail-action routes need a `pk` and can never
reverse bare, so they were reported missing.
**Fix:** the check now tries `reverse(name)`, then with
`kwargs={"pk": 1}`, then `args=[1]`. Only a name absent from the
resolver, or a non-`NoReverseMatch` exception, fails the install.

### 2. Backend Python not found

**Symptom:** `ERROR: backend Python not found` on a box where the
backend clearly worked (step 1 and 3 succeeded).
**Cause:** four compounding gaps:
- the Debian package keeps its venv at `/usr/lib/ocsinventory-backend/venv`
  — none of the previous candidate paths covered `/usr/lib/*/venv`;
- `manage.py` uses an **env-style shebang** (`#!/usr/bin/env python3`),
  which the shebang probe rejected as "the literal `/usr/bin/env` binary";
- the system `python3` had no Django at all, so the last fallback was
  never going to succeed;
- a transient `pgrep` match vanished between the process scan and the
  `/proc/<pid>/cmdline` read, and under `set -e` that **crashed** step 2
  (`unexpected failure in step python discovery`).
**Fix:** discovery order is now: running-server cmdline → manage.py
shebang (direct **and** `env`-style, options like `-S` skipped) → venv
candidates beside the backend and under `/opt`, `/srv`, `/usr/share` and
**`/usr/lib/*/venv`** → bounded `pyvenv.cfg` sweep → system `python3`.
Every candidate is only accepted if it can `import django`. Vanished
PIDs are skipped (`[ -r /proc/<pid>/cmdline ] || continue`), and the
not-found error now **lists what was tried** plus the shebang as a hint.

### 3. DB env is required early

**Symptom:** `unexpected failure in step settings discovery` before
anything was written.
**Cause:** reading `settings.EXTENSIONS_DIR` needs the DB credentials;
on the apt host they live in `/usr/share/ocsinventory-backend/.env`,
not in the installer's environment.
**Fix/workaround:** pass `--env-file /usr/share/ocsinventory-backend/.env`.
The rollback left the system untouched — the failure happened before
any write, exactly as designed.

### 4. Console not found on the built-SPA (apt) layout

**Symptom:** `console extensions folder not found`, and even an
explicit `--console /usr/share/ocsinventory-frontend` was rejected
("has no public/extensions/").
**Cause:** the apt console is a **pre-built SPA** — its extensions
folder is `/usr/share/ocsinventory-frontend/extensions` **directly**
(no `public/` wrapper; a `.gitkeep` inside marks it as the deployment
target). The installer only knew the dev-repo layout
(`<console>/public/extensions`).
**Fix:** auto-discovery now also globs `*/extensions` under the
discovery roots, and `--console` accepts three forms: the console root
(dev layout), the console root (built-SPA layout), or the extensions
folder itself.

### General lessons baked into the installer

- Every discovery step fails **closed** with a message naming what was
  tried, before a single file is written — all four issues above were
  recoverable with a `git pull` + rerun.
- The upgrade path (install over an existing pkgmgr) is the normal
  supported path: backup → staged atomic swap → `apply-migrations` →
  re-`pkgmgr_setup` → smoke checks, with rollback on any failure.
- After an install on a built-SPA console, **reload the web server**
  (and possibly clear the browser cache). Interactive runs are now
  **asked** whether to restart the verified units right after the
  install (answering `y` restarts only units that demonstrably belong
  to this backend); unattended `--yes` runs never restart without an
  explicit `--restart` / `--restart-unit`.
