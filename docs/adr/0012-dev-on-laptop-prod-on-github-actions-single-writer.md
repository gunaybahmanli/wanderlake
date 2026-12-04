# ADR-0012: Dev on the laptop, prod on GitHub Actions, single writer to production

- **Status:** Accepted (amended 2026-12-04)
- **Date:** 2026-11-24

## Context

Until now one environment did everything: the laptop ran Airflow, Cosmos, the SeaweedFS
lakehouse and Trino, and `publish_cloud` copied gold to Supabase (`api`) and R2, which feed the
live website (ADR-0010). That has three problems:

- **The site only updates when the laptop is on** and the data stack is running. A laptop is not
  a server: it sleeps, travels and runs out of memory (4 GB WSL limit, ADR-0004).
- **Dev and prod are the same thing.** Every experiment with a model or a DAG runs against the
  data that the public site serves, and a half-finished change can be published.
- **Two writers would be worse.** Adding a cloud pipeline while the laptop also publishes means
  two processes overwriting the same tables, with the last one winning.

Constraints: free tiers only, no always-on server, the same code everywhere (no second
implementation of the pipeline), and secrets never in the repository.

## Decision

**Two environments, one code base, differing only by configuration.**

| | Dev (laptop) | Prod (GitHub Actions) |
|---|---|---|
| Selected by | `WANDERLAKE_ENV=dev` (default) | `WANDERLAKE_ENV=prod` |
| Orchestration | Airflow DAGs, Cosmos for dbt | workflow `prod-pipeline.yml`, nightly at 17:15 UTC, plus manual runs |
| Ingestion | one DAG per source | `python -m ingestion.run`: the same `ingest_*`/`load_*` functions |
| Raw files | SeaweedFS bucket `raw` | R2 bucket `wanderlake-raw` |
| Iceberg data | `s3://lakehouse/warehouse` | `s3://wanderlake-lake/warehouse` (R2) |
| Iceberg catalog | Postgres database `iceberg_catalog` | Supabase Postgres, private schema `iceberg_catalog`, own role; same catalog name `wanderlake` |
| Trino | compose service, 768 MB heap | throwaway container in the job: 10 GB limit, 8 GB heap, 4 GB per query |
| dbt | `make dbt-build`, Cosmos | `dbt build` with `DBT_TARGET=prod` |
| Publish | **dry run** | **writes** Supabase `api` and R2 `gold/`, verified row counts |

**Single writer.** Only prod writes to production (Supabase `api`, `ops`, R2 `gold/`).
`ingestion.publish` checks `WANDERLAKE_ENV`: in prod it publishes; anywhere else it reads gold
and reports what it would write, and writes nothing. The `publish_cloud` DAG follows the same
rule (its verify task is skipped, so no `supabase.api` asset event). An explicit override exists
(`--allow-dev-publish` or `WANDERLAKE_ALLOW_DEV_PUBLISH=1`) for emergencies; the next nightly run
replaces whatever it wrote. Two prod runs never overlap either: the workflow's concurrency group
queues a new run behind the running one instead of cancelling it.

**The nightly job** (one job, about 16 GB runner): record the run in `ops.pipeline_runs` (applies
Supabase migrations) → start Trino → create the schemas → ingest (daily sources always, weekly
and monthly ones when their bronze snapshot is older than their period) → `dbt build` → publish
with row-count verification → move `api.last_updated` → record the result and write the job
summary. A failed source does not stop the build (the site gets everything that did load), but
the job still fails. dbt failures stop the publish, so the site keeps the last good data.

**Run metadata and visibility.** `ops.pipeline_runs` (private, never granted) keeps one row per
run attempt: status, timings, commit, rows published per table, first failed step and dbt's
failing nodes. `api.last_updated` (one row, read-only for anon) is the time of the last verified
publish; the website shows it in the footer and on the About page. Failures are visible in the
job summary and through GitHub's failure email; push alerts come later (Telegram, phase 5).

**Secrets** live in the GitHub Environment `production`, limited to the `main` branch, and are
set from the local `.env` by `make prod-github-env` without printing them.

## Alternatives considered

- **Keep the laptop as prod.** No new moving parts, but the site goes stale whenever the laptop
  is off, and dev work runs against production data. Rejected: the reason for this ADR.
- **Managed Airflow or a small VM.** Real orchestration in the cloud, but not free (Astronomer,
  MWAA, Cloud Composer) or always-on to maintain and patch (a VM). A nightly batch needs a
  scheduler, not a server.
- **A second, cloud-only implementation** (for example SQL in Supabase or a serverless function).
  Would drift from the tested code and the dbt models. Rejected: same code everywhere.
- **dbt Cloud or MotherDuck/BigQuery as the prod warehouse.** Different SQL engine and dialect
  from dev, and new accounts and limits. Trino on the runner keeps the engine identical.
- **Both environments publish, the last writer wins.** Simple, but a laptop test run would
  overwrite the public site, and runs could interleave. Rejected for the single-writer rule.
- **Iceberg REST catalog (for example Cloudflare R2 Data Catalog).** Attractive, but a different
  catalog type from dev's JDBC catalog. The JDBC catalog in a private Supabase schema keeps the
  configuration the same with one more free resource.

## Consequences

- The site updates every day without the laptop, and the laptop is free for experiments.
- One more environment to keep working: prod-only failures (R2, Supabase pooler, runner
  limits) show up in the nightly run, not locally. The runbook covers the common ones.
- Every run pays for a cold Trino start and remote catalog commits (about 20 s each), so a daily
  run takes tens of minutes. Within the free Actions minutes for a public repository.
- GitHub runners share IP addresses, so source rate limits can bite (Open-Meteo, Wikidata
  `maxlag`): the runner backs off, defers or retries only temporary errors, and a rerun is safe.
- The publisher connects as the Supabase project's database owner, as the laptop did.
  Follow-up: a dedicated publisher role limited to `api`, `ops` and the migration table.
- Testing a change to the prod workflow before merge needs a temporary branch policy on the
  `production` environment (see the runbook); it is removed afterwards.
- Runbook: [`docs/runbooks/prod-pipeline.md`](../runbooks/prod-pipeline.md).

## Amendment (2026-11-24): publish to production only from `main`, after merge

**Decision.** Production is published only from `main`, after the pull request is merged. A
feature branch never gets the `production` environment, and the prod workflow is never run from
one. Changes that affect production are tested on the branch with publishing disabled: a dry run
on the laptop (`make dbt-build`, then `make publish`, which prints what it would write) plus lint,
tests and CI. A change whose effect depends on prod's longer history is checked in the first run
from `main` after the merge; if its dbt tests fail, nothing is published.

**Why.** The original consequence above allowed a temporary branch policy for testing. Used once
(2026-11-24), it published unmerged code to the live site, which is what the main-only lock
exists to prevent.

**Consequences.** `make prod-github-env` always sets the environment to `main` and removes any
other branch policy (the option to allow a branch was removed, and a unit test keeps it out). The
runbook section "Changes that affect production" describes the procedure.

## Amendment (2026-12-04): backfill, retries and the observed schedule

What the first two weeks of operation added to the design above:

- **Backfill mode** (manual, `mode=backfill`): Frankfurter and CBAR one day at a time for 400 days,
  Open-Meteo history one month at a time from 2023-01-01 (with a pause between months), then
  current snapshots of every source; the job's time limit is 300 minutes instead of 90. To refill
  a gap in one source, `only=<part>` with `start` and `end` runs just that part. Every run,
  including a backfill, ends with dbt and publish.
- **Retries:** a failing source is retried twice, 60 s apart, but only for temporary errors
  (network, HTTP 429/5xx, an HTML page or a non-JSON answer where data was expected, storage and
  catalog conflicts); data errors fail at once. A source that asks to come back later (Wikidata
  `maxlag`) is reported as deferred and stays due. See [ADR-0017](0017-failure-and-retry-policy.md).
- **Schedule:** the cron is 17:15 UTC (no `timezone` key, so UTC). GitHub starts scheduled runs
  when it has capacity: the first runs started between 1.5 and 21 hours late. The data stays
  correct (each date uses the latest published rates); only the site's update time moves. The
  runbook says to start a run by hand if none has started by 06:00 UTC.
- **Run metadata** is in place as decided: `ops.pipeline_runs` (one row per attempt, private) and
  `api.last_updated` (shown in the website's footer and About page).
- The follow-up above (a dedicated publisher role) is still open.

## Amendment (2026-12-04): external trigger, schedule as fallback, one success per day

**Context.** GitHub's `schedule` kept starting late and irregularly: starts 24 to 33 hours apart,
two runs on 28 November (00:31 and 22:45 UTC) and none on 30 November, so the site's data could
be more than a day old (issue #48).

**Decision.**

- **cron-job.org starts the nightly run.** At 17:15 UTC it calls the `workflow_dispatch` API for
  `prod-pipeline.yml` with `ref: main` and `mode: daily`. It authenticates with a fine-grained
  personal access token limited to this repository with Actions: read and write (90-day expiry),
  stored only at cron-job.org and in the owner's password manager.
- **The `schedule` stays as a fallback,** at the same time.
- **A guard job runs first** and skips a plain daily run when a prod run already succeeded in the
  current *pipeline day*, 17:00 to 17:00 UTC (from `ops.pipeline_runs`). The workflow then ends
  green with "Already ran today" in the job summary. Backfills, runs for an explicit date and
  manual runs with the new `force` input always run. The day starts at 17:00 rather than
  midnight so that a fallback run started after midnight (the usual delay) does not block that
  evening's run, which brings the day's new rates.
- `ops.pipeline_runs.trigger` (`workflow_dispatch` or `schedule`) and the job summary show which
  path started each run.

**Alternatives considered.**

- *Keep only `schedule` and start late runs by hand:* no new parts, but needs a person every day.
- *Several `schedule` entries* (for example every two hours, with the guard): more chances, but
  each one is late by the same unpredictable amount, and the extra runs use minutes for nothing.
- *A scheduled Cloudflare Worker or Supabase `pg_cron` calling the API:* also free and reliable,
  but more code to deploy and the token would sit in another cloud's secrets. cron-job.org needs
  no code and emails when a call fails.
- *A GitHub App instead of a PAT:* tokens that do not expire with a person's account, but it
  needs a server to mint installation tokens, which cron-job.org cannot do.

**Consequences.**

- The single-writer rule is unchanged: dispatches use `main`, and the `production` environment
  still accepts only `main`. The token can start or cancel workflow runs and nothing else; a
  leaked token can at most start runs that the guard skips.
- One more token to rotate every 90 days (cloud-setup runbook, expiry log). If it expires, the
  dispatch fails with `401`, cron-job.org emails, and the fallback schedule still runs.
- Each run starts one extra short job (the guard, about a minute), which also uses the
  `production` environment to read `ops.pipeline_runs`.
- A manual daily run after a success in the same pipeline day needs `force`.
- Setup and rotation: [runbook](../runbooks/prod-pipeline.md#external-trigger-cron-joborg-and-its-token).

## Amendment (2026-12-04): the publisher role is in place

The follow-up "a dedicated publisher role" (above) is done: the job writes as
`wanderlake_publisher`, and only a new first step, `migrate`, logs in as the owner to apply the
Supabase migrations ([ADR-0010](0010-serve-site-from-supabase-rest-with-read-only-rls.md),
amendment of 2026-12-04). The `production` environment has two Supabase logins:
`SUPABASE_OWNER_DB_*` (migrate step only) and `SUPABASE_DB_*` (the publisher, also used by the
guard job).
