# Data model (dbt)

The dbt layers, every silver and gold table, the business rules and the tests. Back to the [README](../README.md).

## Transformations (dbt)

dbt (`dbt-core` + `dbt-trino`, from the Airflow image's `/opt/dbt-venv`) builds the silver and gold layers on Trino and Iceberg. The project is in [`dbt/`](../dbt/).

| Layer | What | Materialization |
|---|---|---|
| bronze | data as received (loaded by the Airflow DAGs); declared as dbt sources with freshness checks | Iceberg tables |
| silver (`stg_*`) | staging: rename, cast, deduplicate weekend/holiday repeats | views |
| silver | cleaned, conformed tables (below) | tables with enforced contracts |
| gold | star schema and serving tables for the website, API and dashboards (below) | tables with enforced contracts; `fct_weather_daily` incremental |

Silver tables (all with enforced contracts, keys tested for uniqueness, descriptions on every column; browse them with `make dbt-docs`):

| Table | One row per | Built from |
|---|---|---|
| `silver.exchange_rates` | `rate_date`, `currency_code` | ECB rates, CBAR for currencies ECB does not publish; EUR base ([ADR-0008](adr/0008-unified-exchange-rates.md)) |
| `silver.countries` | country (`cca2`) | latest REST Countries snapshot; currencies and languages flattened from JSON (primary currency = first listed) |
| `silver.cities` | configured city | `config/cities.yaml` joined to the latest GeoNames snapshot; `elevation_m` falls back to GeoNames' terrain model (`elevation_source`) |
| `silver.weather_daily` | `city_id`, `weather_date` | Open-Meteo history, with WMO descriptions from the seed `wmo_weather_codes` |
| `silver.weather_forecast` | `run_date`, `city_id`, `forecast_date` | Open-Meteo forecasts; `is_latest_run` marks the newest run |
| `silver.travel_advice` | country and published version | FCDO advice change history (`valid_from`, `valid_to`, `is_current`), alerts, and plain-text sections |

**Travel advice text:** the HTML sections are converted to plain text in SQL (`dbt/macros/html_to_text.sql`): tags removed, common and numeric entities decoded, non-breaking spaces and whitespace normalised. Tables and lists lose their structure and link targets are dropped; a test checks that no tags or entities remain. `summary_text` is the FCDO section `warnings-and-insurance` (the pages have no section called summary); every section is in `full_text`, which phase 2 AI uses.

**Tests** cover unique keys, relationships (cities -> countries, weather -> cities, travel advice -> countries, weather codes -> seed), value ranges (temperatures -60 to 60 C, precipitation >= 0), and completeness (every city has weather history, exactly 7 forecast days in the latest run, one current travel advice row per city country).

### Gold layer (star schema)

Gold is shaped for its consumers: dimensions describe places, facts hold measurements by date, and serving tables give the website one ready row per page. Every gold model has an enforced contract.

```
             dim_country
                  |
              dim_city ------------------+---------------------+
                  |                      |                     |
      fct_weather_daily       agg_city_climate_monthly    city_overview
      (city, day)             (city, month)               (city; serving)

      fct_exchange_rate (date, from_currency, to_currency): currency-level fact
```

| Table | Type | One row per | Notes |
|---|---|---|---|
| `gold.dim_country` | dimension | country (all 250) | `has_configured_city` marks the countries with a configured city |
| `gold.dim_city` | dimension | configured city | `silver.cities` plus country fields (name, region, flag, languages, currency name and symbol) |
| `gold.fct_exchange_rate` | fact | `date`, `from_currency`, `to_currency` | daily conversion matrix (below) |
| `gold.fct_weather_daily` | fact | `city_id`, `weather_date` | daily weather with derived fields: `is_weekend`, `temp_range_c`, `is_rainy_day` (>= 1 mm), `sunshine_hours` |
| `gold.agg_city_climate_monthly` | aggregate | `city_id`, `month` | averages over all loaded years, `pleasant_day_share` (below) |
| `gold.city_overview` | serving | configured city | city fields, rates to EUR, USD and AZN today, today's forecast, current travel advice alert, `best_months` |
| `gold.weather_forecast_latest` | serving | `city_id`, `forecast_date` | 7-day forecast from each city's latest run, with `weather_description` |
| `gold.travel_advice_current` | serving | country with FCDO advice | current version: `has_alert`, `alert_statuses`, `public_updated_at`, `change_description` and the summary, safety, entry requirements and health texts |
| `gold.city_images` | serving | configured city | cover photo from Wikimedia Commons: thumbnail URL and size, author, licence (name, family, link), Commons file page; only open licences ([ADR-0011](adr/0011-city-images-from-wikimedia-commons-via-wikidata.md)) |

- **Conversion matrix and as-of rule:** `fct_exchange_rate` covers the city currencies plus EUR, USD and AZN, every ordered pair of different currencies, for every calendar day from the first rate date to today. Each day uses each currency's latest rate on or before that day (rates are not published on weekends and holidays), so `from_rate_date` and `to_rate_date` can be older than `date`; `source_from` and `source_to` say whether ECB or CBAR supplied each side. `rate` is the number of `to_currency` units per 1 `from_currency`, computed through the EUR base, except for pairs with AZN: when CBAR publishes the other currency, the pair uses CBAR's direct rate (both sides `cbar`), so AZN/USD is always the official 1.70 ([ADR-0008](adr/0008-unified-exchange-rates.md)). The day spine is Trino's `sequence()`.
- **Incremental weather:** `fct_weather_daily` merges on (`city_id`, `weather_date`) and reprocesses the last 7 days on each run (Open-Meteo revises recent days); a `--full-refresh` rebuilds the full history.
- **Pleasant day:** maximum temperature between 18 and 28 C (inclusive) and less than 1 mm of precipitation. `pleasant_day_share` is the share of such days in that calendar month over all loaded years; `best_months` in `city_overview` are the 3 months with the highest share (ties go to the earlier month).
- **Today** in `city_overview` is the city's own date (its time zone) for the forecast, from the latest forecast run; rates are today's as-of rates.
- **Exposures** (`dbt/models/exposures.yml`) declare the consumers: the website (https://wanderlake.vercel.app) and the planned dashboard, so `make dbt-docs` shows which models feed them.

**Gold tests** add: composite keys unique, relationships to `dim_city` and `dim_country`, reciprocal rates (A->B times B->A between 0.999 and 1.001), 100 USD in AZN today between 169 and 171, every configured currency present today, 12 months per city in the climate aggregate, and exactly one `city_overview` row per city with today's forecast.

On the laptop the DAG `wanderlake_transform` runs dbt through Cosmos (see [Daily flow](pipelines.md#daily-flow)); in production the nightly workflow runs `dbt build` (see [Production pipeline](pipelines.md#production-pipeline-github-actions)). By hand, dbt runs in a one-off container of the compose service `dbt` (our Airflow image, project mounted read-write) and needs Trino, not Airflow:

```bash
make mode-query              # postgres + seaweedfs + trino
make config-load             # copy config/cities.yaml to bronze.config_cities (also a daily DAG)
make dbt-deps                # install dbt packages (dbt_utils)
make dbt-manifest            # dbt parse -> dbt/target/manifest.json, read by wanderlake_transform
make dbt-build               # build all models and run all tests
make dbt-test                # tests only
make dbt-source-freshness    # are the bronze sources up to date?
make dbt-docs                # generate the docs and serve them on http://localhost:8082
make mode-ingest             # back to Airflow
```

- Models land in exactly the schema they declare (`silver`, `gold`); `profiles.yml` takes every connection value from environment variables.
- `bronze.config_cities` is a full copy of `config/cities.yaml` for SQL (the `config_cities` DAG and `make config-load` refresh it); the YAML stays the single source of truth.
- SQL is linted by sqlfluff with the jinja templater and dbt builtins; the "dbt parse" CI job checks the project without a database.
- **Run `make dbt-manifest` after changing models, tests or seeds** (no database needed): `wanderlake_transform` renders its tasks from `dbt/target/manifest.json` and never runs dbt while parsing, so until then it keeps the old graph. Any `make dbt-*` command also rewrites the manifest.
- On Linux/WSL, `AIRFLOW_UID` in `.env` must be your user id (`id -u`), so the `dbt` container can write `dbt/target`, `dbt/logs` and `dbt/dbt_packages`. The Airflow container mounts `dbt/` read-only: Cosmos runs every dbt command in a temporary copy of the project.
