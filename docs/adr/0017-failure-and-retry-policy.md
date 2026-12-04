# ADR-0017: Failure and retry policy

- **Status:** Accepted (amended 2026-12-04)
- **Date:** 2026-12-04

## Context

The pipeline depends on seven external sources, an object store, a remote catalog and a remote
database. Some failures are temporary (timeouts, HTTP 429 or 5xx, an overloaded server that
answers with a web page, a catalog commit conflict) and go away on their own; others are data
errors (a changed format, a missing city, a failed test) that fail the same way on every attempt.
Retrying data errors wastes time and hides them; not retrying temporary errors makes the nightly
run fail for nothing. A failure in one source should not stop the others, and the public site must
never show partial or untested data.

The rules grew over Phase 1 (recorded in [ADR-0012](0012-dev-on-laptop-prod-on-github-actions-single-writer.md),
the runbook and the code); this ADR records them in one place.

## Decision

- **HTTP level:** every source uses one session (`ingestion.common.http`) with timeouts and
  retries with exponential backoff on connection errors and HTTP 429/500/502/503/504.
- **Source level (runner):** a failing source is retried **twice, 60 s apart, only if the error is
  temporary** (`is_transient`: network errors, HTTP 429/5xx, storage and catalog connection
  errors and commit conflicts, and `SourceUnavailableError`, raised when a source answers with
  something that is not data, such as an HTML page from CBAR or a non-JSON answer from
  Open-Meteo). Data and validation errors fail at once.
- **Come back later:** a source that asks to wait (Wikidata `maxlag`, `TryLaterError`) is
  reported as **deferred**, not failed, and stays due for the next run.
- **Isolation:** a failed source does not stop the other sources or the dbt build; the site gets
  everything that did load, and the run is still marked failed.
- **Quality gate:** a failing dbt model or test stops the publish, so the site keeps the last good
  data. The publish verifies row counts in every copy and moves `api.last_updated` only after a
  verified publish.
- **Visibility:** the job summary names the first failed step, the failing sources and dbt nodes;
  `ops.pipeline_runs` keeps them; GitHub emails a failed run. On the laptop, the Airflow DAGs
  retry tasks themselves (typically 2 or 3 times, 5 minutes apart).
- **Reruns are safe:** every step is idempotent ([ADR-0016](0016-ingestion-raw-files-then-bronze.md)),
  so the fix for a transient failure that outlived the retries is the next nightly run or a
  manual rerun.

## Alternatives considered

- **Retry every error:** simpler, but a data error costs every retry before it surfaces, and the
  run gets slower without getting healthier.
- **Fail fast on the first error:** clear, but one flaky source would stop the whole night's
  update, including sources that worked.
- **Publish whatever was built, tests or not:** the site would always be fresh, but could show
  wrong data; tests are the gate for the public site.

## Consequences

- A temporary outage costs at most about two minutes of waiting per source before the run moves
  on; a longer outage marks the run failed but still publishes everything else.
- A new kind of temporary failure needs code: it must be raised as a `SourceUnavailableError` (or
  match `is_transient`), with a test. Until then it is treated as a data error.
- A source can be stale for a day without the site breaking; the freshness checks in dbt warn
  before it matters.
- Push alerts (beyond GitHub's email) are planned for phase 5.

## Amendment (2026-12-04): never sleep silently on Retry-After

**Context.** Prod run #20 (2026-12-04) hung for 43 minutes in "Ingest to bronze" after
`cbar_rates`, with no log line, until it was cancelled. The next request was Open-Meteo's
forecast. urllib3 obeys a `Retry-After` header up to `retry_after_max`, which defaults to
21,600 s (6 hours) per retry, and logs its retries only at DEBUG. A rate-limited answer from a
shared GitHub runner IP (429 with a long `Retry-After`) is the only path in our HTTP stack that
waits that long: timeouts allow about 35 s per attempt, and backoff without the header adds up to
31 s. Reproduced locally (a 429 with `Retry-After: 2700` made the session wait 2,700 s silently).

**Decision.**

- **Cap:** the shared session (`ingestion.common.http`) honours a `Retry-After` up to 120 s.
  A longer one is not waited on: the session returns that response at once, `raise_for_status()`
  fails, and the source-level retry above (twice, 60 s apart, for HTTP 429/5xx) and the failure
  handling take over. If the source is still limited, it fails and the run fails, as before;
  there is no new fallback (Open-Meteo's tables keep the previous day's data).
- **Visibility:** every HTTP retry is logged at WARNING as `http.retry` with the host, the status
  (or error type), the attempt and the wait in seconds; a refused wait as
  `http.retry_after_too_long` with the requested seconds.
- **Backstop:** the "Ingest to bronze" step has its own time limit: 30 minutes for a daily run
  (it normally takes 2 to 4), 270 for a backfill. On timeout the step fails, dbt still builds
  what loaded, and the job fails, like a failed source.

**Consequences.** The longest silent wait in a daily ingest is now about two minutes per request.
A source that asks for a long pause costs the run that source (retried twice), not the whole job.
Wikidata's `maxlag` handling is unchanged (its own loop already caps waits at 60 s).
