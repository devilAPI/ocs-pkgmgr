# PkgMgr extension for OCS Inventory 3.0

Unified package-manager inventory, deployment, update management and
automation for OCS Inventory **3.0** (Backend/Frontend Rework). One
extension, multiple **providers**:

| Provider | OS | Status | Runner |
|---|---|---|---|
| winget | Windows | stable | PowerShell (`winget-collector.ps1` / `winget-runner.ps1`) |
| apt | Debian/Ubuntu | stable | bash (`collector.sh` / `runner.sh`) |
| pacman + yay | Arch | stable | bash (`collector.sh` / `runner.sh`) |
| flatpak | Linux | stable | bash (`collector.sh` / `runner.sh`) |
| snap | Linux | stable | bash (`collector.sh` / `runner.sh`) |
| dnf | Fedora/RHEL | beta | bash (`collector.sh` / `runner.sh`) |
| pkg | FreeBSD | beta | bash (`collector.sh` / `runner.sh`) |
| brew (formulae + casks) | Linux (Linuxbrew) + macOS | beta | bash (`collector.sh`/`runner.sh` on Linux, `brew-collector.sh`/`brew-runner.sh` on macOS) |

Self-contained extension: Django `backend/` app + Vue `frontend/` module.
**No core file is modified.** All providers share the same jobs, Schedule
tab, Dashboard (with per-package-manager pie split), retention cleanup,
rollout and Settings.

## Features

- **Inventory** — installed packages and pending upgrades per machine per
  package manager, collected through the v3 **Template system**. The
  extension attaches JSON sections to the core OS templates:
  `PkgMgr WIN` (all Windows templates), `PkgMgr LIN` (Debian- and
  RHEL-based Linux templates — the collector auto-detects apt, pacman,
  flatpak, snap, dnf, pkg on the machine), `PkgMgr MAC` (macOS / brew).
  The Dart agent runs them at every inventory — no agent fork needed.
- **Deployment** — install any package id to a machine, a tag (asset
  group), or a union of multiple tags, through the v3 **deployment
  engine**. Mixed-OS targets automatically get one generated package per
  target OS (each with its own runner: PowerShell on Windows, bash on
  Linux/macOS), machine set snapshotted at trigger time.
- **Update management** — one-click "Upgrade all" per machine, per tag,
  per multi-tag selection; per-row upgrades for single packages.
- **Automation** — its own **Schedule** tab: hourly/daily/weekly/monthly
  recurrence, day of week/month, scope (tag / multi-tag), "Run now",
  last-run status and optional email-on-failure notifications. Runs
  through the v3 automation scheduler; this is the v3 replacement of the
  v2 scheduledTasks PHP plugin.
- **Analytics** — Dashboard with per-package-manager pie, update-status
  pie and top-10 pending packages; clicking the "updates missing" slice
  drills down to the affected machines with per-machine pending-upgrade
  counts and an "Upgrade all" button.
- **Per-provider tabs** — every package manager that reported data gets
  its own tab (winget, apt, pacman/yay, flatpak, snap, dnf, pkg,
  Homebrew) with its installed-packages table; providers without data
  don't clutter the tab bar.
- **Process handling** — per-package `close_before_install` flag +
  `process_list` (e.g. `PDF24`, `ms-teams`); jobs covering flagged
  packages stop those processes/services first and the confirmation
  modal names them.

## Requirements

- OCS Inventory 3.0.0+ (Server Backend Rework + Server Frontend Rework)
- v3 Dart agents. Package managers are optional: machines without any
  supported manager report as unavailable and inventory is unaffected.

## Installation

### Backend

```bash
cp -r backend/pkgmgr /path/to/ocsinventory-backend/extensions/
python manage.py extensions install pkgmgr
python manage.py extensions enable pkgmgr
# restart the application server
```

Then provision the template sections and the automation row:

```bash
python manage.py pkgmgr_setup                     # template sections + scheduler row
python manage.py pkgmgr_setup --assign-to-group 1  # optional: collector bootstrap packages
```

`pkgmgr_setup` never creates templates — it attaches its sections to the
core OS templates (Windows, Linux Debian/RHEL, MacOS). Older versions of
this command created an orphan `LIN` template; the current version heals
that automatically (deletes the orphan, re-attaches the sections).

### Frontend

```bash
cp -r frontend/pkgmgr /path/to/ocsinventory-frontend/public/extensions/
```

Reload the console; a top-level "PkgMgr" menu entry appears
(permission-gated).

## Permissions

Standard Django model permissions of the extension's models are enforced
(`DefaultModelPermissions`): view permissions for the page and inventory
data, `add_pkgjob` to trigger installs/upgrades, `change_pkgsettings` for
the Settings tab.

**Scope of these permissions — read before granting them to non-admins.**
Authorization is permission-class wide, not record-scoped (consistent with
the core deployment engine): any user holding `add_pkgjob` can create
install/upgrade/uninstall jobs against **every** machine and tag in the
inventory, and the repository rollout supports an explicit "all clients"
target. Package installation on a client runs with the agent's privileges
(root / SYSTEM), so `add_pkgjob` is effectively fleet-wide software
installation rights. Grant pkgmgr job/repository permissions only to
users who may manage the entire fleet; there is currently no per-asset or
per-tag restriction layer.

## Per-provider notes

- **winget (Windows)** — collector/runner live in
  `C:\ProgramData\OCSInventory\pkgmgr\`; per-user-only packages are
  flagged (`user_scope_only`) for GUI warnings; msstore source rows are
  ignored by default.
- **apt (Debian)** — uses `apt list --installed` /
  `apt-get -s upgrade` (root agent: real upgrade via
  `apt-get -y --only-upgrade`); unattended-upgrades is not required.
- **pacman/yay (Arch)** — system packages via `pacman`, AUR via `yay`.
  `yay` must run as a **non-root build user**; set it with
  `OCS_PKGMGR_BUILD_USER` (the runner delegates via `runuser`). Without
  it, AUR upgrade detection and AUR installs are skipped (reported in the
  scan, never an error).
- **flatpak / snap** — system-wide remotes/installs only (`--system` /
  non-classic snap); user-scoped installations are not inventoried.
- **dnf (beta)** — Fedora/RHEL/Alma/Rocky; `dnf list installed` +
  `dnf check-update`.
- **pkg (beta)** — FreeBSD `pkg` with `pkg audit -F` for pending updates.
- **brew (beta, Linux + macOS)** — brew refuses to run as root: collector
  and runner delegate to a non-root user (`OCS_PKGMGR_BREW_USER`, else the
  owner of the brew binary; `sudo -u` on macOS, `runuser` on Linux). On
  **Linux (Linuxbrew)** the regular `PkgMgr LIN` section collects it
  alongside apt/pacman/flatpak/snap/dnf/pkg — machines with brew-only
  installs are grouped to the Linux runner automatically. On **macOS** the
  `PkgMgr MAC` section uses the dedicated brew scripts. Covers formulae
  **and** casks (`brew list --cask`, `brew outdated --greedy`);
  `UpgradeAll` runs `brew update` (non-fatal) + `brew upgrade --greedy`.
  A machine without brew or without a usable non-root user reports
  `pm_available=false` with the reason — inventory is unaffected.
  On **Windows** brew only exists inside WSL and is not inventoried by
  the Windows agent.
- **Repository / origin reporting (`source`)** — the Linux collector sets
  `source` to the package's true origin where the manager exposes it
  cheaply (one extra invocation per scan, never per package): pacman rows
  carry the real repository name (`core`, `extra`, `multilib`, custom repos
  such as `cachyos` or `chaotic-aur`; via one `expac -S` call when expac is
  installed, else one `pacman -Sl` sweep), foreign builds show `aur` (yay
  present) or `local`; dnf rows carry the rpm `FROM_REPO` repo id
  (including copr); FreeBSD pkg rows carry the ports origin
  (e.g. `www/firefox`); flatpak rows already carry their remote (e.g.
  `flathub` or a custom remote); brew formulae carry their tap
  (`homebrew/core`, custom taps) when `brew info --json=v2 --installed`
  is parseable, casks stay `cask`. apt has no cheap per-package origin —
  only pending-upgrade rows get the true suite/component (e.g.
  `trixie/main`) via one batched `apt-cache policy` call, everything else
  stays `repo`; snap has a single store, so its source stays `snap`. The
  runner needs no changes: its UpgradeAll already refreshes and upgrades
  from every configured repository (including custom ones), which is the
  custom-repository execution story.

## Agent fleet rollout

```bash
python manage.py pkgmgr_rollout --url https://ocs.example.com --username agent-svc \
    [--certificate ca.pem] [--tag workstations] [--agent-version 3.1.0] [--msi]
```

Produces a self-contained `pkgmgr-rollout/` bundle: the official agent
MSI (Windows) and deb tarball (Linux), all provider collector/runner
scripts, one-shot installers (`install-windows.ps1` - silent `msiexec`
with `OCS_*` properties, /qn, reboot-3010 handling; `install-linux.sh`;
the password is read from the `OCS_AGENT_PW` environment variable at
deploy time, never stored in the bundle), `SHA256SUMS` +
`MANIFEST.json` (per-archive verification status) and a
`README-ROLLOUT.md`. Downloads are verified against the publisher digest
from the GitHub release API; local archives (`--msi` / `--linux-archive`)
need a sibling `.sha256` or an explicit `--*-sha256` digest. macOS gets
provider scripts only (brew, beta, untested) - no macOS agent archive and
no Ansible playbook are generated.

## Package retention / cleanup

Every job creates one deployment package per target OS (one Result row
per target machine); without cleanup these accumulate forever. The
extension cleans up after itself:

- `PkgSettings.package_retention_days` (default 14, Settings tab):
  pkgmgr-generated packages **and** their jobs are deleted once older
  than the retention and the job is in a terminal state
  (done / failed / partial). Running jobs are never touched.
- The cleanup runs automatically **at the end of every auto-upgrade run**.
- Manual / on-demand: `python manage.py pkgmgr_cleanup
  [--retention-days N] [--dry-run]`.
- Orphaned `PkgMgr `-named packages (no job row) and orphaned runner
  script file entries are collected as well. Packages created manually
  in the deployment UI are never touched.

## Compatibility statement (v2 scheduledTasks)

The v2 scheduledTasks plugin is a PHP plugin for OCS 2.x and cannot run
on v3. This extension's scheduled mode is the v3-native replacement; do
not reuse the v2 plugin's agent scripts.

## Known limitations

- A bulk action on the core machine **list** pages is not possible
  without core patches (no `registerBulkAction` in the plugin API). Use
  the PkgMgr page target picker or the machine detail section instead.
- `DeploymentAction.command` is limited to 200 chars by the core model;
  runner paths/arguments are kept minimal for this reason.
- Server-side winget search uses a locally refreshed JSON index (winget
  can only search on clients); Linux/macOS searches use the ingested
  catalog plus free-text package ids.
- FreeBSD and macOS agents have not been live-tested — no such machine is
  available on the test rig. Both providers are covered by fixture-based
  tests with fake managers (`tests/test-pkgmgr-linux.sh` including
  Linuxbrew fixtures, `tests/test-pkgmgr-macos.sh`, 75 checks); treat
  them as beta. Linux is live-tested on Debian (apt end-to-end including
  an upgrade_all job).

## Failsafes

- Package ids and close-process names are validated at write time
  (catalog) and again when the runner command is built — no shell
  metacharacters ever reach the agent's EXEC command line.
- Job creation never leaves a job stuck in `pending`: build errors mark
  the job `failed` with the reason in `result_summary` and return a
  clean 400/500 (retry supported).
- Every collector/runner invocation is bounded by a timeout (PowerShell
  `Start-Process`/`WaitForExit`; bash watchdog killing the whole process
  group — portable, macOS `timeout`-free). Runners purge their action
  logs after `log_retention_days`.
- All runners are idempotent: already-satisfied installs/upgrades report
  success ("already up to date"), re-running a package is safe.
- The automation task builds packages in chunks of 500 targets, prunes
  stale rows, and marks only the failing chunk's job failed — it never
  raises into the scheduler.
- Each generated package owns its runner script file entry; entries
  orphaned by failed builds are garbage-collected on the next job.

## Tests

- Backend: `pytest extensions/pkgmgr` (17 tests) — ingestion, target
  resolution, runner commands per OS, multi-OS package building, status
  aggregation, settings, cleanup.
- Providers: `tests/test-pkgmgr-win.ps1` (44), `tests/test-pkgmgr-linux.sh`
  (73), `tests/test-pkgmgr-macos.sh` (75) — fixture-based, no real
  package manager required.
