# Pipelines

Every source pipeline, the daily flow on the laptop, the cloud publish and the production pipeline on GitHub Actions. Back to the [README](../README.md).

## Pipelines

| DAG | Schedule (UTC) | Source | Output (bronze) |
|---|---|---|---|
| `frankfurter_rates` | daily 16:30 | [Frankfurter API](https://frankfurter.dev), ECB reference rates, base EUR | raw `s3://raw/frankfurter/rates/date=YYYY-MM-DD/rates.json`, then bronze `iceberg.bronze.frankfurter_rates` |
| `cbar_rates` | daily 16:30 | [CBAR](https://www.cbar.az) official rates, AZN per foreign unit | raw `s3://raw/cbar/rates/date=YYYY-MM-DD/rates.xml`, then bronze `iceberg.bronze.cbar_rates` |
| `rest_countries` | weekly, Mon 03:00 | [REST Countries](https://restcountries.com) v5 reference data (API key) | raw `s3://raw/rest_countries/all/snapshot_date=YYYY-MM-DD/page=N.json`, then bronze `iceberg.bronze.rest_countries` |
| `geonames_cities` | monthly, 1st 04:00 | [GeoNames](https://www.geonames.org) dump `cities15000.zip` (CC BY 4.0) | raw `s3://raw/geonames/cities15000/snapshot_date=YYYY-MM-DD/cities15000.zip`, then bronze `iceberg.bronze.geonames_cities` |
| `open_meteo` | daily 05:00 | [Open-Meteo](https://open-meteo.com) forecast (7 days) and archive (last 7 days); CC BY 4.0 | raw `s3://raw/open_meteo/{forecast,history}/...`, then bronze `iceberg.bronze.open_meteo_forecast` and `iceberg.bronze.open_meteo_history` |
| `fcdo_advice` | daily 06:00 | [GOV.UK](https://www.gov.uk/foreign-travel-advice) FCDO foreign travel advice (OGL v3.0) | raw `s3://raw/fcdo/advice/snapshot_date=YYYY-MM-DD/<country_code>.json`, then bronze `iceberg.bronze.fcdo_advice` |
| `config_cities` | daily 00:30, and on demand | `config/cities.yaml` (this repo) | `iceberg.bronze.config_cities` (full replace; no raw copy, the file is in git) |
| `wikimedia_city_images` | weekly, Mon 02:00 | [Wikidata](https://www.wikidata.org) (CC0) and [Wikimedia Commons](https://commons.wikimedia.org) (each image under its own open licence) | raw `s3://raw/wikimedia/{wikidata,commons}/snapshot_date=YYYY-MM-DD/<city_id>.json`, then bronze `iceberg.bronze.wikimedia_city_images` |
| `wanderlake_transform` | when the daily bronze assets are updated, or the weekly city images, or 18:00 fallback | the bronze tables above | dbt silver and gold (Cosmos), then the `gold` asset |
| `publish_cloud` | when the `gold` asset is updated (no clock time) | the gold tables | **dry run on the laptop** (single writer: only prod publishes); see [Cloud publish](#cloud-publish) |

### Daily flow

Every load task above declares its bronze table as an Airflow **Asset** (`iceberg://wanderlake/bronze/<table>`, defined in [`airflow/dags/wanderlake_assets.py`](../airflow/dags/wanderlake_assets.py)); a successful load records an asset event. `wanderlake_transform` is scheduled on those events ([ADR-0009](adr/0009-orchestrate-dbt-with-cosmos-and-assets.md)):

```
05:00  open_meteo ---- load_forecast -> bronze.open_meteo_forecast --+
                    \- load_history  -> bronze.open_meteo_history ---+
16:30  frankfurter_rates - load_bronze -> bronze.frankfurter_rates --+-- all four updated --> wanderlake_transform
16:30  cbar_rates ------- load_bronze -> bronze.cbar_rates ---------+   (or 18:00 UTC fallback)       |
                                                                                                     v
Mon 02:00 wikimedia_city_images - load_bronze -> bronze.wikimedia_city_images --- or on its own -->|
       rest_countries, geonames_cities, fcdo_advice, config_cities: assets too, never block      gold asset
                                                                                                     |
                                                     Supabase api (REST) + R2 Parquet <-- publish_cloud
```

- **Schedule:** `AssetOrTimeSchedule`: a run when all four daily inputs have new events since the last asset-triggered run, or every day at 18:00 UTC. On a normal day the asset run starts at about 16:35 UTC. A fallback run first checks the `gold` asset and skips when gold was built in the last 20 hours, so the fallback only builds when ingestion failed or was late. Weekly and monthly sources (and FCDO) are read at their latest state.
- **Tasks** (Astronomer Cosmos, one per dbt node): `gate` >> `source_freshness` (warnings logged, errors fail the run) >> `seeds` >> `models` (each model's `run` task followed by its `test` task; tests on several models run after all of them) >> `publish_gold`. A failing model or test stops only what depends on it, and a retry reruns only that node.
- **Needs** `make mode-full` (Airflow and Trino together). Unpausing the DAG runs the latest missed 18:00 slot once (`catchup=False`).
- **Then `publish_cloud`** runs on the `gold` asset event. On the laptop it is a dry run: it reports what it would publish, and production is published only by the [prod pipeline](#production-pipeline-github-actions).

### Cloud publish

The publish step copies the gold tables the website needs from the lakehouse to free cloud services ([ADR-0010](adr/0010-serve-site-from-supabase-rest-with-read-only-rls.md)). Code: [`ingestion/src/ingestion/publish/`](../ingestion/src/ingestion/publish/).

**Single writer** ([ADR-0012](adr/0012-dev-on-laptop-prod-on-github-actions-single-writer.md)): only `WANDERLAKE_ENV=prod`, the nightly [prod pipeline](#production-pipeline-github-actions), writes. On the laptop, `make publish` and the `publish_cloud` DAG are dry runs: they read gold and print each table, its row count and where it would go, and write nothing. Override only in an emergency, with `WANDERLAKE_ALLOW_DEV_PUBLISH=1` or `--allow-dev-publish`; the next nightly run replaces it.

| Table | Supabase `api.<table>` | R2 (`wanderlake-lake`) |
|---|---|---|
| `dim_city`, `dim_country`, `city_overview`, `fct_weather_daily`, `agg_city_climate_monthly`, `weather_forecast_latest`, `travel_advice_current`, `city_images` | full table | `gold/<table>/snapshot_date=YYYY-MM-DD/data.parquet` and `gold/<table>/latest/data.parquet` |
| `fct_exchange_rate` | last 400 days | same layout, last 400 days |

- **Tasks:** `apply_migrations` (new SQL files in [`supabase/migrations/`](../supabase/migrations/): schema `api`, tables, RLS, grants) >> `publish_table` (one mapped task per table) >> `verify_counts`.
- **Per table:** read `gold.<table>` with PyIceberg (no Trino needed), write both Parquet files to R2, then replace `api.<table>` in **one transaction** (COPY into a temporary staging table, delete, insert): API readers see the old rows or the new rows, never a partial table.
- **Verification:** source rows, Supabase `count(*)` and the row counts of both Parquet files read back from R2 must be equal for every table, or the run fails with the full table of counts. Only then does `api.last_updated` (one row, read-only for anon) move: the site shows it in the footer and on the About page.
- **Read-only public API:** the website reads `https://<ref>.supabase.co/rest/v1/<table>` with the anon key and the header `Accept-Profile: api`. Row-level security with a SELECT-only policy plus SELECT-only grants mean the anon key can read and nothing else; OpenTofu (`supabase_settings`) exposes the schema.

```bash
make mode-full     # or mode-ingest: the job itself needs only Airflow
make publish       # same code as the DAG; on the laptop a dry run (rows and targets per table)
make api-check     # anon SELECT works; INSERT, UPDATE, DELETE are rejected
make publisher-check  # the prod publisher role can publish and nothing else (rolled back)
```

Credentials (`CLOUD_S3_*`, `SUPABASE_DB_*`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`) come from `.env`; the [cloud runbook](runbooks/cloud-setup.md) covers creating and rotating them. A published gold column is part of the API: change it with a new Supabase migration in the same change (a test compares the migrations with the dbt contracts).

### Production pipeline (GitHub Actions)

Dev is the laptop (Airflow and Cosmos on SeaweedFS). Prod is the workflow [`prod-pipeline.yml`](../.github/workflows/prod-pipeline.yml), which runs the **same code** nightly, configured only by environment variables (`WANDERLAKE_ENV=prod`): ingestion, `dbt build` on a throwaway Trino, then publish to Supabase `api` and R2 `gold/`. It is the only writer to the live site's data. Decision: [ADR-0012](adr/0012-dev-on-laptop-prod-on-github-actions-single-writer.md); operations: [runbook](runbooks/prod-pipeline.md).

| | Dev (laptop) | Prod (GitHub Actions) |
|---|---|---|
| Runs | one Airflow DAG per source | `python -m ingestion.run daily` at 17:15 UTC (cron-job.org dispatch, GitHub schedule as fallback), or manually |
| Raw responses | SeaweedFS bucket `raw` | R2 bucket `wanderlake-raw` |
| Iceberg data | `s3://lakehouse/warehouse/` | `s3://wanderlake-lake/warehouse/` (R2) |
| Iceberg catalog | Postgres database `iceberg_catalog` | Supabase Postgres, schema `iceberg_catalog` (role `wanderlake_catalog`; not exposed through the REST API), same catalog name `wanderlake` |
| Trino | Compose service, 768 MB heap | throwaway container in the job: 10 GB limit, 8 GB heap, 4 GB per query ([config](../infra/prod/trino/etc/config.properties)) |
| dbt | Cosmos, `make dbt-build` (target `local`) | `dbt build` with `DBT_TARGET=prod` (4 threads) |
| Publish | dry run | Supabase `api` and R2 `gold/`, verified row counts, then `api.last_updated` |

- **Runner** ([`ingestion/src/ingestion/pipeline.py`](../ingestion/src/ingestion/pipeline.py)): config, GeoNames (monthly), REST Countries (weekly), FCDO, Wikimedia (weekly), Frankfurter, CBAR, Open-Meteo forecast and recent history, calling the same `ingest_*`/`load_*` functions as the DAGs. Weekly and monthly sources run only when their latest bronze snapshot is older than their period, so reruns are safe. A failing source is retried twice (60 s apart) and does not stop the others; a source that asks to come back later (Wikidata `maxlag`) is reported as deferred and stays due.
- **Workflow:** a guard job first skips a plain daily run if a prod run already succeeded since 17:00 UTC (`force` overrides; [runbook](runbooks/prod-pipeline.md#what-runs-and-when)). Environment `production` (secrets), never two runs at once (concurrency group, no cancelling), actions pinned to commits, read-only token. It applies the Supabase migrations as the project owner (the only step with that login), records the run in `ops.pipeline_runs` (a private schema) as the low-privilege `wanderlake_publisher` role, which also publishes, starts Trino with the prod catalog, creates the schemas if needed, runs the runner, runs `dbt build` (also when a source failed: the site gets what loaded, and the job still fails), publishes only when dbt passed, and always records the result. The job summary shows rows loaded per source, bronze row counts, the dbt result with failing nodes, published counts per table and the first failed step; GitHub emails a failed run.
- **Manual runs:** *Actions → Prod pipeline → Run workflow*, mode `daily` (optional date) or `backfill` (Frankfurter and CBAR day by day for 400 days, Open-Meteo history month by month from 2023-01-01, then current snapshots of every source). Same with the CLI: `gh workflow run prod-pipeline.yml -f mode=backfill`. To refill a gap in one source, pick it in `only` with `start`/`end` (for example `-f mode=backfill -f only=cbar_rates -f start=2026-07-07 -f end=2026-09-12`); only that part runs. Failures that look temporary (network errors, HTTP 429/5xx, an HTML error page instead of data, a response from Open-Meteo that is not JSON) are retried twice, 60 s apart; data errors fail at once.
- **One-time setup** (done; idempotent): `make prod-catalog-init` (catalog role, schema and tables in Supabase) and `make prod-github-env` (environment `production`, limited to `main`, and its secrets from `.env`; values are never printed). Production publishes only from `main` after merge; branches are tested as dry runs ([runbook](runbooks/prod-pipeline.md)).

### `frankfurter_rates`

Fetches the European Central Bank reference rates from `https://api.frankfurter.dev/v2/providers/ecb/rates?date=<date>&base=EUR` and stores the response body unchanged. The date is the run's logical date, and re-running a date overwrites the same object.

- On weekends, holidays, or before the ECB publishes, the API returns the last business day. The file is still stored, and the object metadata `rate_date` shows which day the rates are for.
- Each object carries metadata: `ingested_at`, `source_url`, `http_status`, `requested_date`, `rate_date`.
- The code lives in the `ingestion` package (`ingestion/src/ingestion/sources/frankfurter.py`); the DAG only calls it.

**Raw to bronze.** The DAG has two tasks, `ingest >> load_bronze`:

1. `ingest` stores the API response unchanged in the `raw` bucket (one JSON file per requested date).
2. `load_bronze` reads that file and writes one row per quote currency to the Iceberg table `iceberg.bronze.frankfurter_rates`, replacing that date's earlier rows in one atomic commit. Loading the same date again never duplicates rows.

| Column | Meaning |
|---|---|
| `requested_date` | the run's date (what the API was asked for); the table is partitioned by its month |
| `rate_date` | the business day the rates are for |
| `base_currency`, `quote_currency`, `rate` | `rate` units of `quote_currency` per 1 `base_currency` (always EUR); `decimal(18, 8)`, parsed exactly |
| `_ingested_at` | when the raw file was written (from its S3 metadata) |
| `_loaded_at` | when the bronze row was written |
| `_source_file` | the raw file, e.g. `s3://raw/frankfurter/rates/date=2026-11-17/rates.json` |
| `_dag_run_id` | the Airflow run that loaded it |

Bronze keeps the data as received: weekend and holiday runs repeat the last business day's rates under their own `requested_date` (with that day as `rate_date`). Deduplicating by `rate_date` is the silver layer's job.

PyIceberg (in Airflow) and Trino share one Iceberg catalog. Its name, `ICEBERG_CATALOG_NAME` in `.env`, is read by both; if they differed, each would see different tables.

### `cbar_rates`

Fetches the Central Bank of Azerbaijan's official rates from `https://www.cbar.az/currencies/DD.MM.YYYY.xml` (one XML file per date) and follows the same pattern as Frankfurter: `ingest` stores the file unchanged in `raw` with the same S3 metadata, then `load_bronze` replaces that date's rows in `iceberg.bronze.cbar_rates`. Both rate sources run at 16:30 UTC.

- **Rates are AZN for `nominal` units:** most currencies are quoted per 1 unit, some per 100 (e.g. JPY, KRW, KZT), so 1 unit costs `rate_azn / nominal`.
- **Only foreign currencies:** the bank metals (XAU, XAG, XPT, XPD, quoted per troy ounce) and SDR (the IMF's unit of account, not a currency) are skipped and logged.
- **Weekends and holidays** return the last published file; bronze keeps those rows under their own `requested_date`, like Frankfurter.
- **Future dates are refused:** CBAR answers them with today's file instead of an error.
- `currency_name` is kept as published (Azerbaijani, e.g. `100 Yapon yeni`). The XML is parsed with `defusedxml` (no entity expansion, no external entities).

Columns: `requested_date`, `rate_date`, `currency_code`, `currency_name`, `nominal` (int), `rate_azn` (`decimal(18, 6)`), plus the same four ingestion columns as Frankfurter.

### `rest_countries` (reference data)

A weekly full snapshot of country reference data from REST Countries **v5**, which needs a free API key (`REST_COUNTRIES_API_KEY` in `.env`; see the cloud runbook). v1-v4 (`/v3.1/all`) are deprecated and answer HTTP 200 with an error object, so the pipeline accepts only a real v5 country list.

- **Raw:** the list comes in pages of at most 100 records (3 pages, about 254 entities); each page is stored unchanged. A rerun of the same date replaces its pages.
- **Validation (fails loudly):** all pages present, at least 200 countries with an ISO 3166 code, no malformed or duplicate codes. Entities without an ISO code (e.g. Abkhazia) stay in raw but are left out of bronze.
- **Cities check:** every `country_code` in `config/cities.yaml` must be in the snapshot, otherwise `load_bronze` fails before writing.
- **Bronze** (`iceberg.bronze.rest_countries`, partitioned by year): one row per country and `snapshot_date` with names, codes, region, `capital` (the primary capital, else the first), population, area, coordinates, flag URL, `independent` (v5 `sovereign`) and `un_member`. **Nested values stay JSON strings** (`capitals_json`, `languages_json`, `currencies_json`, `timezones_json`); flattening them is the silver layer's job.

### `geonames_cities` (reference data)

A monthly snapshot of the free GeoNames dump of cities with a population above 15,000 or capitals (`https://download.geonames.org/export/dump/cities15000.zip`, about 34,000 places, no account needed).

- **Raw:** the zip is stored unchanged, with `file_size` and `sha256` in its metadata; `load_bronze` refuses a raw zip whose sha256 no longer matches.
- **Parsing:** the tab-separated file is read with PyArrow using the 19 column names and types from the dump's `readme.txt`, no quoting, and empty values as null. Code columns (`admin1_code` etc.) stay strings so leading zeros survive.
- **Validation (fails loudly):** more than 20,000 rows, unique `geonameid`, latitude and longitude in range.
- **Cities link:** every city in `config/cities.yaml` has a `geonames_id`, matched by country, name and the closest distance, preferring the feature codes PPLC/PPLA/PPL (`match_city`). `load_bronze` fails before writing if a configured id is missing from the snapshot.
- **Bronze** (`iceberg.bronze.geonames_cities`, partitioned by year): all 19 GeoNames columns plus `snapshot_date` and the four ingestion columns; `alternatenames` is kept as received.

### `open_meteo` (weather)

Daily weather for every city in `config/cities.yaml`, in one request for all cities (each in its own timezone, metric units). Free API, used under its non-commercial terms (fewer than 10,000 calls a day; this pipeline uses about 22).

| | Forecast | History |
|---|---|---|
| Source | `https://api.open-meteo.com/v1/forecast`, 7 days ahead | `https://archive-api.open-meteo.com/v1/archive` (ERA5/ERA5-Land reanalysis; newest days from ECMWF IFS) |
| Raw | `s3://raw/open_meteo/forecast/run_date=YYYY-MM-DD/forecast.json` | daily `.../history/date=YYYY-MM-DD/history.json`; backfill `.../history/backfill/month=YYYY-MM/history.json` |
| Bronze | `iceberg.bronze.open_meteo_forecast`: `run_date`, `city_id`, `forecast_date`, variables; partitioned by month, replaced per `run_date` | `iceberg.bronze.open_meteo_history`: `city_id`, `weather_date`, variables; partitioned by year, replaced per date range |

- **Variables:** `weather_code`, `temperature_2m_max/min/mean`, `precipitation_sum`, `rain_sum`, `snowfall_sum`, `precipitation_hours`, `wind_speed_10m_max`, `sunshine_duration` (seconds); the forecast adds `uv_index_max` and `precipitation_probability_max`.
- **Recent history is provisional:** the archive's newest days come from a forecast model and are revised when the ERA5 reanalysis arrives (about 5 days later). The daily run therefore re-fetches the last 7 days; reloads replace that date range, so they never duplicate.
- **Validation:** the response must have one location per configured city, in order, with the city's timezone and a model grid point within 30 km. The raw metadata stores the requested `city_ids`, so a raw file can always be mapped back to cities.
- **One-time history backfill** (2023-01-01 until 8 days ago, month by month, pausing 6 s between requests, about 1,000 API calls in total): `make weather-backfill` (`WEATHER_START=YYYY-MM-DD` to change the start). It is idempotent.

### `fcdo_advice` (travel advisories)

A daily snapshot of the UK Foreign, Commonwealth & Development Office travel advice for the countries of our cities, from the GOV.UK Content API (no key; at most 10 requests per second, this DAG makes 11 a day, 1 second apart).

- **Country mapping without a hand-typed list:** GOV.UK has no ISO codes, so each `country_code` is resolved through official names: its `name_common`/`name_official` in the latest `bronze.rest_countries` snapshot, matched to an FCDO country name or one of its synonyms in the index (`https://www.gov.uk/api/content/foreign-travel-advice`). For example, `US` resolves to `usa` through the FCDO synonym "United States". The run fails if a country has no match or more than one (FCDO synonyms include city names). This DAG therefore needs `rest_countries` to have run at least once.
- **Raw:** each country response unchanged, plus the index used for the mapping (`_index.json`).
- **Bronze** (`iceberg.bronze.fcdo_advice`, partitioned by year): one row per country and `snapshot_date` with `slug`, `title`, `public_updated_at`, `change_description`, `alert_status_json` (e.g. `["avoid_all_but_essential_travel_to_parts"]`) and `parts_json` (the sections with their **HTML body unchanged**). Cleaning the HTML to text happens in silver; summaries come in phase 2.

### `wikimedia_city_images` (city cover photos)

A weekly cover photo per configured city from Wikimedia Commons, chosen through Wikidata ([ADR-0011](adr/0011-city-images-from-wikimedia-commons-via-wikidata.md)).

- **Which image:** each city's reviewed `wikidata_id` in `config/cities.yaml` (found through its GeoNames ID, Wikidata property P1566; Baku and Madrid use the main items, see the comments there). The item's main images (P18) are tried preferred rank first, then normal, and the **first one with an allowed licence** is used. An optional `cover_image_file` in the config replaces the choice for a city.
- **Licences:** only CC0, public domain, CC BY and CC BY-SA. A city without an allowed image keeps its first candidate with `license_family = other`, so the dbt tests on `gold.city_images` fail and name it.
- **Raw:** the Wikidata P18 claims (`wbgetclaims`) and the Commons `imageinfo` response (file page, original and 1280 px thumbnail URLs and sizes, licence, artist, credit), unchanged.
- **Bronze** (`iceberg.bronze.wikimedia_city_images`): one row per city and `snapshot_date`: the selected file, how it was selected, the candidates considered, and the metadata (HTML kept; cleaned in silver).
- **Etiquette:** a descriptive User-Agent with the repository URL, one request at a time with a 1 s pause, `maxlag=5` on Wikidata, retries with backoff: about 20 requests a week.
- **Downstream:** its asset triggers `wanderlake_transform` on its own (OR with the daily inputs), then `publish_cloud` publishes `api.city_images`.

Run and inspect it:

```bash
make backfill DAG=frankfurter_rates START=2026-11-11 END=2026-11-17   # one run per day, inclusive
make backfill DAG=frankfurter_rates START=2026-10-20 END=2026-11-19 REPROCESS=completed   # also re-run dates that already ran
make s3-ls                                                            # list objects in the raw bucket
make s3-ls BUCKET=lakehouse                                           # or another bucket
make trino   # then: SELECT * FROM iceberg.bronze.frankfurter_rates ORDER BY requested_date DESC LIMIT 10;
```

Backfill dates are run timestamps, not calendar days: the DAG runs at 16:30 UTC, and `END` means midnight at the start of that day. To include a day's run, set `END` to the **next** day (the example above loads 2026-10-20 up to and including 2026-11-18). `REPROCESS=completed` re-runs dates that already succeeded (in place, under their original run id); `MAX_ACTIVE_RUNS` (default 1) keeps memory use low.

New DAGs start paused: unpause `frankfurter_rates` in the Airflow UI (or `docker exec wanderlake-airflow-1 airflow dags unpause frankfurter_rates`) for the daily schedule to run. You can trigger a single run from the UI with the play button.

## Attribution

- **Open-Meteo:** weather data by Open-Meteo.com (https://open-meteo.com/), licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/); history is based on ERA5/ERA5-Land reanalysis and ECMWF IFS data. The free API is used under its non-commercial terms. Wanderlake stores responses unchanged in raw and only types and reshapes them (one row per city and day) in bronze.
- **FCDO travel advice:** contains public sector information licensed under the [Open Government Licence v3.0](https://www.nationalarchives.gov.uk/doc/open-government-licence/version/3/) (UK Foreign, Commonwealth & Development Office travel advice from GOV.UK). Stored unchanged in raw and bronze; any cleaned or summarised text in later layers is derived by Wanderlake.
- **GeoNames:** city data (c) GeoNames (https://www.geonames.org), licensed under [Creative Commons Attribution 4.0](https://creativecommons.org/licenses/by/4.0/) (CC BY 4.0). The data is provided "as is" without warranty. Wanderlake stores it unchanged in raw and loads it, typed, into bronze; no other changes are made at that layer.
