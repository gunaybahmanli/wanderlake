# Runbook: production pipeline (GitHub Actions)

Production is the workflow [`prod-pipeline.yml`](../../.github/workflows/prod-pipeline.yml): the
same code as the laptop, configured with `WANDERLAKE_ENV=prod`, and the only writer to the live
site's data ([ADR-0012](../adr/0012-dev-on-laptop-prod-on-github-actions-single-writer.md)).

## What runs, and when

Every day at **17:15 UTC** (after the ECB and CBAR rates are out), on a GitHub-hosted runner.
Two triggers start it:

1. **cron-job.org (primary):** at 17:15 UTC it calls GitHub's `workflow_dispatch` API for
   `prod-pipeline.yml` on `main` with `mode=daily` (setup below). It starts within a minute or so.
2. **GitHub's `schedule` (fallback):** `cron: "15 17 * * *"` in
   [`prod-pipeline.yml`](../../.github/workflows/prod-pipeline.yml), read in UTC (no `timezone`
   key). GitHub starts scheduled runs when it has capacity, not on the minute: in November 2026
   they started 1.5 to 21 hours late, some days twice and some not at all. It only matters when
   the dispatch did not happen or the run it started failed.

**The guard** (job `guard`, before anything else) stops the two triggers from publishing twice.
For a plain daily run (mode `daily`, no `date`, no `force`) it looks in `ops.pipeline_runs` for a
prod run with status `succeeded` that started in the current **pipeline day**, which runs from
**17:00 UTC to 17:00 UTC the next day** (15 minutes before the trigger). If it finds one, the job
summary says "Already ran today: skipped" with that run's id, the `pipeline` job is skipped and the
workflow ends green. Otherwise the pipeline runs.

- The day starts at 17:00, not at midnight, because the fallback often starts after midnight
  UTC: counted by calendar date, a 01:00 fallback run would block that evening's 17:15 run, which
  is the one with that day's rates.
- Not checked (always run): backfills, a daily run with an explicit `date`, and a manual run with
  `force` ticked. A failed or cancelled run never counts, so the fallback (or a rerun) repairs a
  failed night. "Re-run jobs" on a skipped run is skipped again; use Run workflow with `force`.
- The guard only reads. A skipped run writes no `ops.pipeline_runs` row.
- `ops.pipeline_runs.trigger` records which path started a run: `workflow_dispatch` (cron-job.org
  or a manual run) or `schedule`. The job summary names it too.

A run started after midnight UTC is dated by its UTC start, so it processes the next date; rates
use the latest published day (as-of rule), so nothing is missed. If the site has not updated by
18:30 UTC, check cron-job.org's history (did the dispatch return `204`?) and the Actions page, then
start a run by hand (below).

| Step (id) | What it does | If it fails |
|---|---|---|
| `guard` (own job) | skips the run if a prod run already succeeded in this pipeline day | the run does not start; rerun it, or run with `force` |
| `migrate` | applies new Supabase migrations, **as the project owner** (the only step with the owner's login) | nothing else runs |
| `record_start` | inserts a `running` row in `ops.pipeline_runs` (as the publisher, like every later step) | nothing else runs |
| `trino` | starts `trinodb/trino:484` with the prod catalog (R2 + Supabase), waits until healthy (3 min max) | nothing else runs; Trino's log is printed |
| `bootstrap` | creates schemas `bronze`, `silver`, `gold` if missing | nothing else runs |
| `ingest` | `python -m ingestion.run daily`: daily sources, weekly/monthly ones when due | the build still runs with what loaded; the job fails |
| `dbt` | `dbt deps` and `dbt build` (target `prod`), all models and tests | no publish: the site keeps the last good data |
| (freshness) | `dbt source freshness`; warns only | never fails the job |
| `publish` | gold to Supabase `api` and R2 `gold/`, row counts verified, then `api.last_updated` | `last_updated` does not move |
| (finish) | always: final status in `ops.pipeline_runs`, job summary | |

A run takes about 20 to 40 minutes. The job's **summary page** shows rows per source, bronze row
counts, the dbt result with failing nodes, published counts per table, and the first failed step.

## Failures

GitHub emails a failed run to the repository owner (Settings → Notifications → Actions: "Only
notify for failed workflows"). Push alerts (Telegram) come in phase 5.

1. Open the run (Actions → Prod pipeline), read the **summary**: "First failed step" names it.
2. Common causes:

| Symptom | Likely cause | What to do |
|---|---|---|
| a source `❌ failed` with `HTTPError 5xx`, timeouts, `got a web page instead of XML`, `response is not valid JSON` | the source API was down (already retried twice, 60 s apart) | nothing; the next nightly run catches up. Or rerun (below). Rates for a missed day: backfill with `only` |
| `⏳ deferred` (Wikimedia) | Wikidata asked bots to wait (`maxlag`) | nothing; the source stays due and runs next time |
| `http.retry_after_too_long host=... status=429 retry_after_s=...`, then the source `❌ failed` with `HTTPError 429` | the source rate-limited the runner's (shared) IP and asked for a pause over 120 s, which is not waited on ([ADR-0017](../adr/0017-failure-and-retry-policy.md)) | nothing; the next run usually gets through. `http.retry` lines show every shorter retry and its wait |
| `ingest` failed with "The action has timed out" (30 min) | a source hung | dbt still built what loaded. Read the last log lines of the step for the source; rerun |
| `trino` failed | image pull or start problem; R2/Supabase settings | read the printed Trino log; check the secrets (below) |
| `migrate`, `guard` or `record_start` failed with an authentication error | Supabase password changed, or the project is paused | resume the project in the Supabase dashboard; `make prod-github-env` after changing a password |
| `permission denied` in `record_start`, `publish` or finish | the publisher role lacks a grant or an RLS policy (for example a new api table without `publisher_write`) | `make publisher-check` shows which; fix it with a migration. To publish meanwhile: `PUBLISH_AS=owner make prod-github-env` (below) |
| dbt test failures | a data problem (new value, duplicate, missing city) | read the failing node in the summary; reproduce on the laptop with `make dbt-build` |
| `publish` failed with `publish verification failed` | a copy has a different row count | rerun; if it repeats, compare counts in the error table |

3. **Rerun**: on the run page, "Re-run jobs" (a new attempt, recorded separately in
   `ops.pipeline_runs`), or start a fresh run (below). Every step is idempotent.

## Manual runs

Actions → Prod pipeline → Run workflow (branch `main`), or with `gh`:

```bash
gh workflow run prod-pipeline.yml                                  # daily run for today (UTC)
gh workflow run prod-pipeline.yml -f force=true                    # again, after a success today
gh workflow run prod-pipeline.yml -f date=2026-11-23               # daily run for a past date
gh workflow run prod-pipeline.yml -f mode=backfill                 # full backfill (up to 5 h)
gh workflow run prod-pipeline.yml -f mode=backfill -f only=cbar_rates \
  -f start=2026-07-07 -f end=2026-09-12                            # refill one source's gap
gh run watch "$(gh run list --workflow prod-pipeline.yml --limit 1 --json databaseId -q '.[0].databaseId')"
```

Every run, including a backfill, ends with dbt and publish. A new run waits for a running one.
A plain daily run after a successful one in the same pipeline day is skipped by the guard (above);
tick **force** (or `-f force=true`) to run it anyway.

## Checking what is live

```sql
-- Supabase SQL editor (as postgres): the last runs
select run_id, run_attempt, trigger, status, started_at, finished_at, failed_step, rows_published
from ops.pipeline_runs order by started_at desc limit 10;
```

- The site shows "Data updated" in the footer and "Data last updated" on the About page
  (`api.last_updated`; pages refresh at most every hour).
- `make api-check`: the public REST API is still read-only.

## The laptop does not publish

On the laptop (`WANDERLAKE_ENV` unset or `dev`), `make publish` and the `publish_cloud` DAG
are **dry runs**: they read gold and print what they would write. To publish from the laptop in
an emergency (the next nightly run replaces it): `WANDERLAKE_ALLOW_DEV_PUBLISH=1` in `.env`, or
`python -m ingestion.publish --allow-dev-publish`. Remove it afterwards.

## Secrets and rotation

Secrets live in the GitHub Environment **production** (Settings → Environments), which only the
`main` branch can use. `make prod-github-env` sets all of them from `.env` without printing them:

| Secret | From `.env` |
|---|---|
| `S3_ENDPOINT` | built from `TF_VAR_cloudflare_account_id` |
| `S3_ACCESS_KEY`, `S3_SECRET_KEY` | `CLOUD_S3_ACCESS_KEY`, `CLOUD_S3_SECRET_KEY` (R2 token: Object Read & Write on `wanderlake-lake` and `wanderlake-raw`) |
| `ICEBERG_CATALOG_DB_HOST` | `SUPABASE_DB_HOST` (session pooler; also the publisher's host) |
| `ICEBERG_CATALOG_DB_USER`, `_PASSWORD` | `wanderlake_catalog.<project ref>`, `PROD_ICEBERG_CATALOG_DB_PASSWORD` |
| `SUPABASE_DB_USER`, `SUPABASE_DB_PASSWORD` | `wanderlake_publisher.<project ref>`, `PROD_PUBLISHER_DB_PASSWORD` (the publisher: guard, run records, publish) |
| `SUPABASE_OWNER_DB_USER`, `_PASSWORD` | `SUPABASE_DB_USER` (`postgres.<project ref>`), `TF_VAR_supabase_db_password` (only the `migrate` step) |
| `REST_COUNTRIES_API_KEY` | `REST_COUNTRIES_API_KEY` |

To rotate one: change it at the provider (R2 token in the Cloudflare dashboard, a Supabase
password in the dashboard, or with `make prod-catalog-init` / `make prod-publisher-init` for the
catalog and publisher roles), update `.env`, then run `make prod-github-env`. The next run uses
the new value.

### The publisher role

The job connects to Supabase as **`wanderlake_publisher`**, not as the project owner
([ADR-0010](../adr/0010-serve-site-from-supabase-rest-with-read-only-rls.md), amendment). The
migration [`20261204100000_publisher_role.sql`](../../supabase/migrations/20261204100000_publisher_role.sql)
creates it (NOLOGIN, no password in git) with only what the job needs:

| Object | Privileges |
|---|---|
| schemas `api`, `ops` | `USAGE` |
| the 9 published `api` tables (and future `api` tables, by default privileges) | `SELECT, INSERT, DELETE`, plus an RLS policy `publisher_write` |
| `api.last_updated`, `ops.pipeline_runs` | `SELECT, INSERT, UPDATE` (upserts; `api.last_updated` also has `publisher_write`) |
| the database | `TEMPORARY` (the publish's staging tables) |

No `CREATE` anywhere, no `UPDATE` or `TRUNCATE` on published tables, no `auth`, `storage`,
`wl_meta` or `iceberg_catalog`, and no membership in `postgres`. Row-level security applies to
it (the owner bypassed it), so **a new api table needs a `publisher_write` policy in its
migration**; a unit test checks every published table has one.

```bash
make prod-publisher-init   # LOGIN + password from PROD_PUBLISHER_DB_PASSWORD (idempotent)
make publisher-check       # logs in as the publisher: publish-style writes work, DDL and other
                           # schemas are denied; every check is rolled back, nothing changes
```

**Rotate its password:** new `PROD_PUBLISHER_DB_PASSWORD` in `.env` → `make prod-publisher-init`
→ `make publisher-check` → `make prod-github-env`. Runs between the second and the last command
fail to log in; rotate outside 17:00 to 18:30 UTC.

**Fall back to the owner** (if the publisher breaks a run and the fix needs time):
`PUBLISH_AS=owner make prod-github-env` sets `SUPABASE_DB_*` back to the owner; rerun the
workflow. `make prod-github-env` without it switches back to the publisher.

**Laptop emergency publish** (`--allow-dev-publish`) uses `.env`'s owner login and no longer
applies migrations itself: apply them first with `python -m ingestion.publish.migrations` in the
same environment.

## External trigger: cron-job.org and its token

[cron-job.org](https://cron-job.org) (free) sends one HTTP request a day. It holds the only copy
of a GitHub **fine-grained personal access token** (not in `.env`, not in GitHub secrets; keep a
copy in your password manager):

| Setting | Value |
|---|---|
| Token | fine-grained PAT `wanderlake-dispatch`, resource owner `gunaybahmanli`, only the repository `wanderlake`, 90-day expiry |
| Permissions | Repository → **Actions: Read and write** (GitHub adds Metadata: Read-only, which is required). Nothing else. |
| Job URL | `https://api.github.com/repos/gunaybahmanli/wanderlake/actions/workflows/prod-pipeline.yml/dispatches` |
| Method | `POST` |
| Headers | `Accept: application/vnd.github+json`, `Authorization: Bearer <token>`, `X-GitHub-Api-Version: 2022-11-28`, `Content-Type: application/json` |
| Body | `{"ref":"main","inputs":{"mode":"daily"}}` |
| Schedule | every day at 17:15, time zone **UTC** (crontab `15 17 * * *`) |
| Notifications | on failure, on recovery, and when the job is disabled after too many failures |

GitHub answers `204 No Content` on success. With this token, cron-job.org can start or cancel
workflow runs in this repository and nothing more: it cannot push code, read secrets or change
settings. Dispatches always use `main`, and the `production` environment accepts only `main`, so
the token cannot run prod code from a branch either. The worst a leaked token can do is start
extra runs, which the guard skips; revoke it at once anyway (below).

**When the dispatch fails** (cron-job.org emails you): `401` means the token expired or was revoked
(rotate it); `403` or `404`, the token lost the repository or the Actions permission; `422`, the
body is wrong (`ref` must be `main`, and `inputs` may only name inputs the workflow defines). The
fallback schedule still runs that night.

**Rotating the token** (before it expires; it is in the
[expiry log](cloud-setup.md#token-expiry-log)):

1. GitHub → Settings → Developer settings → Personal access tokens → Fine-grained tokens →
   `wanderlake-dispatch` → **Regenerate token**, 90 days (same repository and permissions). The old
   value stops working at once.
2. cron-job.org → the job → Advanced → Headers: replace the `Authorization` value with
   `Bearer <new token>` → Save. Update the password manager.
3. Check: cron-job.org → the job → **Test run** starts a real prod run (the guard skips it if
   today's run already succeeded). It must answer `204`. Or wait for the next 17:15 run.
4. Update the expiry log.

## Changes that affect production: dry run on the branch, publish from `main`

**Rule: production is published only from `main`, after the pull request is merged.** A feature
branch never gets the `production` environment, and the prod workflow is never run from one,
not even for a test: such a run publishes unmerged code to the live site.

1. **On the branch, publishing disabled (dry run).** Test on the laptop (dev): `make mode-query`,
   `make dbt-build` (or `dbt build -s <models>+`), check the result with Trino, `make down`; then
   `make mode-ingest` and `make publish`, which prints `DRY RUN: nothing was written` with the
   rows and destinations of every table. Plus `make lint`, `make test` and CI on the pull
   request. Do not set `WANDERLAKE_ALLOW_DEV_PUBLISH` or `--allow-dev-publish` for this.
2. **Merge** the pull request.
3. **Publish from `main`:** the next nightly run, or a manual one (`gh workflow run
   prod-pipeline.yml`, which runs `main`). Check the run summary, the counts and the site.

The `production` environment accepts only `main`; `make prod-github-env` always sets it to
`main` and removes any other branch policy. Check it with:

```bash
gh api repos/gunaybahmanli/wanderlake/environments/production/deployment-branch-policies \
  --jq '[.branch_policies[].name]'    # must be ["main"]
```

The laptop's gold is dev data, so a dry run shows the change on dev's history, not prod's. A
change whose effect depends on prod's longer history is checked in the first `main` run after
the merge; if that run's dbt tests fail, nothing is published and the site keeps the last good
data.

## Prod Trino memory

[`infra/prod/trino/etc`](../../infra/prod/trino/etc): container limit 10 GB, JVM heap 8 GB,
`query.max-memory-per-node` 4 GB, `memory.heap-headroom-per-node` 2 GB (the 4 + 2 GB fit the
heap with room for Trino itself). GitHub's standard Linux runner has 16 GB, which leaves about
6 GB for Python and dbt.
