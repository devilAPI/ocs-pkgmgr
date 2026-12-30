# PkgMgr extension for OCS Inventory 3.0

Unified package-manager inventory, deployment, update management and
automation for OCS Inventory **3.0** (Backend/Frontend Rework). One
extension, multiple **providers**:

| Provider | OS | Status | Runner |
|---|---|---|---|
| winget | Windows | stable | PowerShell (`winget-collector.ps1` / `pkgmgr-runner.ps1`, combined by the `pkgmgr-collector.ps1` wrapper) |
| choco | Windows | stable | PowerShell (`choco-collector.ps1`, actions through `pkgmgr-runner.ps1 -Manager choco`, both combined by the `pkgmgr-collector.ps1` wrapper) |
| apt | Debian/Ubuntu | stable | bash (`collector.sh` / `runner.sh`) |
| apk | Alpine | stable | bash (`collector.sh` / `runner.sh`) |
| pacman + yay | Arch | stable | bash (`collector.sh` / `runner.sh`) |
| flatpak | Linux | stable | bash (`collector.sh` / `runner.sh`) |
| snap | Linux | stable | bash (`collector.sh` / `runner.sh`) |
| nix | Linux, macOS | stable | bash (`collector.sh` / `runner.sh`) |
| dnf | Fedora/RHEL | stable | bash (`collector.sh` / `runner.sh`) |
| pkg | FreeBSD | stable | bash (`collector.sh` / `runner.sh`) |
| brew (formulae + casks) | Linux, macOS, Windows (WSL2) | stable | bash (`collector.sh`/`runner.sh` on Linux, `brew-collector.sh`/`brew-runner.sh` on macOS), PowerShell (`brew-collector.ps1`/`brew-runner.ps1` on Windows through WSL2) |

Status: every provider above is supported — dnf, pkg and brew graduated from
beta with this release; choco, apk and nix are new. **Real FreeBSD `pkg` and
real macOS `brew` machines remain untested**, Chocolatey has only been
verified against CLI shims (no Windows host with a real install), and apk/nix
are verified against fixtures for their documented CLI output. Those providers
are covered by fixture-based tests instead of live machines; Debian apt is
live-tested end-to-end.

Self-contained extension: Django `backend/` app + Vue `frontend/` module.
**No core file is modified.** All providers share the same jobs, Schedule
tab, Dashboard (with per-package-manager pie split), retention cleanup,
rollout and Settings.

## Features

- **Inventory** — installed packages and pending upgrades per machine per
  package manager, collected through the v3 **Template system**. The
  extension attaches JSON sections to the core OS templates:
  `PkgMgr WIN` (all Windows templates — the combined `pkgmgr-collector.ps1`
  wrapper invokes both `winget-collector.ps1` and the WSL2
  `brew-collector.ps1`; a failed provider never suppresses the other's
  rows: winget, Chocolatey and WSL2 brew), `PkgMgr LIN` (Debian-,
  RHEL- and Alpine-based Linux templates — the collector auto-detects apt,
  apk, pacman, flatpak, snap, nix, dnf, pkg and brew on the machine),
  `PkgMgr MAC` (macOS / brew).
  The Dart agent runs them at every inventory — no agent fork needed.
- **Deployment** — install any package id to machines, to an **asset
  group** or a union of groups, or to an administrative-data **tag** (or a
  union of tags), through the v3 **deployment
  engine**. Tags and asset groups are separate target types, not two
  names for the same thing (see *Tags vs asset groups*). Mixed-OS targets
  automatically get one generated package per
  target OS (each with its own runner: PowerShell on Windows, bash on
  Linux/macOS), machine set snapshotted at trigger time.
- **Update management** — one-click "Upgrade all" per machine, per asset
  group, per tag (and per multi-group / multi-tag selection); per-row
  upgrades for single packages.
- **Automation** — its own **Schedule** tab: hourly/daily/weekly/monthly
  recurrence, day of week/month, scope (machines, asset group(s) or
  administrative-data tag(s), chosen in a picker), "Run now",
  last-run status and optional email-on-failure notifications. Runs
  through the v3 automation scheduler; this is the v3 replacement of the
  v2 scheduledTasks PHP plugin.
- **Analytics** — Dashboard with per-package-manager pie (only machines
  where that manager is actually available are counted, so a provider that
  is missing on a host does not inflate its slice), update-status
  pie and top-10 pending packages; clicking the "updates missing" slice
  drills down to the affected machines with per-machine pending-upgrade
  counts and an "Upgrade all" button.
- **CSV export** — the Machines and Installed tables export the **complete
  filtered result set**, not just the rows the browser loaded:
  `GET /pkgmgr/machines/export/` and `GET /pkgmgr/installed/export/` stream
  the same rows, in the same order, with the same filters (`?search=`,
  `?asset=`, `?manager=`, `?upgradable=`) as their list endpoints. Both are
  asset-scoped, permission-checked (`view_pkgmachinestate` /
  `view_pkginstalled`), throttled (30/min per user) and mitigate spreadsheet
  formula injection (`=`, `+`, `@` and leading tab/CR/LF are prefixed with an
  apostrophe). The core Datatable export is switched off on the Installed
  table for that reason.
- **Operator audit log** — rollout, automation "Run now", quick-scan
  request, prune and repository create/index refresh each write one record
  to the `extensions.pkgmgr` logger naming the acting user (username) plus
  the repository ids, scope size and result counts. Target lists, full
  target id sets and repository URLs (which can carry credentials) are
  never logged.
- **Per-provider tabs** — every enabled package manager gets its own tab
  (winget, apt, pacman/yay, flatpak, snap, dnf, pkg, Homebrew) with its
  installed-packages table, including providers with no inventory data
  yet. Disabled providers are hidden from the tab bar and omitted from
  dashboard/provider search choices.
- **Process handling** — per-package `close_before_install` flag +
  `process_list` (e.g. `PDF24`, `ms-teams`); jobs covering flagged
  packages stop those processes/services first and the confirmation
  modal names them.
- **Self-update notice** — the Dashboard compares the installed extension
  version (read from the extension manifest that ships with the deployed
  files) against the latest GitHub release of this repository and shows a
  **non-dismissible** "PkgMgr x.y.z is available" banner linking to the
  release; it clears only when the newer version is actually installed.
  Settings → *Version & updates* shows the installed version, the latest
  release and an explicit reason when the lookup fails, with a
  cache-bypassing "Check now". The check runs in the browser, is cached
  for an hour, and never breaks the page.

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

The WIN template section invokes the combined wrapper
`C:\ProgramData\OCSInventory\pkgmgr\pkgmgr-collector.ps1`. The bootstrap
packages stage everything the wrapper and the runners need: on Windows both
collectors (`winget-collector.ps1`, `brew-collector.ps1`), both runners
(`pkgmgr-runner.ps1`, `brew-runner.ps1`) and the wrapper
(`pkgmgr-collector.ps1`); on Linux `collector.sh` + `runner.sh`; on macOS
`brew-collector.sh` + `brew-runner.sh`.

`pkgmgr_setup` **reconciles** the existing bootstrap packages, actions and
file entries instead of recreating them: unchanged successful Results are
preserved, and only real content/action changes re-arm the affected
Results. Safe upgrade flow when the collector/runner scripts changed:

```bash
# 1. stage the new scripts without touching templates/schedulers
python manage.py pkgmgr_setup --bootstrap-only --assign-to-group <id>
# 2. wait until the bootstrap Results are successful on the target machines
# 3. switch templates/schedulers to the new scripts
python manage.py pkgmgr_setup --assign-to-group <id>
```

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
install/upgrade/uninstall jobs against **every** machine, asset group and tag in the
inventory (by machine, asset group or tag), and the repository rollout
supports an explicit "all clients" target. Package installation on a client runs with the agent's privileges
(root / SYSTEM), so `add_pkgjob` is effectively fleet-wide software
installation rights. Grant pkgmgr job/repository permissions only to
users who may manage the entire fleet; there is currently no per-asset or
per-tag restriction layer.

## Reading a deployment result

The console result table shows what the OCS agent recorded for the generated
package: **Waiting notification** / **Notified** while the client has not run it
yet, **Success** (status 0, comment taken from the agent) once it has, and
**Error** with the runner's log tail when it failed.

`Success` means "the runner exited 0", which includes the deliberate no-ops:

| job type | machine state | what the runner does |
|---|---|---|
| Install | package already installed | prints `ALREADY-INSTALLED`, exits 0 in under a second, changes nothing |
| Install | package absent | installs it |
| Uninstall | package absent | prints `ALREADY-ABSENT`, exits 0, changes nothing |
| UpgradeAll | nothing to upgrade | prints `SUCCESS: no applicable upgrade`, exits 0 |
| UpgradeAll | package no longer installed | prints `SUCCESS: <id> is not installed`, exits 0 |

Two timestamps are shown, and they mean different things:

| column | source | meaning |
|---|---|---|
| **Deployed** | core `Result.date_created` (`auto_now_add`) | when the deployment package was generated — identical for every target of the job, by design and unchanged by the agent |
| **Finished (observed)** | this extension (`PkgResultObservation`, migration `0013`) | when the extension last saw the result change to **Success** or **Error** |

Three states are possible in the finish column: a timestamp (observed), `—`
(still pending: the machine has not reported yet) and **not recorded** (the
result is already terminal but predates this recording, or the backend serving
the console is older than 1.8.0). The last one is the tell-tale when the whole
column is dash/not-recorded: check Settings → *Version & updates*, then
`manage.py showmigrations pkgmgr` (migration `0013`) and restart the backend
service, since the code is loaded at process start.

Core has no "finished at" column and never rewrites the timestamp when the
agent reports back, which is why a whole fleet used to show one identical date.
The extension therefore records the transitions it observes — on every job
status refresh (`POST jobs/<id>/refresh/`), when the results are opened, and on
the hourly ingestion sweep — and only for terminal statuses; a machine still on
*Waiting notification* keeps a dash. The value is an **observation** time, so its
resolution is the refresh interval, not the agent's clock: open the Jobs tab and
refresh to get a fresh value.

So an *Install* over a fleet that already has the package legitimately reports
`Success` immediately on every machine — nothing was installed because nothing
had to be. Use **Upgrade** (or *Upgrade all*) to move already-installed
packages to their newest version. The deploy dialog warns before you confirm
("Install leaves N of M targets untouched: they already have this package")
when the inventory says the package is already present on targets.

A *wrong* package id is now caught twice, because it used to fail on every
machine with a generic `winget: No package found matching input criteria`:

- the deploy dialog warns before you confirm when the id is not in the package
  index this console searches (`package_id_known: false`), naming the id — e.g.
  `Firefox.Firefox.de`, which does not exist; the German build is
  `Mozilla.Firefox.de` and the language-neutral one is `Mozilla.Firefox`
- the runner reports `PACKAGE-NOT-FOUND exit=…: package id '<id>' is not in
  source 'winget'` instead of a plain failure, so the result comment points at
  the id rather than at the machine

A machine without the package is *not* an error any more: `winget list
--id <id> --exact` answers `0x8A150014` ("No packages found") there, which the
runner reads as "absent" and then installs. Before 1.7.1 that exit code aborted
the action with `installed-package pre-check failed`, so an Install only worked
on machines that already had the package.

## Tags vs asset groups

OCS has two different objects and PkgMgr targets them separately. Earlier
versions used "tag" for both, which deployed to the wrong machines whenever
someone meant a tag.

| target type | what it addresses | resolved through | ids |
|---|---|---|---|
| `machine` | one or more inventory assets | `asset.inventory_base.InventoryBase` | asset ids |
| `asset_group` | the members of **one** asset group | `asset.AssetGroup` | group id |
| `multi_group` | the union of several asset groups | `asset.AssetGroup` | group ids |
| `tag` | every machine carrying **one** administrative-data `TAG` value | `accountinfo.AccountinfoData` | tag value (string) |
| `multi_tag` | every machine carrying any of several `TAG` values | `accountinfo.AccountinfoData` | tag values (strings) |

- A **tag** is the value of the administrative-data field named `TAG`
  (`accountinfo.AccountinfoConfig`, `object_slug`
  `inventory_base.inventorybase`). The picker lists the values that actually
  exist on the fleet, with a machine count each, from `GET tags/`; the response
  carries `configured: false` when the installation has no `TAG` field at all.
  Several tags in one stored value (`&&&`- or comma/semicolon-separated) are
  split, and matching is case-insensitive.
- An **asset group** is a different core object (`asset.AssetGroup`), static or
  dynamic, with its own member list.
- Tag values are strings, never ids: a numeric target is rejected for a tag
  scope, and an unknown tag value fails with an error rather than silently
  matching nothing.
- Migration `0012` renames existing `tag` / `multi_tag` rows to `asset_group` /
  `multi_group` — those rows always meant asset groups, so their meaning is
  preserved.

## Per-provider notes

- **winget (Windows)** — collector/runner live in
  `C:\ProgramData\OCSInventory\pkgmgr\`; the `PkgMgr WIN`
  template section invokes the combined `pkgmgr-collector.ps1` wrapper,
  which runs the winget collector and the WSL2 brew collector as separate
  bounded processes. Both winget sources are inventoried — the winget
  repo and the Microsoft Store (`msstore`) — because a package is only
  addressable through the source that owns it; rows are merged by id and
  carry their source. Entries winget cannot address (raw `ARP\`/`MSIX\`
  paths, which winget also truncates to column width) are skipped and
  logged, never published. Per-user-only packages are flagged
  (`user_scope_only`) for GUI warnings. Actions name the owning source
  (`-Source msstore` for Store apps), so upgrade/uninstall reach Store
  packages too.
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
- **choco (Windows)** — Chocolatey. `choco list -r --no-color` for the
  installed set, `choco outdated -r --no-color` for pending upgrades. A
  Chocolatey-pinned package is reported as **not upgradable** with an
  explaining per-row `error` (Chocolatey itself skips pinned packages in
  `choco upgrade all`), never with an invented version and never as a
  provider-wide error. Discovery probes `choco --version`, so the
  half-installed stub in `C:\ProgramData\chocolatey\bin` reports
  `manager_available=false` instead of breaking the scan. Inventory reads
  need no elevation; an action needs it (the agent runs as SYSTEM). Actions:
  `choco install <id> -y --no-progress`, `choco upgrade <id> -y
  --no-progress`, `choco upgrade all -y --no-progress` (the UpgradeAll
  blacklist is applied with `choco pin`, released afterwards, and a pin that
  cannot be applied refuses the upgrade), `choco uninstall <id> -y`.
  Exit 3010/1641, or output that states a reboot is required, yields the
  shared `REBOOT-REQUIRED` marker; every other non-zero code is a reported
  failure. Real Chocolatey on a Windows host is not available on the test
  rig — the CLI contract is covered by `tests/test-pkgmgr-win-choco.ps1`
  with a fake `choco.exe`.
- **apk (Alpine)** — `apk info -v` (or `apk list --installed`, apk-tools
  >= 2.11) for installed packages and `apk version -l '<'` for pending
  upgrades against the **existing** `/var/cache/apk` index. The collector
  never runs `apk update` (that writes the system cache and can need root),
  so a missing or stale index is reported in `manager_error` instead of a
  silent "everything is up to date". apk has no machine/user scope
  distinction: `scope` stays empty. Actions: `apk add --no-interactive
  --no-progress`, upgrade via `apk add --upgrade`, UpgradeAll via `apk
  upgrade --available`, uninstall via `apk del`, reinstall via `apk fix`.
  apk has no per-package exclusion flag, so the UpgradeAll blacklist is
  honoured by upgrading exactly the non-blacklisted ids one by one and
  refusing when nothing can be excluded safely. `nix`-style versions with a
  `-r0` release suffix are compared correctly.
- **nix (Linux, macOS)** — both CLI families: **flakes/profiles**
  (`nix profile list --json`, `nix profile install/upgrade/remove`) and
  **classic** (`nix-env -q`, `nix-env -iA`, `nix-env -u`, `nix-env -e`,
  with `nix-env --compare-versions` for version ordering). The sub-mode is
  detected at runtime; a `nix-env`-only machine keeps working. Installed
  versions come from the profile/store path; the *available* version is only
  known when nix's own dry run works (`nix profile upgrade --all --dry-run`,
  `nix profile upgrade '.*' --dry-run`, `nix-env -u --dry-run`). When it does
  not, rows stay `is_upgradable=false` with an explaining `manager_error`
  instead of an invented version. Nothing here needs root: the collector and
  runner use the invoking account's profile (`~/.nix-profile`) plus
  `/nix/var/nix/profiles/default` (override with
  `OCS_PKGMGR_NIX_PROFILE`). A machine without nix reports
  `manager_available=false`. Repositories/channels are out of scope for nix.
  Search & deploy queries the nixpkgs search backend (the Elasticsearch
  service behind search.nixos.org) and returns **nixpkgs attribute names** —
  exactly what the runner acts on (`nix profile install nixpkgs#<attr>`), e.g.
  `firefox` or `python3Packages.requests`. nixpkgs publishes no documented
  query API, so this source is best-effort: one bounded, cached request per
  query, no retries, and a failure is reported as "the nixpkgs search backend
  could not be queried" instead of an empty result. The URL and credentials
  can be overridden without a code change
  (`OCS_PKGMGR_NIX_SEARCH_URL`, `OCS_PKGMGR_NIX_SEARCH_USER`,
  `OCS_PKGMGR_NIX_SEARCH_PASSWORD`).
- **dnf** — Fedora/RHEL/Alma/Rocky; `dnf list installed` +
  `dnf check-update`.
- **pkg** — FreeBSD `pkg` with `pkg audit -F` for pending updates.
- **brew (Linux, macOS + Windows/WSL2)** — brew refuses to run as root: collector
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
  On **Windows** brew runs inside the user's WSL2 distro: the
  combined `PkgMgr WIN` collector includes brew rows, and `manager=brew`
  explicitly selects `brew-runner.ps1` — Windows jobs without an explicit
  manager remain winget-only (there is no combined runner). WSL distros
  are per-user: inventory/deployment must run in the Windows user's
  context, because SYSTEM may not access the user's distro. Real WSL/brew
  machines remain untested (fixtures only).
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
provider scripts only (brew, untested on real hardware): the bundle deliberately
includes no macOS agent archive and no Ansible playbook, even though
upstream publishes a macOS agent asset — install the agent manually on
macOS.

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
- Three providers search a **cached index built by this console**
  (Settings → Refresh index, and the hourly maintenance task): winget (winget
  can only search on clients), brew (formulae.brew.sh) and apk (the official
  Alpine `APKINDEX.tar.gz` for `edge` and `latest-stable`, main + community).
  The rest search the ingested catalog plus a live upstream source —
  packages.debian.org **binary** packages (apt, not sources.debian.org source
  packages), AUR RPC (pacman), Flathub (flatpak), Snap Store (snap),
  src.fedoraproject.org (dnf), FreeBSD ports (pkg), the Chocolatey OData feed
  (choco) and the nixpkgs search backend (nix, attribute names). An index that
  was never built is reported as such (`apk_index_available: false`,
  `partial: true`) instead of looking like "no such package", and a failed nix
  lookup returns `upstream_note` for the same reason. Upstream results are
  cached in PostgreSQL (shared across all workers, short TTL) and the per-user
  search throttle is DB-backed too; concurrent cache misses can still
  duplicate upstream I/O.
- FreeBSD, macOS, real WSL/brew and real Chocolatey machines have not been
  live-tested — no such machine is available on the test rig. They are
  covered by fixture-based tests with fake managers
  (`tests/test-pkgmgr-linux.sh` including Linuxbrew, apk and nix fixtures,
  `tests/test-pkgmgr-macos.sh`, `tests/test-pkgmgr-win-brew.ps1` with a fake
  `wsl.exe`, `tests/test-pkgmgr-win-choco.ps1` with a fake `choco.exe`).
  apk and nix are likewise fixture-only (no Alpine host, no NixOS host).
  Debian apt is live-tested end-to-end, including an upgrade_all job.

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
- Windows bootstrap validates the complete staging tree before changing
  ACLs, then applies explicit .NET ACLs to every directory and file. It
  grants only SYSTEM, Administrators and the agent identity full control;
  inherited Users write access is removed without the fragile recursive
  `icacls /inheritance:r` sequence.
- WSL output is read through bounded buffers with UTF-8, UTF-16LE and
  UTF-16BE decoding (including BOM-less Windows redirection), so a WSL
  error cannot turn into NUL-filled JSON. Winget and Brew use separate
  cache files. Ambiguous winget scope metadata degrades to `scope=unknown`
  with a log warning instead of failing the inventory scan.
- All runners are idempotent: already-satisfied installs/upgrades report
  success ("already up to date"), re-running a package is safe.
- Manual (synchronous) job requests are capped at **500 targets** per
  request — larger scopes are rejected with HTTP **413**. Scheduled
  automation is not subject to that synchronous cap: it chunks larger
  scopes into jobs of 500 targets, prunes stale rows, and marks only the
  failing chunk's job failed — it never raises into the scheduler.
  Result rows are inserted in batches of 100, never in one fleet-sized
  SQL statement.
- Search results and the per-user search throttle are stored in
  **PostgreSQL** (not the process-local Django cache), so completed
  results and throttle counters are shared across all workers; concurrent
  misses can still duplicate upstream I/O (the cache shares completed
  results, it does not coalesce in-flight requests).
- Core Result statuses remain only **0/1/2/3**. Reboot-required is
  identified by the bounded `REBOOT-REQUIRED:` comment marker (exact
  case-sensitive prefix within the first 64 characters) on a status-3
  Result — not by a new status — and is never retried as an ordinary
  failure. On Unix an exit code 3010 arrives modulo 256 (observed as
  194), so the stderr marker is authoritative there.
- Each generated package owns its runner script file entry; entries
  orphaned by failed builds are garbage-collected on the next job.

## Tests

- Backend (PostgreSQL): `pytest extensions/pkgmgr` (**258 tests**) —
  ingestion, target resolution, runner commands per OS, multi-OS package
  building, status aggregation, settings, cleanup, search cache/throttle,
  bootstrap reconciliation, streaming CSV exports, operator audit log.
- Frontend regressions: `node tests/test-frontend-fixes.mjs` (**84**).
- Frontend unit tests: `cd pkgmgr/frontend/pkgmgr && node --test tests/`
  (**50**: request layer retry/backoff/abort, request gate, interceptor-based
  detail tab cloning, fail-closed tab identification, console/backend version
  parity).
- Providers: `tests/test-pkgmgr-linux.sh` (**607**),
  `tests/test-pkgmgr-macos.sh` (**331**), `tests/test-pkgmgr-win.ps1`
  (**394**, winget), `tests/test-pkgmgr-win-brew.ps1` (**227**, fake-WSL
  brew), `tests/test-pkgmgr-win-choco.ps1` (**130**, fake `choco.exe`) —
  fixture-based, no real package manager required.
- Windows hardening: `tests/test-pkgmgr-win-bootstrap.ps1` (**10**),
  `tests/test-pkgmgr-win-encoding.ps1` (**15**) and
  `tests/test-pkgmgr-win-scope.ps1` (**5**).
- Repository registration: `tests/test-pkgmgr-repos.sh` (**239**);
  rollout bundle: `python3 tests/test-pkgmgr-rollout.py` (**167**);
  installer: `tests/test-pkgmgr-install.sh` (**110**).

**Integrated total: 2,365 passing checks**, plus `verify_locales.mjs`
(307 identical keys in each of en/fr/de). Live rig smoke also covered
Windows agent ingestion (28 unique winget rows, 3 pending upgrades), a
job preview, the pending-Result retry guard and a real APT binary search.
