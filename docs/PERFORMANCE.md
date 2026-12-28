# PERFORMANCE.md — performance-engineer review of the pkgmgr extension

Every statement below is labelled **[measured]** (observed in a benchmark
run) or **[hypothesised]** (reasoned expectation, not yet measured). Do not
cite hypothesised numbers as fact, and do not extrapolate fleet ceilings
from this document.

## Fixture and method [measured]

All measured numbers come from an **isolated PostgreSQL fixture** with:

- 10,000 assets
- 10,000 available APT states
- 1,000 catalog rows
- 100,000 installed rows, of which 30,000 upgradable

Each view was run **three times after warm-up**; medians and ranges below
are over those three runs. Query counts are Django ORM queries per request;
bytes are response payload sizes; peaks are `tracemalloc` peaks.

## Measured results [measured]

| View | Median wall time | Range | Queries | Response bytes | tracemalloc peak |
|---|---|---|---|---|---|
| Dashboard | 0.100201 s | 0.096776–0.120990 s | 14 | 2,375 | 61,596 |
| Global `gte_50` drilldown, limit 100 | 0.020782 s | 0.018492–0.022345 s | 3 | 14,597 | 93,149 |
| Installed, limit 500 | 0.134844 s | 0.131354–0.138957 s | 2 | 183,525 | 1,797,506 |
| Prune no-op | 0.009465 s | — | 1 | — | — |
| DB search cache, mocked miss | 0.003568 s | — | 9 | — | — |
| DB search cache, hit | 0.000568 s | — | 1 | — | — |

The search-cache miss performs exactly **one upstream call**; the hit
performs none.

Small-rig baseline for comparison [measured]: dashboard 8 queries /
~0.018 s, installed 2 queries / ~0.025 s. A real (old) APT upstream call
measured ~0.579 s, dominated by network — not by local processing.

### Live rig smoke [measured, single requests]

These are correctness/availability observations, not benchmark runs:

- `GET /pkgmgr/search/?manager=apt&q=bash` returned HTTP 200 with 22
  results in **0.268677 s** on the shared rig. This includes the current
  catalog/upstream/cache path and is not directly comparable with the old
  upstream-only ~0.579 s observation.
- Job preview returned HTTP 200; retry-preview of a job with a pending
  Result returned HTTP 409. These establish behavior, not latency
  percentiles.
- Windows agent inventory plus forced ingestion produced 28 unique winget
  rows and 3 pending upgrades; standalone and combined collector output
  contained no NUL bytes or `\u0000` escapes, with and without cache.

## Ranked optimization candidates

Ranked by expected gain, with the ceiling of what each candidate could
realistically save:

1. **Bounded per-provider Top-10 queries** [hypothesised]. Replacing the
   dashboard's top-pending aggregation with bounded per-provider Top-N
   queries keeps the total at a constant 14 queries. Expected-gain
   ceiling: the entire dashboard view measures ~0.10 s, so this candidate
   can never save more than ~0.10 s — and only on the dashboard.
2. **Installed serialization** [hypothesised]. The installed view (limit
   500) shows the largest measured memory peak (~1.8 MB tracemalloc) and
   the largest payload (183,525 bytes) of all measured views — the biggest
   single measured target for serialization/streaming work.
3. **Concurrent upstream misses** [hypothesised, unmeasured]. The DB-backed
   search cache shares completed results across workers but does not
   coalesce in-flight requests, so concurrent misses can duplicate upstream
   I/O. Likely network-bound (compare the ~0.579 s real APT upstream call),
   but no concurrent measurement exists yet.
4. **Large-job / Result paths** [unmeasured]. There is no benchmark for
   large job creation or bulk Result inserts (batched at 100); nothing can
   be claimed about their cost in either direction.

## Limits of this review [measured scope]

- Development backend only; **no production WSGI/concurrency run**.
- **No 50k/500k-asset fixture** — all numbers are from the 10k-asset
  fixture above.
- **No controlled fresh real APT network benchmark** — the 0.268677 s
  rig smoke above is one request, while the ~0.579 s upstream figure is an
  old small-rig observation. Neither provides p95/p99 or concurrency data.

## First next measurement

Run **concurrent real APT searches** against the fixture and record:

- worker count,
- upstream call count (to quantify duplicated I/O on concurrent misses),
- p95 wall time.

Until that run exists, candidate 3 stays hypothesised.

## Ingest hot path (production-review pass, measured design change)

Per-row `PkgInstalled.objects.update_or_create` (2 queries per package
row per asset per hour) was replaced by one
`bulk_create(update_conflicts=...)` upsert per asset plus one bulk stale
delete: an 800-package machine drops from ~1,600 queries per ingest to a
constant handful. Catalog `get_or_create` races are retried on
`IntegrityError` instead of rolling back the asset's whole ingest.
Job creation and package build now share one transaction; retention uses
`Exists()`-annotated batch queries instead of per-package Result lookups.
Not yet re-measured at fleet scale — the earlier per-row costs dominated
the hourly ingest window, so the ceiling of this change is that whole
window.
