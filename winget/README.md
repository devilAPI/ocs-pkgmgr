# Winget extension for OCS Inventory 3.0

Winget inventory, deployment, update management and automation for
OCS Inventory **3.0** (Backend/Frontend Rework). Self-contained extension:
Django `backend/` app + Vue `frontend/` module. **No core file is modified.**

## Features

- **Inventory** — winget-known installed packages and pending upgrades per
  machine, collected through the v3 **Template system** (a PowerShell section
  named `Winget` with JSON output — the Dart agent runs it at every inventory,
  no agent fork needed).
- **Deployment** — search the (locally refreshed) winget catalog or enter a
  PackageId, then deploy to a machine, a tag (asset group), or a union of
  multiple tags. Everything goes through the v3 **deployment engine**:
  one generated package (STORE runner + COMMAND invoke) with one Result
  (assignment) per target machine, machine set snapshotted at trigger time.
- **Update management** — one-click "Upgrade all (winget)" per machine
  (machine detail slot), per tag / multi-tag (Winget page target picker),
  per-row upgrades for single packages.
- **Automation** — its own **Schedule** tab: hourly/daily/weekly/monthly
  recurrence, day of week/month, scope (tag / multi-tag), "Run now" button,
  last-run status and optional **email-on-failure** notifications
  (uses the server's SMTP configuration). Scheduled runs go through the
  v3 **automation scheduler** (`manage.py automation`); this is the v3
  replacement of the v2 scheduledTasks PHP plugin.
- **Analytics** — Dashboard with apexcharts pies; clicking the
  "updates missing" slice drills down to the affected machines with
  per-machine pending-upgrade counts and an "Upgrade all" button.
- **Process handling** — per-package `close_before_install` flag +
  `process_list` (e.g. `PDF24`, `ms-teams`); jobs covering flagged packages
  close those processes first (graceful close, grace period, then stop) and
  the confirmation modal names the processes.

## Requirements

- OCS Inventory 3.0.0+ (Server Backend Rework + Server Frontend Rework)
- Windows agents with the v3 Dart agent; winget (App Installer) optional —
  machines without winget report as unavailable and inventory is unaffected.

## Installation

### Backend

```bash
cp -r backend/winget /path/to/ocsinventory-backend/extensions/
python manage.py extensions install winget
python manage.py extensions enable winget
# restart the application server
```

Then provision the template section, collector bootstrap package and
automation row:

```bash
python manage.py winget_setup                    # template section + scheduler row
python manage.py winget_setup --assign-to-group 1 # optional: rollout the collector
python manage.py winget_refresh_index             # optional: package search index
```

### Frontend

```bash
cp -r frontend/winget /path/to/ocsinventory-frontend/public/extensions/
```

Reload the console; a top-level "Winget" menu entry appears
(permission-gated on `winget_view_wingetpackage`).

## Permissions

Standard Django model permissions of the extension's models are enforced
(`DefaultModelPermissions`):

- `winget.view_wingetpackage` — see the Winget page
- `winget.view_wingetinstalled` / `winget.view_wingetmachinestate` — inventory data
- `winget.add_wingetjob` — trigger installs/upgrades
- `winget.change_wingetsettings` — settings tab

## Agent fleet rollout (GPO / Intune / Ansible)

Roll the OCS v3 agent + winget collector out to Windows fleets with one
command on the server:

```bash
python manage.py winget_rollout --url https://ocs.example.com --username agent-svc \
    [--certificate C:\path\ca.pem] [--tag workstations] [--agent-version 3.1.0]
```

It produces a self-contained `winget-rollout/` bundle: the official agent
MSI (3.1.0+ ships an MSI), the collector/runner scripts, a staging `.cmd`,
a one-shot `install-agent.cmd` (silent `msiexec` with the `OCS_*`
properties; the password is read from the `OCS_AGENT_PW` environment
variable at deploy time, never stored in the bundle), an Ansible playbook
and a `README-ROLLOUT.md` with GPO / Intune / Ansible instructions.
Share the bundle and deploy it — every machine then reports winget
inventory through the template section on its first scan.

## Compatibility statement (v2 scheduledTasks)

The v2 [scheduledTasks](https://github.com/PluginsOCSInventory-NG/scheduledTasks)
plugin is a PHP plugin for OCS 2.x and cannot run on v3. This extension's
scheduled mode is the v3-native replacement; do not reuse the v2 plugin's
agent scripts.

## Known limitations

- A bulk action on the core machine **list** pages is not possible without
  core patches: the plugin API has no `registerBulkAction` and the
  machine-list extension slot is commented out in core. Use the Winget
  page target picker (machine / tag / multi-tag) or the machine detail
  section instead.

- `DeploymentAction.command` is limited to 200 chars by the core model;
  the runner script path/arguments are kept minimal for this reason.
- The automation runner imports tasks from the core `automation.tasks`
  package; this extension registers its task class at runtime in
  `AppConfig.ready()` (see `docs/FINDINGS.md` (d)) — no core file is touched.
- Server-side winget search uses a locally refreshed JSON index (winget can
  only search on clients). `winget_refresh_index` downloads a community
  export (custom `--url` possible) and writes it to `MEDIA_ROOT/winget/`
  (a legacy `scripts/` location is still read as fallback).

## Package retention / cleanup

Every winget job creates one deployment package (one Result row per target
machine) so each job's status aggregates independently - without cleanup
these accumulate in the deployment list forever. The extension cleans up
after itself:

- `WingetSettings.package_retention_days` (default 14, Settings tab):
  winget-generated packages **and** their jobs are deleted once they are
  older than the retention and the job is in a terminal state
  (done / failed / partial). Running jobs are never touched.
- The cleanup runs automatically **at the end of every auto-upgrade run**.
- Manual / on-demand: `python manage.py winget_cleanup [--retention-days N]
  [--dry-run]` (e.g. from cron if the automation is disabled).
- Orphaned winget-named packages (no job row, e.g. from older installs) and
  orphaned script file entries are collected as well. Packages created
  manually in the deployment UI are never touched.
- Packages are **not** reused across jobs: each job needs its own Result
  rows for correct status aggregation, and the core deletes a package's
  files with it (see Failsafes). Retention keeps the count bounded instead.

## Failsafes

- Package ids and close-process names are validated (`^[A-Za-z0-9._-]+$`)
  at write time (catalog) and again when the runner command is built - no
  shell metacharacters ever reach the agent's EXEC command line.
- Job creation never leaves a job stuck in `pending`: package build errors
  mark the job `failed` with the reason in `result_summary` and return a
  clean 400/500 to the caller (retry supported).
- Every winget invocation (collector and runner) is bounded by a timeout
  (`Start-Process` + `WaitForExit`, kill on expiry; exit code 124 -> failure
  with a clear log message). The runner purges its action logs older than
  `log_retention_days` (validated >= 1 server-side; negative values are
  rejected, and the runner params carry ValidateRange bounds).
- The automation task builds packages in chunks of 500 targets, calls the
  stale-row prune, and marks only the failing chunk's job failed - it never
  raises into the scheduler.
- Each generated package owns its runner script file entry (no sharing:
  the core deletes a package's files with it); entries orphaned by failed
  builds are garbage-collected on the next job, so media stays bounded.
