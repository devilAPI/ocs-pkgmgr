# Android package management in pkgmgr — feasibility

**Scope:** research and plan only. No code was changed for this document, no
schema touched, no OCS core file modified. It answers one question: can the
pkgmgr extension manage packages on Android devices inventoried by the OCS
Android agent (the sibling project
[`OCSInventory-NG/AndroidAgent`](https://github.com/OCSInventory-NG/AndroidAgent)),
the way it does on Windows, Linux and macOS — and if so, for which "store".

Verdict up front:

| Store / source | Installed inventory | "Newer version exists" | Install / upgrade from the console |
|---|---|---|---|
| **F-Droid** (and any F-Droid-compatible repo, e.g. IzzyOnDroid, self-hosted) | **yes** (`PackageManager`) | **yes**, from the public signed `index-v2.json` | user-confirmed install only; silent only with F-Droid's *privileged extension* or a device-owner agent |
| **Google Play** | **yes**, incl. provenance via `installerPackageName = com.android.vending` | **no public API** (see §4) | store deep link, or silent only as device owner |
| Aptoide / Amazon / Accrescent | yes | Aptoide/IzzyOnDroid expose F-Droid-style or REST indexes | same limits as F-Droid |
| Sideloaded APKs (no installer) | yes, `installerPackageName = null` | n/a | nothing to compare against |

Short answer: **yes for inventory and version drift, "no" for a real package
manager.** Android has no user-space package CLI (`apt`/`winget` equivalents),
so pkgmgr cannot run an upgrade script on the device the way `pkgmgr-scan.ps1`
or `collector.sh` do. What is worth building is an Android "manager" whose job
is inventory + drift detection, with actions that are explicitly limited.

---

## 1. Why Android is different from every current provider

| | winget / apt / pacman / flathub … | Android |
|---|---|---|
| Installed list | CLI prints rows | `PackageManager.getInstalledPackages()` in the agent process |
| Available version | `winget upgrade`, `apt list --upgradable` | only an index file from a store (§3, §4) |
| Install/upgrade | CLI runs unattended as SYSTEM/root | `PackageInstaller` session: silent **only** for a device-owner app, otherwise a user dialog; or an F-Droid privileged system app |
| Uninstall | CLI | same rules as install |
| Our scripts | `collector.sh` / `*.ps1` staged by the deployment engine | **not usable**: the Android agent is an app, not a shell |

So an Android provider breaks two pkgmgr assumptions: the *collector is a
script the server ships*, and the *runner can execute unattended*. Both must
be answered in the design rather than papered over.

---

## 2. What the Android agent can report today (and what it needs)

The agent already inventories apps. For pkgmgr the interesting fields are all
available without root, from `PackageManager`:

| Row field | Source |
|---|---|
| `package_identifier` | `ApplicationInfo.packageName` (`org.fdroid.fdroid`) |
| `name` | `ApplicationInfo.loadLabel(pm)` |
| `version` (installed) | `PackageInfo.versionName` + `versionCode` |
| `source` | `installerPackageName` → `com.android.vending` (Play), `org.fdroid.fdroid` (F-Droid), `null` (sideload), an MDM/EMM package |
| `manager` | derived from `source`: `play` / `fdroid` / `sideload` |
| `scope` | constant `user` (Android apps are per-user by definition) |
| `pm_available` / `pm_version` | whether the store app is present at all |

Constraints to state openly:

- **`QUERY_ALL_PACKAGES` (Android 11+).** Enumerating every installed app needs
  it, and it is a *Play-policy-restricted* permission. Fine for an
  F-Droid-distributed or MDM-deployed agent; a Play-distributed agent needs an
  approved declaration.
- **`versionCode` is the only reliable ordering** — `versionName` is a free
  string (`1.2-beta`, `2026.01`), so comparisons must use the integer.
- The agent must be able to run a scan on demand (the quick-scan equivalent):
  a broadcast/JobIntent triggered by the deployment engine, or simply "report
  with the next inventory".

---

## 3. F-Droid: the one store with honest version data

`https://f-droid.org/repo/index-v2.json` is a signed JSON document listing every
package in every repo:

```json
{
  "packages": {
    "org.fdroid.fdroid": {
      "suggestedVersionCode": 1019050,
      "versions": { "1019050": { "manifest": { "versionName": "1.19.5" }, … } }
    }
  }
}
```

Per `packageName` this yields `suggestedVersionCode`, the versions map and the
APK URL/size/sha256 — exactly what `available_version` and `is_upgradable`
need. Three properties make this the right first target:

1. **Public, no account, no scraping** — and the same format is used by
   IzzyOnDroid and any self-hosted F-Droid repo, so one implementation covers
   several "stores".
2. **Server-side** — like the existing `winget-index.json` and brew index, the
   index can be fetched, cached and compared **by the OCS server**, not by
   every phone (battery, mobile data, and no need to ship a network stack into
   the agent).
3. **Signed**, with a `index-v1.jar` alternative, so a self-hosted repo works
   the same way.

Cost: the v2 index is large (tens of MB); it must be streamed with the same
bounds the other index refreshes use, and cached (`media/pkgmgr/indices/`).
Prefer the per-repo `entry.json` + `index-v2.json` combination, or the older
`index-v1.jar` (a zip containing `index-v1.json`) when the v2 file is too big.

---

## 4. Google Play: attribution only

Play has **no public API** for "what is the latest version of `com.foo`":

- the Play Store app itself talks to an internal protobuf endpoint that needs a
  Google account and a device check-in (this is what Aurora Store and similar
  clients emulate) — brittle, and against the ToS;
- scraping `play.google.com/store/apps/details?id=…` works occasionally and
  breaks silently;
- Play's own update path is `com.google.android.finsky` (Firebase Installations
  + protobuf) — not an interface third parties are meant to use.

Therefore: **Play is a provenance label, not an upgradable source.** An
"upgrade" for a Play app can only open the store page
(`market://details?id=<pkg>`, or `https://play.google.com/store/apps/details?id=<pkg>`
as a fallback) and let the user/Play handle it. This must be visible in the UI,
not hidden behind a button that looks like the Windows "Upgrade".

---

## 5. What "upgrade" can mean, and what it cannot

| Mode | Requires | pkgmgr can do |
|---|---|---|
| Open the store page | nothing | yes — the row action sends an intent; result is "handed to the store", never "upgraded" |
| `PackageInstaller` session with user confirmation | nothing (user taps *Install*) | yes, but it is a prompt on the device: the job result must say "awaiting user confirmation", not "Success" |
| Silent install/update (`PackageInstaller` + `UPDATE_PACKAGES_WITHOUT_USER_ACTION`) | the agent is **device owner** (MDM/EMM enrolment) | yes, but only in that deployment; gate it behind a per-machine capability flag |
| Silent install through F-Droid privileged extension | system app flashed on a custom ROM | not our code path — F-Droid does the update, we only report it |
| Uninstall | same as install | same rules (device owner: silent; otherwise user prompt) |

The honest UI contract: a pkgmgr job on an Android machine reports
`Success` only for what actually happened (store opened, user prompt shown,
silent install completed); the pending user tap is `pending user action`, which
the deployment engine already has as a non-success status.

---

## 6. Proposed design (phased)

**Phase 0 — naming and limits (no code risk)**
Two manager keys, decided by provenance, not by store API:
`play` and `fdroid` (plus `sideload` if you want the third bucket).
Manager choices, `MANAGER_ORDER`, `manager_*` locales, the dashboard colour
map and the README matrix row are mechanical — the same shape as the nix /
choco / apk work already in flight.

**Phase 1 — inventory (smallest useful slice)**
- agent: emit a pkgmgr section for Android with the rows of §2,
  `manager` from `installerPackageName`, `is_upgradable = false` everywhere,
  `scope = user`;
- server: an Android template section (`PkgMgr AND`), OS key for Android in the
  template/OS mapping, `MANAGER_CHOICES` additions, then the normal ingestion
  path — the Machines tab, Installed packages, dashboard buckets and the
  per-asset tab all work unchanged;
- no runner, no quick-scan script; the "collector" is the agent itself.

**Phase 2 — F-Droid drift detection**
- server-side index refresh for each F-Droid-compatible repo (reuse the
  repository-index machinery being added for `repoindex.py` and the existing
  `refresh_package_index` pattern): cache `suggestedVersionCode` per
  `packageName`;
- ingestion compares `versionCode` → real `available_version` + `is_upgradable`
  for `manager = fdroid` rows;
- play rows keep `is_upgradable = false` and get the store link instead.

**Phase 3 — actions (opt-in, deployment-dependent)**
- row action "Open in store" for `play` rows (intent, no server state);
- for `fdroid` rows: "Ask the user to install" (PackageInstaller prompt) and,
  only when the agent reports device-owner capability, "Silent update";
- the capability must come from the agent (`pm_available`, `scope`, a
  `device_owner` flag), never be assumed.

**Phase 4 — optional extras**
- Obtainium-style GitHub/Forgejo release checks for sideloaded apps (per-repo
  releases API, same caching as F-Droid);
- Aptoide/Amazon as additional index readers;
- Play version checks **only** if a supported API appears — until then, no.

---

## 7. Effort and risk

| Work | Where | Size | Risk |
|---|---|---|---|
| Phase 1 inventory | Android agent (Kotlin/Java) + template section + manager keys | medium | low — read-only |
| Phase 2 F-Droid index | server (`repoindex`-style reader + cache) | medium | low if bounded like the existing indexes |
| Phase 3 actions | agent (`PackageInstaller`, intent) + two UI actions | medium/large | **high** — silent install only works for device-owner deployments; must be reported honestly |
| Phase 4 extras | server | small each | low |

Biggest non-technical risk: expectations. "Manage packages on Android like on
Windows" is not achievable without MDM enrolment or a rooted/custom-ROM fleet.
The honest product statement is: *pkgmgr shows which apps are outdated, where
they came from, and hands the update to the store — silently only on
device-owner devices.*

---

## 8. Recommendation

1. Do **Phase 1 + Phase 2** (inventory + F-Droid drift). That is the 80 % of
   the value with no policy risk, and it needs no privileged deployment.
2. Treat **Play as attribution only**; the row action opens the store page.
3. Offer **Phase 3 silent installs** as an explicit, capability-gated option
   for MDM fleets — never as the default, never implied by a green "Upgrade"
   button.
4. Keep the Android agent's own `QUERY_ALL_PACKAGES` distribution reality in
   mind before promising this to Play-distributed deployments.

Nothing above requires a change to OCS core: it is template sections, manager
keys, one agent report and server-side index reading — the same extension
surface pkgmgr already uses for the eight desktop providers.
