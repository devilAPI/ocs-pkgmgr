<div align="center">

# ocs-pkgmgr

**Unified package management for [OCS Inventory NG 3.x](https://www.ocsinventory-ng.org/)** — inventory, deploy, update and automate software across a mixed-OS fleet, from the native console.

winget and Chocolatey on Windows, apt / apk / pacman / yay / flatpak / snap / nix / dnf on Linux, FreeBSD `pkg`, Homebrew on macOS/Linux and through WSL2 on Windows — one extension, every package manager.

[![OCS Inventory 3.x](https://img.shields.io/badge/OCS%20Inventory-3.x-blueviolet)](https://www.ocsinventory-ng.org/)
[![Version](https://img.shields.io/badge/version-1.9.0-blue)](#releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![Backend](https://img.shields.io/badge/backend-Django%20%2B%20DRF-092e20)](https://www.django.com/)
[![Frontend](https://img.shields.io/badge/frontend-Vue%203-42b883)](https://vuejs.org/)
[![Tests](https://img.shields.io/badge/tests-2369%20checks-brightgreen)](#testing)

*Django + DRF backend · Vue 3 console module · collectors and runners per OS · zero core modifications*

</div>

---

<p align="center">
  <img src="docs/screenshots/dashboard.png" alt="PkgMgr dashboard: update-status buckets, provider split and top pending packages" width="880">
</p>
<p align="center"><i>Dashboard — headline numbers, machines bucketed by pending updates, split per package manager, top pending packages. The per-machine list lives in the Machines tab.</i></p>

## Why

Package state is the part of an OCS inventory that rots fastest: an agent that
is not rebooted reports yesterday's packages, and a fleet of mixed operating
systems has no single place where "who is missing which update" is answerable.
The v2 world solved this with one plugin per package manager, each with its own
agent fork. PkgMgr replaces that with one extension that reports every supported
provider through the **stock v3 Template system**, so no agent fork and no core
patch is involved.

It exists to answer four questions from the console an operator actually uses:
what is installed where, what is upgradable, how do I push the update to
exactly these machines, and how do I keep that current without waiting for the
next full inventory.

OCS Inventory 3.x is a full rework — Django + DRF backend, Vue console, Dart
agent, PostgreSQL. The v2 plugin system (hook.xml, PHP, Perl) is gone. PkgMgr
is a **first-class v3 extension**: a self-contained folder with a Django
backend app and a Vue frontend module, enrolled through the documented
extension lifecycle. **No core file is modified.**

- All installs and upgrades go through the v3 **deployment engine**
  (Actions → Packages → Assignments → Results) — you keep notification,
  download, execution and result reporting for free.
- Inventory rides on the v3 **Template system** — the agent reports custom
  sections without forking.
- Scheduling uses **v3 Automated actions** — the successor of the v2
  scheduledTasks plugin.

## Extension suite

PkgMgr is one of three extensions that share one design (see
[`STYLEGUIDE.md`](STYLEGUIDE.md)):

| extension | what it does |
|---|---|
| **PkgMgr** (this repo) | package manager inventory, deployment and update management for every supported provider |
| [**ocs-winupdate-v3**](https://github.com/devilAPI/ocs-winupdate-v3) | Windows Update inventory (history, KB, result codes, pending reboot) and on-demand scan/install actions |
| [**ocs-runschedules**](https://github.com/devilAPI/ocs-runschedules) | manual triggering of any core or extension automated action, with locking, audit trail and captured output |

Same layout, same components, same Settings and "Version & updates" experience,
same backend conventions. A change to a shared convention lands in all three
repositories in the same change set.

## Capabilities

| Capability | Details |
|---|---|
| 📦 **Inventory** | Installed packages and pending upgrades per machine, reported through the v3 Template system — no agent fork required; one free-text search over package id and name, installed/available version, provider, source and machine name (all words must match) |
| 🚀 **Deploy** | Install, upgrade, reinstall and uninstall any package on machines, an asset group or a union of groups, or an administrative-data tag or a union of tags — all through the native v3 deployment engine; tags and asset groups are separate target types, never two names for the same thing |
| ⬆️ **Update management** | One-click *upgrade all* per machine / asset group / multi-group / tag / multi-tag, idempotent by design |
| ⏰ **Automation** | Scheduled auto-upgrades via v3 Automated actions with scope (machines, asset group(s) or administrative-data tag(s), chosen from a picker, not typed ids), recurrence and e-mail notification |
| 📊 **Analytics** | Dashboard with headline numbers (machines reporting, machines with/without a package manager, provider coverage %, pending upgrades), semantic update-status buckets (no updates → 50+), per-provider split and top pending packages; the per-machine list is the Machines tab — sortable, filterable, and a click on a machine name opens its inventory page with the Package managers tab |
| 🔎 **Search & deploy** | Real upstream search: packages.debian.org (binary packages), AUR RPC, Flathub, Snap Store, Fedora (Pagure), FreeBSD ports, the nixpkgs search backend (attribute names), and cached indexes for winget, Homebrew and Alpine APKINDEX — deploy straight from the results |
| 🗂 **Repositories** | Roll out custom package repositories (apt / pacman / dnf / flatpak / winget) to a chosen scope — individual machines, one asset group, several groups, one tag, several tags, or the whole fleet — with a name-based picker and a searchable list; existing client configurations are never touched unless you explicitly override |
| 🧹 **Retention** | Automatic cleanup of jobs, generated deployment packages and stale inventory rows |
| 🌐 **i18n** | English, French and German |

### Providers

| Provider | OS | Status | Search source |
|---|---|---|---|
| winget | Windows | stable | cached community index |
| choco | Windows | stable | community.chocolatey.org OData feed |
| apt | Debian / Ubuntu | stable | packages.debian.org (binary packages) |
| apk | Alpine | stable | cached official APKINDEX (edge + latest-stable) |
| pacman + yay | Arch | stable | AUR RPC |
| flatpak | Linux | stable | Flathub |
| snap | Linux | stable | Snap Store |
| nix | Linux, macOS | stable | nixpkgs search backend (returns attribute names) |
| dnf | Fedora / RHEL | stable | src.fedoraproject.org |
| pkg | FreeBSD | stable | FreeBSD ports |
| brew | Linux, macOS, Windows (WSL2) | stable | cached formulae.brew.sh index |

Every provider can be disabled in Settings — its tabs and dashboard/search choices disappear. Enabled providers keep their tabs even when they have no inventory data yet.

Settings → **UpgradeAll blacklist** keeps named packages out of *Upgrade all* and the automatic upgrade. Where the provider has a lock, the runner applies that provider's own one (winget pin, `choco pin`, apt-mark hold, brew pin, flatpak mask, snap hold, pacman `--ignore`) for that run and releases it afterwards, so nothing stays pinned on the machine. apk, nix and FreeBSD pkg have no per-package exclusion: there the runner upgrades the non-blacklisted packages explicitly, one by one, and never touches a blacklisted id (see the footnotes).

| Feature | winget | choco | apt | apk | pacman + yay | flatpak | snap | nix | dnf | pkg | brew |
|---|---|---|---|---|---|---|---|---|---|---|---|
| Inventory + pending upgrades | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟡 ⁹ | 🟢 | 🟢 | 🟢 |
| Install / upgrade / uninstall | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 |
| Upgrade all + schedule | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 | 🟢 |
| Reinstall | 🟢 | 🟡 ¹² | 🟢 | 🟡 ¹⁰ | 🟢 | 🟢 | 🟡 ¹ | 🟢 | 🟢 | 🟡 ² | 🟢 |
| Upstream search | 🟢 | 🟢 | 🟢 | ⚪ | 🟢 | 🟢 | 🟢 | ⚪ | 🟢 | 🟢 | 🟢 |
| Repository rollout | 🟢 | ⚪ | 🟢 | ⚪ | 🟢 | 🟢 | ⚪ | ⚪ | 🟢 | ⚪ | ⚪ |
| UpgradeAll blacklist lock | 🟢 | 🟢 | 🟢 | 🟡 ⁸ | 🟢 | 🟢 | 🟡 ³ | 🟡 ⁹ | 🟡 ⁴ | 🔴 ⁵ | 🟡 ⁶ |
| Per-user packages | 🟢 | ⚪ | ⚪ | ⚪ | ⚪ | 🟢 | ⚪ | 🟡 ¹¹ | ⚪ | ⚪ | 🟡 ⁷ |
| Reboot-required signal | 🟢 | 🟢 | 🟢 | ⚪ | 🟢 | ⚪ | ⚪ | ⚪ | 🟢 | 🟢 | 🟢 |

| Legend | Meaning |
|---|---|
| 🟢 | Full support — works out of the box, no prerequisite |
| 🟡 | Works with a prerequisite or a provider-specific verb (see footnote) |
| 🔴 | The blacklist cannot be enforced for this provider, so the runner **refuses** the upgrade-all instead of upgrading a blacklisted package |
| ⚪ | Not applicable — the provider has no such concept |

¹ `snap refresh <id>` — snap has no reinstall verb, refresh re-deploys the snap.
² `pkg install -f` reinstalls the same version. ³ needs a snapd with
`refresh --hold`; ⁴ needs the `dnf versionlock` plugin — without the prerequisite
the upgrade-all is refused. ⁵ FreeBSD `pkg` has no per-package exclusion,
⁶ brew can pin formulas but never a cask: both refuse the upgrade-all instead of
ignoring the blacklist. ⁷ brew on Windows is a per-user WSL2 distro (on
macOS/Linux the host brew); winget and choco scan and upgrade machine **and**
user installs (winget) or machine-wide Chocolatey packages (choco), flatpak
deploys `--system` and retries with `--user`, apt/apk/pacman/dnf/pkg/snap are
system-wide, and nix reports the profile of the account the agent runs as.
⁸ apk has no per-package exclusion and no ignore flag: the runner upgrades the
non-blacklisted ids one by one (`apk add --upgrade`) and never touches a
blacklisted id, so there is no lock to acquire or release. ⁹ nix has no
exclusion flag either — the runner upgrades the installed, non-blacklisted
names one by one (`nix profile upgrade <name>` / `nix-env -u <name>`). Nix also
has no cheap "available version" query: pending upgrades are only known when
nix's own dry run works, otherwise rows stay `is_upgradable=false` with an
explaining `manager_error` instead of an invented version. ¹⁰ `apk fix`
reinstalls/repairs the installed version. ¹¹ nix reports the calling user's
profile (`~/.nix-profile`, classic `nix-env` environment) plus the default
profile in `/nix/var/nix/profiles/default`; the agent's account decides which
profile is inventoried. ¹² `choco uninstall` followed by `choco install`.

`pin` / `hold` / `--ignore` / `mask` / `versionlock` are the locks the runner
applies for one action and releases afterwards, so a blacklisted package stays
installable and upgradeable by hand; a lock found already in place (your own
`apt-mark hold`, `brew pin`, …) is never removed. Reboot signals: apt/dnf/pkg
read `/var/run/reboot-required`, pacman treats a kernel package in the upgraded
set as a reboot, brew only when its output states that a reboot is required,
winget maps exit 3010 / `0x8A150109`; flatpak and snap log a restart hint only.
pkgmgr itself does not query CVE feeds — see
[`cve-feasability.md`](cve-feasability.md).

## Architecture

```
                        ┌────────────────────────── OCS v3 server ──────────────────────────┐
  agent (Dart)          │  Django + DRF                    Vue 3 console                    │
  ────────────          │  ┌─────────────────────┐        ┌───────────────────────────┐    │
  Inventory ────────────┼─▶│ Template sections   │        │ PkgMgr page (8 tabs)      │    │
  (custom sections:     │  │ PkgMgr WIN / LIN /  │        │  dashboard · machines ·   │    │
   PACKAGE_ID, NAME,    │  │ MAC                 │        │  installed · deploy ·     │    │
   VERSION, AVAILABLE_…,│  └─────────┬───────────┘        │  jobs · schedule ·        │    │
   IS_UPGRADABLE, …)    │            │ ingestion          │  repositories · settings  │    │
                        │  ┌─────────▼───────────┐        └───────────┬───────────────┘    │
                        │  │ pkgmgr tables       │◀─── REST ─────────┘                    │
                        │  │ installed · package │  /pkgmgr/…                             │
                        │  │ machine state · job │                                        │
                        │  │ repository · cache  │                                        │
                        │  └─────────┬───────────┘                                        │
                        │            │ builds deployment packages / actions / results     │
                        │  ┌─────────▼───────────┐        ┌───────────────────────────┐    │
                        │  │ core deployment     │───────▶│ runner script on machine  │    │
  Agent ────────────────┼─▶│ engine + results    │        │ pkgmgr-runner.ps1 (WIN)   │    │
  (executes the STORE/  │  └─────────────────────┘        │ runner.sh (LIN/MAC)       │    │
   EXEC actions)        │  ┌─────────────────────┐        └───────────────────────────┘    │
                        │  │ core automated      │   pkgmgrAutoUpgrade · pkgmgrQuickScan   │
                        │  │ actions (scheduler) │   pkgmgrInventoryIngest                 │
                        │  └─────────────────────┘                                         │
                        └─────────────────────────────────────────────────────────────────┘

collector (WIN): pkgmgr-collector.ps1 → winget-collector.ps1 · choco-collector.ps1 · brew-collector.ps1
collector (LIN): collector.sh        → apt · apk · pacman/yay · flatpak · snap · nix · dnf · pkg
collector (MAC): brew-collector.sh
runner    (WIN): pkgmgr-runner.ps1 (-Manager winget|choco) · brew-runner.ps1 (WSL2)
runner    (LIN): runner.sh          (apt · apk · pacman · flatpak · snap · nix · dnf · pkg · brew)
runner    (MAC): brew-runner.sh
```

Every arrow crosses a documented core mechanism: Template/custom-data for
inventory, the deployment engine for work on machines, automated actions for
scheduling. No extension-owned daemon, no parallel execution path.

## Installation

### Installer (recommended)

One failsafe script that discovers everything (backend root,
venv, `EXTENSIONS_DIR` from the live settings, console folder), validates
before it writes, backs up, and rolls back on failure:

```bash
git clone https://github.com/devilAPI/ocs-pkgmgr.git && cd ocs-pkgmgr
sudo ./install.sh                 # or: ./install.sh --dry-run first
```

`install.sh` also upgrades in place (idempotent), supports `--uninstall`,
`--env-file` for servers that keep their DB config in a service
EnvironmentFile, and degrades gracefully when parts of the layout are
non-standard (`--backend`, `--console`, `--python` to help it).

### Manual installation

Build the release tarball and copy the extension into your OCS server (backend
app into the extensions dir, frontend module into the console):

```bash
git clone https://github.com/devilAPI/ocs-pkgmgr.git
cd ocs-pkgmgr && ./release.sh          # dist/ocs-pkgmgr-extension-<version>.tar.gz

# backend: extensions/pkgmgr must be the app folder with extension.json
tar xzf dist/ocs-pkgmgr-extension-*.tar.gz -C /tmp
cp -r /tmp/pkgmgr/backend/pkgmgr /opt/ocs-backend/extensions/pkgmgr

# frontend: the console's public extensions folder
cp -r /tmp/pkgmgr/frontend/pkgmgr /var/www/ocsfrontend/public/extensions/pkgmgr
```

Enrollment follows the documented v3 extension lifecycle, then one setup
command provisions the inventory template sections and the automation
scheduler row:

```bash
cd /opt/ocs-backend
python manage.py extensions install pkgmgr    # registers + applies migrations
python manage.py extensions enable pkgmgr
python manage.py pkgmgr_setup                # template sections + scheduler row
# restart the application server, reload the console
```

**Upgrading an existing installation** is the same copy plus one migration run;
the extension keeps its `.installed` marker, so do not delete the directory:

```bash
sudo tar xzf ocs-pkgmgr-extension-<version>.tar.gz -C /tmp
sudo rsync -a /tmp/pkgmgr/backend/  /opt/ocs-backend/extensions/pkgmgr/
sudo rsync -a /tmp/pkgmgr/frontend/ /var/www/ocsfrontend/public/extensions/pkgmgr/

cd /opt/ocs-backend
python manage.py showmigrations pkgmgr | tail -3   # which migration is applied
python manage.py migrate pkgmgr                    # apply the new one
python manage.py makemigrations pkgmgr --check --dry-run   # must say "No changes"
python manage.py pkgmgr_setup                      # refreshes sections + bootstrap scripts
sudo systemctl restart ocsinventory-backend        # your unit name
```

`pkgmgr_setup` is what pushes the new collector scripts (`choco-collector.ps1`
in 1.5.0, `pkgmgr-runner.ps1` in 1.6.0) to the fleet, so it is not optional after
an upgrade that adds a provider or renames a script.

The console picks up the **PkgMgr** menu entry automatically. Production
deployment details (permissions, cron housekeeping, agent fleet rollout,
updates): [`docs/DEPLOY.md`](docs/DEPLOY.md) — full usage documentation:
[`pkgmgr/README.md`](pkgmgr/README.md).

> ⚠️ Requires OCS Inventory **3.x**. It does not work on 2.x, and v2 plugins
> do not exist in v3 — see the compatibility statement in the README.

## Usage

### What the dashboard numbers mean

The overview card at the top of the dashboard counts machines, not rows:

| Number | Meaning |
|---|---|
| **Machines reporting** | every machine with at least one package state row — **including machines that have no supported package manager at all** (a bare Windows install without App Installer reports `pm_available = false` and still counts here) |
| **With a package manager** | machines where at least one provider is actually available |
| **Without a package manager** | the difference: reporting machines the extension cannot patch. These are the machines worth looking at — install a provider (winget/App Installer, apt, …) or add the host to the inventory exclusion list |
| **Provider coverage** | the share of reporting machines that have at least one supported package manager, one decimal. Green at 100 %, amber while any machine lacks one |
| **Pending upgrades** | the fleet-wide sum of upgradable packages over all reporting machines |

The split is measured before the enabled/disabled provider filter: switching a
provider off in Settings hides its tab and its pie slice but does not turn a
machine that *has* it into a machine without a package manager.

The **Package managers detected** pie counts machine/provider pairs, not
machines: a machine with winget *and* apt appears in both slices, so its total
can exceed the machine count on purpose.

### Screenshots

| Search & deploy | Drill-down: affected machines |
|---|---|
| <img src="docs/screenshots/search.png" width="420"> | <img src="docs/screenshots/drilldown.png" width="420"> |

## Production hardening

- Every value that reaches an agent-executed command line is
  whitelist-validated at **both** the API and the command-builder layer —
  no shell metacharacters can pass.
- Repository definitions are validated server-side (http(s) URLs only, no
  control characters); a client's existing configuration is **never
  overwritten** unless an explicit override flag is set — and foreign
  configurations are never touched at all.
- Agent-reported data is validated at ingestion; a compromised agent cannot
  pollute the searchable catalog.
- Authorization follows the extension's Django model permissions. Read the
  scope note in the README before granting them to non-admins.

### Tags vs asset groups

OCS keeps two different objects, and PkgMgr targets them separately — in the
deploy dialog, the schedule scope and the repository rollout alike:

| target type | what it addresses | ids |
|---|---|---|
| `machine` | one or more inventory assets | asset ids |
| `asset_group` | the members of one asset group (`asset.AssetGroup`) | group id |
| `multi_group` | the union of several asset groups | group ids |
| `tag` | every machine carrying one administrative-data `TAG` value | tag value (string) |
| `multi_tag` | every machine carrying any of several `TAG` values | tag values (strings) |

A tag is the value of the core administrative-data field `TAG`, read through
`GET tags/` (value + machine count, `configured: false` when the installation
has no `TAG` field). An asset group is a separate core object with its own
member list. Earlier releases used "tag" for both, which resolved tag
selections through `AssetGroup` and could deploy to the wrong machines;
migration `0012` renames those legacy rows to the asset-group target types, so
an existing job or schedule keeps pointing at exactly the machines it did
before.

## Configuration

### Package data freshness (quick scan)

Package rows arrive with an agent inventory, so their age is the age of the last
inventory of that machine: the agent shows `last_scan` per provider, and a
machine that is neither rebooted nor inventoried keeps yesterday's packages.
OCS itself decides that rhythm — the agent runs at boot and then every
`frequency` hours from its server-side configuration (core *agent config*,
`Config name="agent"`), and a queued deployment can only execute on the next
agent contact.

Settings → **Package scan freshness** adds the cheaper path:

- the native core schedule row `pkgmgrQuickScan` (hourly) assigns a small
  deployment package (`PkgMgr quick scan [WIN]` / `[LIN]`) to every machine
  whose newest `last_scan` is older than the configured age (0.1–168 h,
  **decimals allowed**: `0.5` means "older than 30 minutes"; the schedule
  itself runs hourly, so a sub-hour value simply selects every machine that is
  older than that on each run; default 6);
- on that machine the package runs **only the collectors** — no hardware
  inventory — and posts the rows to `POST /pkgmgr/scan/`;
- the endpoint ingests them through the normal ingestion path, so installed
  packages, pending upgrade counts and `last_scan` refresh exactly as after an
  inventory.

**Scan stale machines now** performs the same assignment immediately, without
waiting for the hourly run. The packages need the collector bootstrap once
(Settings → bootstrap, or `pkgmgr_setup --assign-to-group <id>`); the scan
script is staged into the same directory.

Tuning it: the scan package still waits for agent contact, so the real refresh
interval is `min(quick scan age, agent frequency)`. Lower the core agent
`frequency` when machines should report more often than the OCS default, and
keep the package scan as the light path that does not re-run a full inventory.
Chocolatey, apk, nix, FreeBSD `pkg`, snappy `snap`, pacman and the rest are
covered by the same script through the collector.

Security model of the write endpoint (documented, not hidden): it is disabled
unless the setting is on, authenticated with a per-install token that travels
in the package's action command line (never in the script file), bound to a
machine by agent serial/name, limited to 4 MiB / 5000 rows, rate-limited to one
accepted scan per machine per 30 s, and it can only describe *packages* — it
cannot create jobs, run commands or change settings. Turning the setting off
closes the endpoint immediately.



Both live in Settings → **Package scan freshness**; everything else that has a
default is a stored setting on the `PkgSettings` row and needs no file edit.

## API

All endpoints below are mounted by core under `/api/extensions/pkgmgr/` and are
protected by the extension's Django model permissions.

| method | path | purpose |
|---|---|---|
| GET | `dashboard/` | dashboard aggregates (machines, buckets, provider split, top packages) |
| GET | `dashboard/machines/` | the drill-down list behind a bucket |
| GET | `providers/` | enabled providers and their availability, lightweight |
| GET | `machines/` | one row per machine: providers, pending upgrades, last scan |
| GET | `tags/` | administrative-data tag values with a machine count each (`configured` is false when the installation has no `TAG` field) |
| GET | `installed/` | installed packages; `?search=` `?asset=` `?manager=` `?upgradable=` |
| GET/POST | `packages/` | package catalog |
| GET/POST | `jobs/` | deployment jobs; `POST jobs/<id>/refresh/` polls status |
| POST | `jobs/preview/` | resolve targets and show the exact command before creating |
| GET/POST/DELETE | `repositories/` | custom package repositories |
| POST | `repositories/rollout/` | roll a repository out to machines, asset groups, tags or all |
| POST | `repositories/refresh/` | rebuild the searchable repository indexes |
| GET/PATCH | `settings/` | extension settings (PATCH only, `change_*` permission) |
| GET | `automation/` | automation status, `POST automation/run/` runs it now |
| GET | `search/` | upstream search (`?manager=&q=`), cached and throttled |
| POST | `scan/` | quick-scan receiver (token-protected, package rows only) |
| POST | `scan/run/` | assign quick-scan packages now |
| POST | `ingest/` | manual ingestion trigger |
| POST | `prune/` | retention run |

Management commands: `pkgmgr_setup` (template sections, scheduler rows,
bootstrap packages), `pkgmgr_ingest`, `pkgmgr_cleanup`, `pkgmgr_rollout`,
`pkgmgr_refresh_index`.

## Localization

English, French and German, complete in all three (`locales/en|fr|de.json`,
one `pkgmgr` namespace, 300+ keys). A test asserts the three files have
identical key sets; a missing translation fails the suite instead of showing a
key in the console.

## Testing

```bash
bash tests/test-pkgmgr-linux.sh       # provider scripts     (607 checks)
bash tests/test-pkgmgr-macos.sh       # brew/macOS scripts   (331 checks)
bash tests/test-pkgmgr-repos.sh       # repo registration    (239 checks)
bash tests/test-pkgmgr-install.sh     # install.sh           (110 checks)
python3 tests/test-pkgmgr-rollout.py  # rollout bundle       (167 checks)
node tests/test-frontend-fixes.mjs    # frontend regressions ( 84 checks)
(cd pkgmgr/frontend/pkgmgr && node --test tests/)  # lib unit tests (50 checks)
pwsh -NoProfile -File tests/test-pkgmgr-win.ps1          # winget runner (394 checks)
pwsh -NoProfile -File tests/test-pkgmgr-win-brew.ps1     # fake-WSL brew  (227 checks)
pwsh -NoProfile -File tests/test-pkgmgr-win-choco.ps1    # fake choco.exe (130 checks)
pwsh -NoProfile -File tests/test-pkgmgr-win-bootstrap.ps1 # Windows ACLs  ( 10 checks)
pwsh -NoProfile -File tests/test-pkgmgr-win-encoding.ps1  # UTF-8/UTF-16  ( 15 checks)
pwsh -NoProfile -File tests/test-pkgmgr-win-scope.ps1     # scope fallback (  5 checks)
# backend (PostgreSQL, against a running OCS server, 258 tests):
python -m pytest extensions/pkgmgr -q
```

The current integrated state passes **2,369 checks** across these suites,
plus the locale-key verification (`node tests/verify_locales.mjs`) and the
258 backend tests. All provider suites are fixture-based — no root, no VM, no
live package manager needed (the backend suite runs against a
PostgreSQL-backed OCS server).

## Compatibility and limits

### "Not available — secure logging unavailable; scan refused"

Windows collectors refuse to write logs into a directory that anyone in
`BUILTIN\Users` may write to, because a log file in a shared directory can be
tampered with. A directory created under `C:\ProgramData` **inherits** an ACE
that grants exactly that, so a fresh install used to fail the check with:

```
unsafe write ACE for SID S-1-5-32-545
```

(`S-1-5-32-545` is `BUILTIN\Users`; the message is locale-independent by
design.) Since 1.4.1 the collectors and the bootstrap **repair** the directory
instead of failing: inheritance is removed and only `SYSTEM`,
`Administrators` and the scanning account are granted, using SIDs so it works
on a German Windows as well:

```powershell
icacls "C:\ProgramData\OCSInventory\pkgmgr" /inheritance:r /T /C `
  /grant:r "*S-1-5-18:(OI)(CI)F" /grant:r "*S-1-5-32-544:(OI)(CI)F"
```

If a hardening is impossible (a genuinely hostile ACL), the scan continues with
its log in a freshly hardened directory under `%TEMP%` instead of reporting no
packages at all, and the deployment output says which directory it used.

### Microsoft Store source and its terms of acceptance

The Windows collector inventories two winget sources: the community `winget`
repo and `msstore`. The Store source prints *"The `msstore` source requires
that you view the following agreements before using"* (terms of transaction +
the 2-letter region note) until those terms are accepted for the account that
runs winget. **Windows only persists that acceptance per user, never for the
`LocalSystem` account** under which the OCS agent runs, so a scan can hit that
notice on every run.

What the collector does about it:

1. every winget call already passes `--accept-source-agreements`;
2. when the notice is detected in a probe, the collector runs
   `winget source update --accept-source-agreements` **once per scan** to
   accept the terms automatically, then re-probes the source;
3. if Windows still refuses to persist the acceptance, the notice is logged
   once as a warning (*"source 'msstore' requires its terms to be accepted
   interactively… packages from this source are skipped"*) and the scan
   continues with the `winget` rows. It is never an inventory error, it never
   blocks caching, and it never prompts in a loop.

When even that is not enough, either accept the terms once in an interactive
session as the user who owns the machine (run `winget list --source msstore`
and answer `Y`), or skip the source entirely:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass `
  -File C:\ProgramData\OCSInventory\pkgmgr\winget-collector.ps1 -NoStoreSource
```

`-NoStoreSource` probes only the `winget` repo: Store apps are not inventoried,
but nothing else changes. Machines whose Store apps cannot be upgraded by
winget are unaffected either way, and Store packages that *are* upgradeable
stay addressable through the `winget` source when they carry an actionable id.

### Android

There is no Android provider yet, and no desktop-style package manager exists
on Android: installs go through `PackageInstaller` (silent only for a
device-owner app or F-Droid's privileged extension), and Play has no public
API for "what is the latest version". What is feasible — inventory with
provenance (`play` / `fdroid` / `sideload`) plus real drift detection against
the public F-Droid `index-v2.json` — is planned in
[`android-feasability.md`](android-feasability.md).

### Deploy time vs. finish time

Core's `Result.date_created` is the moment the deployment package was built, so
every target of a job carries the same timestamp forever — the agent updates
only `status`/`comment`. The results table therefore shows **Deployed** (core,
unchanged) next to **Finished (observed)**: the moment this extension saw a
machine's result change to Success or Error (migration `0013`). It is an
observation time with the resolution of the status refresh, not the agent's
clock; a machine still waiting shows a dash.

### Why a deploy can report "Success" instantly

`Success` means the generated runner exited 0, which covers the deliberate
no-ops: an **Install** on a machine that already has the package exits at once
(`ALREADY-INSTALLED`) without changing anything, an **Uninstall** of an absent
package does the same (`ALREADY-ABSENT`), and **Upgrade all** reports "no
applicable upgrade"/"not installed" as success. To move already-installed
packages, use **Upgrade**, not Install — the deploy dialog warns you when the
inventory says the package is already present on targets.

1.7.1 also fixed the reverse case: `winget list --id <id> --exact` exits
`0x8A150014` ("No packages found") on a machine that does *not* have the
package, and that used to abort an Install with `installed-package pre-check
failed` instead of installing it.

### Honest test limits

Status notes: every provider listed above ships as supported — dnf, pkg and
brew graduated from beta, and choco (Chocolatey), apk (Alpine) and nix are new.
Honest limits: **real FreeBSD `pkg` and real macOS `brew` machines remain
untested here** (fixture-based tests only, plus real-Debian apt end-to-end);
Chocolatey is verified against shims that emulate the documented CLI (`choco
list/outdated/pin/upgrade`, pinned packages, 3010/reboot output, non-zero
exits), not against a Windows host with a real Chocolatey install; apk is
verified against `apk-tools` 2.11+ compatible fixtures (`apk info -v`, `apk list
--installed`, `apk version -l '<'`) and never runs `apk update` itself, so it
reports what the existing `/var/cache/apk` index says; nix is verified against
both CLI families (flakes `nix profile` and classic `nix-env`) with fixtures.
On Windows, jobs without an explicit manager stay winget-only; `manager=choco`
selects the Chocolatey runner, `manager=brew` the WSL2 brew runner, and WSL
distros are per-user (the SYSTEM account may not access the user's distro).

## Releases

Tagged releases with the built extension tarball and its SHA-256:
[github.com/devilAPI/ocs-pkgmgr/releases](https://github.com/devilAPI/ocs-pkgmgr/releases).
`install.sh` upgrades in place; the release notes state whether a migration or a
re-run of `pkgmgr_setup` is required.

## Project layout

```
pkgmgr/                the extension (deployable as-is)
  README.md            full install / usage / permissions documentation
  backend/pkgmgr/      Django app (models, DRF API, services, migrations,
                       automation, collectors/runners for every OS)
  frontend/pkgmgr/     Vue module (components, locales en/fr/de)
tests/                 fixture-based test suites (bash + PowerShell)
docs/                  design notes, agent-side behavior, deployment,
                       performance review
STYLEGUIDE.md          the conventions shared with the other two extensions
AGENTS.md              conventions for (AI) contributors
release.sh             build the release tarball
```

## Credits

Built for the OCS Inventory NG 3.x extension system. Thanks to the OCS
Inventory project for the v3 backend and console, and to the package managers
whose CLIs this extension drives (`winget`, `choco`, `apt`, `apk`, `pacman`,
`flatpak`, `snap`, `nix`, `dnf`, `pkg`, `brew`).

## License

[MIT](LICENSE) — see the license file for details. Not affiliated with the
OCS Inventory NG project; this is an independent community extension for it.
