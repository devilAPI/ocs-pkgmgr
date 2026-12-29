# AGENT.md — agent-side behavior of the pkgmgr extension

How the OCS v3 agent (Dart) interacts with the pkgmgr extension on Windows,
Linux and macOS. Server-side behavior is documented in
[`pkgmgr/README.md`](../pkgmgr/README.md).

## Inventory (Template system)

At every inventory the agent fetches remote Templates and executes their
sections. `manage.py pkgmgr_setup` attaches three JSON sections to the core
OS templates (it never creates templates of its own):

| Section | Templates | Command |
|---|---|---|
| `PkgMgr WIN` | Windows (WIN) | `powershell -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\OCSInventory\pkgmgr\pkgmgr-collector.ps1` |
| `PkgMgr LIN` | Debian (DEB), RHEL (RHEL) | `/bin/bash /usr/local/lib/ocs-pkgmgr/collector.sh` |
| `PkgMgr MAC` | macOS (MAC) | `/bin/bash /usr/local/lib/ocs-pkgmgr/brew-collector.sh` |

The WIN section invokes `pkgmgr-collector.ps1`, a wrapper that combines
`winget-collector.ps1`, `choco-collector.ps1` (Chocolatey) and
`brew-collector.ps1` (Homebrew on WSL2) in that order: it runs them as
separate bounded processes and emits one combined JSON array — a failed or
not-yet-staged provider never suppresses the other providers' rows.
`PkgMgr LIN` covers apt, apk, pacman/yay, flatpak, snap, nix, dnf, pkg and
brew (Linuxbrew); `PkgMgr MAC` covers macOS brew.

Each collector emits one JSON row per installed/upgradeable package plus
machine-level state, mapped to template fields `PACKAGE_ID`, `NAME`,
`VERSION`, `AVAILABLE_VERSION`, `IS_UPGRADABLE`, `SOURCE`, `MANAGER`,
`SCOPE`, `PM_AVAILABLE`, `PM_VERSION`, `ERROR`, `MANAGER_AVAILABLE`,
`MANAGER_VERSION`, `MANAGER_ERROR`. The final three fields are optional
during rolling upgrades; the server prefers them over the legacy `pm_*`
fields. The server ingests the rows into `PkgMachineState` / `PkgInstalled`
(`backend/pkgmgr/ingestion.py`); agent-reported ids are validated at
ingestion (bounded ordinary tokens or exactly one safe `@scope/package`
form).

Behavior guarantees:

- No package manager on the machine → `pm_available: false` row, exit 0 —
  **inventory is never broken**.
- The Windows collector probes both winget sources (`winget` repo and
  `msstore`). The Store source prints its terms-of-transaction notice until
  those terms are accepted for the running account, and Windows never
  persists that acceptance for `LocalSystem`. The collector therefore accepts
  them automatically once per scan (`winget source update
  --accept-source-agreements`), re-probes, and otherwise logs the notice as a
  warning and skips the source: it is never an inventory error and never
  blocks caching. `-NoStoreSource` skips the source entirely.
- Scans are cached locally for one day; `-NoCache` forces a rescan. Winget
  uses `last-scan.json` and Brew uses `brew-last-scan.json`, so one
  provider cannot consume the other provider's cache. A **runner drops that
  cache after a successful action** (including a success that only awaits a
  reboot); otherwise the next inventory would re-report the pre-action state
  and the package would stay listed as upgradable until the TTL expires.
  Failed actions leave the cache untouched.
- Windows WSL capture uses bounded UTF-8/UTF-16LE/UTF-16BE decoding,
  including BOM-less output. Ambiguous winget scope metadata becomes
  `scope=unknown` with a warning; it does not mark winget unavailable or
  discard valid package rows.
- On Linux the collector probes apt, pacman, flatpak, snap, dnf, pkg and
  brew and reports one row per manager that is present; on Windows the
  combined wrapper reports winget rows plus brew-on-WSL2 rows; on macOS /
  Linuxbrew, brew formulae + casks.
- WSL distros are per-user: the Windows agent must execute the collector
  and the brew runner in the Windows user's context — SYSTEM may not
  access the user's default distro. Real WSL/brew, macOS and FreeBSD
  machines remain untested (fixture coverage only).

## Provisioning the collectors

The template sections invoke the collectors from fixed local paths. Roll
them out with the bootstrap packages:

```bash
python manage.py pkgmgr_setup --assign-to-group <asset_group_id>
```

This creates one deployment package per OS assigned to the chosen asset
group. The WIN bootstrap stages **every collector** (`winget-collector.ps1`,
`choco-collector.ps1`, `brew-collector.ps1`), **both runners**
(`pkgmgr-runner.ps1` — it also runs `-Manager choco` — and `brew-runner.ps1`)
**and the wrapper** (`pkgmgr-collector.ps1`) into
`C:\ProgramData\OCSInventory\pkgmgr\`; LIN stages `collector.sh` +
`runner.sh`, MAC stages `brew-collector.sh` + `brew-runner.sh` into
`/usr/local/lib/ocs-pkgmgr/`. Alternatively ship the scripts through any
software-distribution channel to the paths in
`backend/pkgmgr/config.json`.

The Windows bootstrap validates the full staging tree before making
changes and repairs ACLs on every directory and file with explicit .NET
ACLs. Full control is limited to SYSTEM, Administrators and the current
agent identity; inherited Users write access is removed. It deliberately
does not use the fragile recursive `icacls /inheritance:r` sequence, which
can leave child files with empty DACLs.

`pkgmgr_setup` **reconciles** the existing bootstrap actions/files:
unchanged successful Results are preserved, and only real content/action
changes re-arm the affected Results. Safe upgrade flow when scripts
changed:

```bash
python manage.py pkgmgr_setup --bootstrap-only --assign-to-group <id>
# wait for successful bootstrap Results on the target machines, then:
python manage.py pkgmgr_setup --assign-to-group <id>
```

The first run stages the new scripts without touching templates/schedulers;
the second (normal) run switches the template sections and scheduler rows
to them.

## Deployment (generated packages)

Every install/upgrade/uninstall/reinstall is a normal OCS deployment
package generated by the extension (same tables the
`/api/deployment/packages/` endpoint writes):

- Action 1 (**STORE**): the OS runner
  (`win/pkgmgr-runner.ps1` or `win/brew-runner.ps1` on Windows,
  `linux/runner.sh`, `macos/brew-runner.sh`) into
  the stage dir (`C:\ProgramData\OCSInventory\pkgmgr\` /
  `/usr/local/lib/ocs-pkgmgr/`)
  Runner selection on Windows is explicit: `manager=brew` selects
  `brew-runner.ps1` (WSL2); jobs without an explicit manager remain
  winget-only (`pkgmgr-runner.ps1`) — there is no combined runner.
- Action 2 (**STORE**, only when the UpgradeAll blacklist is non-empty): the
  generated `pkgmgr-upgrade-policy.txt` (one blacklisted package ID per line)
  into the same stage dir. A command line is capped at 200 characters by
  core, so the list cannot travel as an argument.
- Action 3 (**EXEC**): the runner from its absolute path with
  `-Mode <Install|Upgrade|UpgradeAll|Uninstall|Reinstall>
  [-PackageId <id>] [-Manager <hint>] [-CloseProcesses|-StopServices a,b,c]
  [-UpgradePolicyFile <staged policy path>]`
- one Result row per target machine

The runners:

1. Optional pre-step: gracefully close the flagged processes (close main
   window, wait the grace period from Settings, then stop), logging each.
2. Run the manager silently (`--silent --accept-package-agreements
   --accept-source-agreements --disable-interactivity` for winget;
   `-y`/`--noconfirm` equivalents elsewhere), machine scope where
   applicable.
3. Are idempotent: target already present → exit 0 with
   `ALREADY-INSTALLED` / `ALREADY-UP-TO-DATE` / `ALREADY-ABSENT`.
4. Exit contract: **0** success · **3010** reboot required · **1** action
   failure (Result comment carries the log tail) · **2** no usable package
   manager on the machine.

Core Result statuses are only **0/1/2/3** — the extension does not add a
reboot status. Exit 3010 arrives as a status-3 Result and is identified by
the bounded `REBOOT-REQUIRED:` comment marker (exact, case-sensitive prefix
within the first 64 characters); reboot-required Results are not retried as
ordinary failures. On Unix, exit statuses are eight bits, so exit 3010 is
observed modulo 256 (as 194) — the `REBOOT-REQUIRED:` marker mirrored to
stderr is authoritative there.

## UpgradeAll blacklist

Settings → *UpgradeAll blacklist* lists package IDs that `Upgrade all`, the
per-asset *Upgrade all* button and the automatic upgrade must never upgrade.
The list is applied on the machine with each provider's own lock, for the
duration of that action only, and released afterwards (also on failure):

| provider | mechanism | released with |
| --- | --- | --- |
| winget | `winget pin add --id <id> --blocking` | `winget pin remove` |
| choco | `choco pin add -n=<id>` | `choco pin remove -n=<id>` |
| apt | `apt-mark hold <id>` | `apt-mark unhold` |
| flatpak | `flatpak mask <id>` | `flatpak unmask` |
| snap | `snap refresh --hold=<id>` | `snap refresh --unhold=<id>` |
| dnf | `dnf versionlock add <id>` | `dnf versionlock delete` |
| brew | `brew pin <id>` (formulae) | `brew unpin` |
| pacman | `--ignore <ids>` on the upgrade line | nothing to release |
| apk | no exclusion flag: the runner upgrades the non-blacklisted ids one by one (`apk add --upgrade`) | nothing to release |
| nix | no exclusion flag: the runner upgrades the non-blacklisted names one by one (`nix profile upgrade <name>` / `nix-env -u <name>`) | nothing to release |

A lock an operator already set is never touched, and a package is only
locked when that provider actually has it installed. Where a provider offers
no usable exclusion — FreeBSD `pkg`, `dnf` without the versionlock plugin, a
`brew` cask — the runner refuses that provider's upgrade with a precise
message instead of upgrading a blacklisted package. apk and nix have no
exclusion mechanism at all, so their UpgradeAll path enumerates the installed,
non-blacklisted packages and upgrades exactly those (a blacklisted id is never
passed to the upgrade command). An unreadable policy file
fails the action closed.

## Scheduling

Scheduled auto-upgrades run server-side through the platform's automation
runner; on the agent side they are ordinary generated `UpgradeAll`
deployment packages — no agent-side scheduled task is needed.

## Runner pre-check exit-code contract (production-review pass)

- **winget**: `winget list --id <id> --exact` returns the not-found exit
  family (`0x8A15002B` / `-1978335189`) when the package is simply not
  installed; the runner treats that family — and an unrecognizable table
  — as "absent, continue", and fails closed on every other nonzero code.
- **Self-update notice**: `/pkgmgr/dashboard/` and `/pkgmgr/settings/` return
  `installed_version`, read from `backend/pkgmgr/extension.json` first (it
  ships with the deployed files) and only then from the core
  `extension.Extension` registry row, which keeps the version recorded at
  install time and goes stale after an upgrade (seen in practice: files at
  1.1.0, registry at 0.1.0);
  any lookup failure degrades to `""`. The console compares it against
  `https://api.github.com/repos/devilAPI/ocs-pkgmgr/releases/latest` in the
  browser (`lib/updateCheck.js`), caches the answer in `localStorage` for an
  hour, and never surfaces an error — a malformed tag or a rate-limited API
  means "no banner", not a broken dashboard. Keep the version in
  `backend/pkgmgr/extension.json`, `frontend/pkgmgr/lib/version.js`
  (CONSOLE_VERSION) and the Git tag in step, or the notice fires (or fails
  to fire) wrongly - a frontend test asserts the two files agree, and the
  Settings card names a mismatch as "restart the backend service". The banner is intentionally **not
  dismissible** - it clears only when the newer release is installed - and
  Settings carries a version card with the installed version, the latest
  release and an explicit failure reason plus a cache-bypassing "Check now",
  so a silent notice is diagnosable instead of invisible.
- **winget table parsing (locale)**: winget localizes its table output and
  there is no `LC_ALL` lever on Windows, so detection must not depend on
  translated words. `Find-WingetTableHeader` anchors on the dashed rule
  winget prints under every table header (pure punctuation), takes the
  line above it as the header, and `Resolve-TableColumns` derives the
  columns from that header's spacing (>= 2-space gaps, 1-space gaps as a
  fallback), mapping them to winget's fixed order Name, Id, Version[,
  Available][, Source]. Candidates are scored by how many rows yield a
  syntactically valid package id, so a wrong guess fails loudly instead of
  producing garbage. Output with no rule at all still falls back to the
  English keyword search. Keep every literal in these scripts **pure
  ASCII**: they ship as UTF-8 without BOM and Windows PowerShell 5.1
  decodes them with the ANSI code page, so a literal like `Verfügbar`
  would be corrupted before it could match anything.
- **winget sources**: the winget repo and the Microsoft Store are separate
  sources and a package is only addressable through the one that owns it,
  so the collector probes `winget list --source winget` **and**
  `--source msstore` and merges by id (the row keeps its source). The
  `winget upgrade` probe is deliberately unrestricted by source: it is
  the set of packages winget can upgrade regardless of who installed
  them. Store rows that carry no actionable id (raw `ARP\`/`MSIX\`
  paths) are skipped and logged; only an unusable id in the primary
  winget-repo source still fails the scan closed. Actions carry
  `-Source winget|msstore` (the backend resolves it from the package
  row), because naming the wrong shop makes winget report "no package
  found".
- **brew (WSL)**: `brew list --versions <id>` exits 0 (found) or 1 (not
  found) on a working brew; both are authoritative. Codes > 1 (crash,
  missing brew, watchdog timeout) are treated as "state unproven" and the
  action fails closed rather than guessing installed/absent.
- **Unix collectors/runners**: every script exports `LC_ALL=C LANG=C`
  before any package-manager call; output-label parsing is
  locale-independent. The pacman AUR probe uses `yay -Si` (exact id);
  check-only `flatpak update` invocations are non-interactive and never
  read the caller's stdin.

## Package freshness / quick scan

- Package rows only arrive with an inventory, so `PkgMachineState.last_scan` is
  as old as the last agent inventory (boot + core agent `frequency`). A queued
  deployment cannot run before the next agent contact — never promise otherwise.
- `quickscan.py` owns the light path: `ensure_scan_packages()` (one package per
  OS with a STORE + EXEC action, token on the command line),
  `stale_asset_ids()`, `assign_scan()`, `run_quick_scan()`.
- Scheduler row `pkgmgrQuickScan` (hourly, active only when the setting is on)
  is registered in `apps.py` + `automation_task.py` like the other two rows.
- `POST /pkgmgr/scan/` (token auth, `AllowAny`) and `POST /pkgmgr/scan/run/`
  (settings permission) are the only new entry points; both precede the router
  include in `urls.py`.
- Client scripts: `scripts/win/pkgmgr-scan.ps1`, `scripts/linux/pkgmgr-scan.sh`
  — they read the server URL from the agent config, run the collector, post,
  and always print one summary line (the deployment engine treats an empty
  output as an error).
