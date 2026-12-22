# ocs-winget-v3

Winget extension for **OCS Inventory 3.0** — inventory of winget packages and
pending upgrades, deployment of winget packages, "upgrade all" per machine /
tag / multi-tag, scheduled auto-upgrades via v3 automation, and a dashboard
with missing-updates drill-down.

Layout:

```
winget/               the extension (deployable as-is)
  README.md           install / usage / permissions / limitations
  backend/winget/     Django app (models, DRF API, services, mgmt commands,
                      migrations, automation task, PowerShell scripts)
  frontend/winget/    Vue module (plugin.js, components, locales en/fr/de)
docs/
  FINDINGS.md         Phase 0 recon note — verified against the actual v3
                      sources; deviations from the original plan documented
  AGENT.md            Windows-side behavior (collector, runner, packages)
tests/
  Test-WingetScripts.ps1   fixture-based tests for the PowerShell scripts
vendor/               shallow clones of the v3 repos used for verification
```

## Quick verification on this machine

```bash
pwsh -NoProfile -File tests/Test-WingetScripts.ps1   # PowerShell fixture tests
python3 -m py_compile winget/backend/winget/*.py     # backend syntax check
```

Backend unit tests (`winget/backend/winget/tests/test_services.py`) run
inside the OCS v3 backend test environment: copy the extension into
`extensions/`, `extensions install/enable winget`, then `pytest`.

## Status vs. acceptance criteria (§8 of the plan)

1. Extension installs/enables via the documented flow — implemented
   (extension.json, migrations, `winget_setup`); **not yet exercised against a
   live 3.0.0 server** in this environment.
2. Machines with/without winget report correctly — collector implemented and
   fixture-tested (exit 0, `winget_available: false` path covered).
3. "Upgrade all" creates packages via the deployment engine, closes only
   flagged processes, result semantics mapped — implemented; unit tests for
   package/action/Result creation included.
4. Tag and multi-tag unions with snapshotted targets — implemented and unit
   tested (dedup, snapshot at trigger time).
5. Dashboard pie + drill-down to machines with counts — implemented
   (apexcharts `dataPointSelection`).
6. Search & deploy by ID, idempotent re-runs — implemented (local index +
   free-text ID; runner idempotency fixture-tested).
7. Scheduled auto-update via v3 automation — implemented (runtime task
   registration + Scheduler row sync; see FINDINGS (d)).
8. en/fr/de translations complete (verified key-parity); routes/endpoints
   permission-gated; removal: `extensions uninstall` drops the extension data
   (FK cascades purge per-machine rows).
