# OCS v3 Extension Suite — Style Guide

This file is **identical in all three repositories** of the suite:

| extension | repository | scope |
|---|---|---|
| **PkgMgr** | [ocs-pkgmgr](https://github.com/devilAPI/ocs-pkgmgr) | package manager inventory, deployment and update management |
| **WinUpdate** | [ocs-winupdate-v3](https://github.com/devilAPI/ocs-winupdate-v3) | Windows Update inventory and on-demand actions |
| **RunSchedules** | [ocs-runschedules](https://github.com/devilAPI/ocs-runschedules) | manual run of automated actions |

It records every convention the three extensions share. **A change to a shared
convention must be applied to all three repositories in the same change set.**
Where this guide and the OCS core console disagree, the core wins and this guide
is corrected.

Contents
1. [Baseline and precedence](#1-baseline-and-precedence)
2. [Native OCS objects first](#2-native-ocs-objects-first)
3. [Repository layout](#3-repository-layout)
4. [Backend conventions](#4-backend-conventions)
5. [Frontend conventions](#5-frontend-conventions)
6. [Component inventory](#6-component-inventory)
7. [CSS tokens and styling](#7-css-tokens-and-styling)
8. [Interactive elements: links, tables, chips, modals](#8-interactive-elements-links-tables-chips-modals)
9. [Charts](#9-charts)
10. [Localization](#10-localization)
11. [Settings tab and the "Version & updates" card](#11-settings-tab-and-the-version--updates-card)
12. [README skeleton](#12-readme-skeleton)
13. [Testing contract](#13-testing-contract)
14. [Decisions log](#14-decisions-log)

---

## 1. Baseline and precedence

**PkgMgr is the design baseline**: it is the newest extension and defines the
provider-abstraction, inventory/deployment and settings patterns the others
follow. Where PkgMgr's own code is not yet consistent, the best existing
implementation in the suite wins — usually WinUpdate, which is the most mature
extension and defines the "Version & updates" card, the settings layout and the
hardening conventions.

Precedence, highest first:

1. **OCS core** — its components, routes, tokens, permission model.
2. **This guide** — the agreed suite conventions.
3. **PkgMgr** — the baseline extension.
4. **WinUpdate** — for patterns PkgMgr has not defined yet.
5. **RunSchedules** — for operator-action patterns (locking, audit trail).

Anything decided against this order goes in the [decisions log](#14-decisions-log).

## 2. Native OCS objects first

Everything an extension adds must look and behave as if it shipped with OCS.

- **Console integration** — register pages, menu entries and asset-detail tabs
  through the documented plugin API (`addRoute`, `addMenuItem`,
  `registerSlot`, `installDetailTab`). No parallel navigation, no custom shell,
  no iframes.
- **Data** — store rows against core entities using the documented FKs
  (`asset`, deployment package/action/result, scheduler). Never clone a core
  entity into an extension table.
- **Execution** — machine work goes through the core deployment engine;
  scheduled work through core automated actions and the `automation` management
  command; ingestion through the Template/custom-data system. No side channels,
  no extension daemons where the platform has a mechanism.
- **Permissions** — the core profile/permission system only. No extension-local
  roles, no `AllowAny` except a documented shared-secret ingest endpoint.
- **Look and feel** — reuse core components and tokens; when core defines a
  pattern (page header, tab bar, status colour, empty state, pagination,
  toast), copy it exactly instead of approximating it.

## 3. Repository layout

All three repositories have the same top level:

```
<ext>/backend/<app>/      Django app (models, views, services, migrations, scripts)
<ext>/frontend/<app>/     Vue module (components, lib, locales, plugin.js)
tests/                    fixture-based suites, run from the repo root
docs/                     design notes, findings, performance evidence
install.sh  release.sh  README.md  STYLEGUIDE.md  LICENSE
```

`<ext>/frontend/<app>/` always contains exactly:

```
plugin.js                 registration entry point, wrapped in an IIFE
components/               one file per view/modal, template as a JS string
lib/                      shared, Django-free helpers (see §5)
locales/{en,fr,de}.json   one namespace per extension (see §10)
tests/                    package.json + node --test files for the lib layer
```

`plugin.js` shape (identical in all three):

```js
;(() => {
    window.OCS_EXTENSIONS = window.OCS_EXTENSIONS || {}
    window.OCS_EXTENSIONS["<app>"] = {
        async register(api) {
            // 1. locales (Promise.allSettled - one bad locale drops one language)
            // 2. routes   (try/catch - a bad import must not kill the menu)
            // 3. menu     (try/catch, gated by api.hasPermissions)
            // 4. asset slot + detail tab (each its own try/catch)
        },
    }
})()
```

## 4. Backend conventions

### Structure

| file | responsibility |
|---|---|
| `models.py` | extension-owned tables, `MANAGER_ORDER`-style display order constants |
| `serializers.py` | `ModelSerializer` + `SerializerMethodField` for derived fields |
| `views.py` | viewsets/APIViews, permission classes, pagination, CSV export |
| `urls.py` | custom paths **before** `path("", include(router.urls))` |
| `services.py` | pure logic: target resolution, command building, ingestion |
| `automation_task.py` | the core automation task class(es) |
| `management/commands/<app>_<verb>.py` | one verb per command |

### URLs

- Prefix: mounted by core as `/api/extensions/<app>/` — never hardcode it.
- Router basenames: `<app><model>` (`pkgmgr` + `package` → `pkgpackage`).
- **Every `name=` starts with the app name**: `pkgmgr-dashboard`,
  `winupdate-settings`, `runschedules-runs`. No legacy prefixes.
- Lower-case, hyphen-separated path segments (`repositories/refresh/`,
  `scan/run/`). No snake_case in URL paths.
- Custom action paths are registered **before** the router include, or the
  router detail route swallows them.

### Permissions

- `DefaultModelPermissions` on every viewset; a `perms_map` subclass when POST
  must map to `change_*` rather than `add_*` (PkgMgr `SettingsChangePermissions`).
- Explicit `message="…"` on any hand-written `BasePermission`.
- Scope mixins (`AssetScopeMixin`) on every asset-facing queryset, so a scoped
  operator only ever sees their own machines.
- `AllowAny` is allowed on exactly one endpoint per extension: the token-protected
  ingest/scan receiver, and the token is compared with `compare_digest`.

### Pagination, bounds, batching

- One pagination class per extension, `default_limit = 100`,
  `max_limit` between 200 and 1000, offsets validated **before** `COUNT(*)`.
- Every list endpoint is bounded; every client-side reader follows `next` until
  a hard ceiling and then shows a visible truncation warning — never silent
  truncation.
- Free-text search: an explicit field tuple plus `MAX_SEARCH_TERMS`, AND-ed
  words. Never DRF `SearchFilter` with an unbounded field list.

### Worker / locking

Two mechanisms are in use; both are correct, and an extension picks one and
documents it:

1. **Owner token + heartbeat** (WinUpdate `worker.py`, RunSchedules `runner.py`)
   — preferred for work that can run in a separate process: claim row with
   `owner_token` + `heartbeat`, stale claim taken over after
   `CLAIM_STALE`, release is owner-conditional, takeover marks the orphaned run
   failed.
2. **PostgreSQL advisory lock** (PkgMgr `automation_task.py`) — for work that
   runs inside the core automation command: `pg_try_advisory_lock(<constant>)`
   with a `select_for_update` fallback, released in `finally`.

**Never** use `Scheduler.last_execution` as a mutex, and never a `LocMem` cache
lock (wrong across workers).

### Automation task registration

`apps.ready()` must both `setattr` the task class on `automation.tasks` **and**
install the `sys.modules["automation.tasks.<TASK_NAME>"]` shim, because the
core resolves the dotted path with `import_string`:

```python
setattr(core_tasks, TASK_NAME, MyTask)
sys.modules[f"automation.tasks.{TASK_NAME}"] = core_tasks
```

A missing shim makes `manage.py automation` fail with `ModuleNotFoundError`.

### Search sources

A provider's catalog is served one of two ways, and it says which:

1. **Console-built index** (`MEDIA_ROOT/<app>/<provider>-index.json`, built by
   the extension's refresh-index action and the maintenance task) when the
   upstream has no query API or the console must answer without asking a
   client — winget, brew, apk. Index files are replaced atomically under
   `index_lock`; a partial build preserves the previous file and reports
   failure.
2. **Live upstream source**, bounded and cached per query — apt
   (packages.debian.org HTML), pacman (AUR RPC), flatpak, snap, dnf, pkg,
   choco, nix (nixpkgs search backend).

Rules that apply to both: never invent an identifier (the id is what the
runner executes), dedupe by identifier, cap at 50 results, and **never let a
broken/unbuilt source look like "no such package"** — an index reports
`<provider>_index_available: false` + `partial: true`, a live source raises
`UpstreamSearchUnavailable`, and the API surfaces both as `upstream_note` or
the per-index flag so the console can explain the empty result set.

### Deployment path

- Machine work is a core deployment package: `STORE` action (file into
  `%ProgramData%\OCSInventory\<app>\` or `/usr/local/lib/ocs-<app>/`) + `EXEC`
  action, one `Result` row per target.
- Runner scripts: `<app>-runner.ps1` / `runner.sh`, parameters in the same
  order, log directory under the extension's stage dir, exit-code mapping
  (`0` ok, `3010`/`REBOOT-REQUIRED:` reboot, other codes `FAILURE exit=<code>`),
  and the last log lines copied into the Result comment.
- Renaming a script that agents already have requires a deprecated shim under
  the old name for one release.

### CSV export

- Server-side, `StreamingHttpResponse`, chunked (500 rows), never materialised.
- Formula-injection protection: prefix any cell starting with `=`, `+`, `@`,
  tab, CR or LF with `'`.
- Throttled (`30/min` per user), permission-mapped, scope-mixed, filename via
  `Content-Disposition`.
- Frontend: `lib/csvExport.js` downloads the blob, honours the filename header
  and aborts on tab change. Do not use the core Datatable's client-side export
  for large tables.

### Audit logging

Operator actions (rollout, manual run, scan request, prune, repository change)
log **who** did it via `logging.getLogger("extensions.<app>")` **and** persist
an audit row (`created_by`/`requested_by` FK). Never log secrets or full target
lists; log the operator and the counts.

## 5. Frontend conventions

- Every component is a `.js` module exporting
  `createComponent(api)` returning the Vue options object with a template
  string. No `.vue` files, no build step.
- `lib/` is Django-free and extension-agnostic. The suite-shared files are
  **identical copies** in all three (the extension system has no shared package
  mechanism — verified: extensions are served from `public/extensions/<app>/`
  and cannot import from each other):
  `lib/version.js`, `lib/updateCheck.js`, `lib/request.js`, `lib/csvExport.js`,
  `lib/format.js`.
- HTTP goes through one layer: `lib/request.js` (`LatestRequestGate`,
  `requestWithRetry`, `throwIfAborted`, `backoffDelay`, `parseRetryAfter`).
  A component that only ever fires one request may use `api.generic` directly,
  but anything re-firing on user input uses the gate.
- Failure isolation: a reload failure with rows on screen becomes a dismissible
  `alert-warning`; only a failure with nothing to show becomes a blocking
  `Alert`. Never blank a working table.
- The asset-detail tab is installed with **axios interceptors** that clone the
  response before injecting the synthetic category — never by monkey-patching
  `http.get`, and never by polling the DOM for the category to appear.

## 6. Component inventory

| need | component | notes |
|---|---|---|
| page shell | core `PageHeader` + `<div id="<app>-page" class="container-xl">` + `<div class="page-body <app>-page">` | no custom header |
| tabs | `nav nav-tabs mb-3` inside the page body | order: §6 below |
| data table | core `Datatable` | custom markup only when the core table cannot express it |
| loading | core `Loader` | never a bare spinner |
| message | core `Alert` for blocking, `alert alert-*` for inline | |
| empty state | one pattern per case: `Alert variant="info"` inside a card, `<td colspan="N" class="text-muted text-center">` inside a table | |
| status | `badge text-bg-<variant>` (Bootstrap 5.3) or `text-<variant>` in tables | one mapping helper per extension in `lib/` |
| confirmation | core modal markup (`modal d-block` + `rgba(0,0,0,.5)` backdrop) | same markup as the repository rollout dialog |
| asset link | `<router-link :to="{ path: '/inventory/asset/' + id }">` or a `btn btn-link p-0 text-decoration-none` with `$router.push` | see §8 |
| version card | `lib/version.js` + `lib/updateCheck.js` | see §11 |

Tab order is fixed: **Dashboard → data tables → actions/jobs → Settings**, and
Settings is always last. Tab labels are locale keys `<app>.tab_<key>`.

## 7. CSS tokens and styling

- Bootstrap 5.3 utility classes plus the core console tokens only. No external
  CDN, no icon font, no per-extension stylesheet.
- Where a component needs its own geometry (column widths the core Datatable
  cannot express), the CSS is a small module-level constant rendered into the
  component template and scoped by a unique wrapper class
  (`pkgmgr-installed-dt`). Positional CSS requires a fixed column set —
  disable column hiding on such a table.
- Provider/status colours are fixed constants per extension, never derived from
  sort order, so a chart slice or badge keeps its colour when counts change.

## 8. Interactive elements: links, tables, chips, modals

These must be *identical* in all three extensions.

- **Asset links** — a machine name in a table is either a core route link
  (`/inventory/asset/<id>`) or a drill-down filter on the current table, never a
  third behaviour. Styling: core link colour, underline on hover only. Never a
  coloured button inside a cell unless the whole column is the action column.
- **Tables** — one core `Datatable` per page where possible, with identical
  column-header styling, sort indicators, row hover, pagination, filter bar and
  loading skeleton. Custom `<table class="table ...">` is allowed only inside a
  card, for a short preview list, and then it uses the same classes as the core
  table.
- **Buttons** — `btn-primary` for the single main action, `btn-secondary` for
  neutral actions, `btn-outline-danger` for destructive row actions,
  `btn-sm` inside tables, `disabled` + spinner while in flight. Same wording
  for the same action: "Run now", "Deploy", "Upgrade", "Save", "Cancel".
- **Chips** — `badge text-bg-secondary` for counts, `badge text-bg-warning` for
  caveats, status text (`text-success`/`text-warning`/`text-danger`) inside
  tables. No custom chip markup.
- **Modals** — same markup and footer order (Cancel left, primary right), same
  backdrop, `role="dialog"` + `aria-modal="true"`, close button top right.
- **Drill-downs** — chart slice or row → filtered table, with the filter shown
  as a dismissible chip above the table and the same "clear" affordance
  everywhere.
- **Empty states** — a sentence in the active language, never a bare dash.

## 9. Charts

- ApexCharts only (as vendored by the console), no second chart library.
- Same palette constants per extension (fixed per provider/status), same
  legend position, same tooltip formatting, same height constants.
- Every chart slice/bar is clickable and drills into a filtered table view that
  shows the same numbers as the chart (`gte_50` slice → `?updates_gte=50`).
- Charts sit inside cards with the same header/body padding as tables.

## 10. Localization

- One file per language: `locales/en.json`, `fr.json`, `de.json`.
- **Exactly one top-level namespace**, equal to the app name:
  `{"pkgmgr": {...}}`, `{"winupdate": {...}}`, `{"runschedules": {...}}`.
  Nothing outside it — no `category.*` keys, no second root key.
- Flat `snake_case` keys, grouped by prefix: `tab_`, `col_`, `status_`,
  `settings_`, `version_`, `scope_`, `job_`, `result_`, `error_`, `hint_`.
- Same meaning → same key name in all three
  (`version_installed`, `version_check_now`, `update_available`, `view_on_github`,
  `dismiss`, `refresh`, `generic.save` from core).
- Every language complete; a test asserts the three files have identical key
  sets, and CI must fail otherwise.
- Indentation 2 spaces, one key per line, file ends with a newline.

## 11. Settings tab and the "Version & updates" card

Every extension has a **Settings** tab, last in the tab bar, with the same card
stack: (1) connection/behaviour, (2) automation-related settings, (3) blacklist
or exclusion editor, (4) **Version & updates**, (5) links/help.

The "Version & updates" card is a **single shared implementation** — identical
code, differing only in the extension name and the GitHub repository it checks:

- Title: `<app>.version_title` — `"Version & updates"` in en, `"Version &
  Updates"` in de. The card sits in the Settings tab (RunSchedules shows it at
  the bottom of the page instead: recorded decision, see §14).
- Rows: backend version actually loaded, console version from `lib/version.js`,
  latest GitHub release.
- `lib/version.js` exports `CONSOLE_VERSION`, kept in step with
  `backend/<app>/extension.json` by a test.
- `lib/updateCheck.js`: `UPDATE_CHECK_TTL_MS = 1h`, cached in `localStorage`,
  best-effort (returns `null` offline), `fetchLatestRelease({force})` bypasses
  the cache, `isNewerVersion` fails closed.
- Two failure hints, always present: *backend reports no version* (deployment
  half-finished / server not restarted) and *console and backend differ*
  (restart the application server).
- A failed manual check **keeps the previously shown release**; it never
  clears it.
- The dashboard shows a **dismissible** update notice
  (`alert-dismissible` + `btn-close`); the dismissal is remembered per release
  version in `localStorage` and returns for the next release.

## 12. README skeleton

All three READMEs use this heading sequence (H1 at the top, after the badge
block):

```
# ocs-<name>
## Why
## Extension suite
## Capabilities            (table)
## Architecture            (ASCII diagram)
## Installation            ### Installer (recommended) / ### Manual installation
## Usage
## Production hardening
## Configuration           (optional, if the extension has settings)
## API                     (endpoint table)
## Localization
## Testing
## Compatibility and limits
## Releases
## Project layout
## Credits
## License
```

`## Extension suite` names and links the other two repositories. Tone: factual,
hardening-first, no marketing language. Every number in a "Testing" section is
the number the suite actually reports.

## 13. Testing contract

- Suites live in `tests/` at the repo root and run without root, VM or a live
  package manager; the Django suite runs against a PostgreSQL-backed OCS server.
- Every documented count is real: a stale count is a documentation bug.
- Frontend: `node tests/test-frontend-fixes.mjs` (or `node --test tests/` in the
  extension's own `frontend/<app>/tests/`) plus a **template compile check**
  (`@vue/compiler-dom`) so a broken tag in a JS-string template fails in CI.
- A version check asserts `lib/version.js` and `extension.json` agree.
- Locale key-set equality across en/fr/de.
- Migrations: `makemigrations --check` must report no changes; a released
  migration is never edited.

## 14. Decisions log

| decision | choice | why |
|---|---|---|
| Baseline | PkgMgr | newest, provider abstraction is the direction |
| Folder names | `backend/<app>/`, `frontend/<app>/` | identical in all three |
| Shared lib copies | vendored identical files | the extension loader cannot import across extensions (`public/extensions/<app>/` only) |
| Update notice dismissal | persisted per release version | avoids nagging, returns for a new release |
| Version card placement | Settings tab; RunSchedules keeps it page-bottom | RunSchedules has no Settings tab of its own |
| Settings POST permission | `change_*` via `perms_map` | an extension does not `add` settings rows |
| Large-table export | server-side streaming CSV | client-side export truncates and cannot sanitise formulas |
| Locking | owner token + heartbeat, or advisory lock in-command | both survive multiple workers; never `Scheduler.last_execution` |
| Script renames | deprecated shim for one release | queued deployment packages reference the old name |
| Table column geometry | positional CSS + fixed column set | the core Datatable exposes no per-column width |
| Asset-detail tab | axios interceptors, cloned response | monkey-patching `http.get` mutates shared responses |
| Tags vs asset groups | separate target types: `asset_group` / `multi_group` (ids, `asset.AssetGroup`) and `tag` / `multi_tag` (values, administrative-data `TAG`) | a tag is the value of the core `TAG` administrative-data field, an asset group is `asset.AssetGroup`; one target type for both deployed to the wrong machines |
| Tag target payload | strings, never ids | a tag is a name; ids and values are different namespaces and a numeric tag is rejected |
| Tag lists | `GET <ext>/tags/` with `{tags:[{value, machines}], configured}` | the picker must show the values that exist on the fleet, and "no TAG field" is a normal state, not an error |
| Console permission codenames | always `<app>_<codename>` (e.g. `pkgmgr_view_pkgmachinestate`), never Django's dotted `app.codename`; accept both at the check site | core's `myaccount/` joins `app.codename` with an underscore into `localStorage.permissions`, so a dotted literal never matches and silently hides the gated UI |
| Legacy target rows | data migration renames `tag`→`asset_group`, `multi_tag`→`multi_group` | existing rows always meant asset groups; the migration preserves meaning and leaves value-based rows alone |
