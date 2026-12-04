# Wanderlake

[![CI](https://github.com/gunaybahmanli/wanderlake/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gunaybahmanli/wanderlake/actions/workflows/ci.yml)

**Travel data for 10 cities (exchange rates, weather and climate, UK travel advice, city facts and
photos), built on an open-source lakehouse.** Seven public sources are ingested every night into
Apache Iceberg tables, modelled and tested with dbt on Trino, and published to a public website.

**Live site:** https://wanderlake.vercel.app

![Wanderlake website](docs/image.png)

## Architecture

```mermaid
flowchart LR
    subgraph SRC["Sources"]
        direction TB
        FX["ECB rates via Frankfurter<br/>CBAR rates"]
        WX["Open-Meteo weather"]
        REF["GeoNames · REST Countries<br/>config/cities.yaml"]
        ADV["GOV.UK FCDO travel advice"]
        IMG["Wikidata · Wikimedia Commons"]
    end

    RAW["raw<br/>responses stored unchanged"]

    subgraph LAKE["Apache Iceberg tables · JDBC catalog in Postgres"]
        direction LR
        BRZ["bronze<br/>typed, lineage columns"]
        SLV["silver<br/>cleaned, joined"]
        GLD["gold<br/>star schema + serving tables"]
        BRZ -->|dbt on Trino| SLV -->|dbt on Trino| GLD
    end

    subgraph PUB["Publish (prod only, verified row counts)"]
        direction TB
        SUPA["Supabase<br/>read-only REST API"]
        R2G["Cloudflare R2<br/>gold Parquet files"]
    end

    WEB["Website<br/>Next.js on Vercel"]
    DASH["Dashboard<br/>(planned, not built)"]

    SRC -->|Python ingestion package| RAW -->|PyIceberg| BRZ
    GLD --> SUPA --> WEB
    GLD --> R2G -.-> DASH

    ORCH["Orchestration<br/>dev: Airflow 3 + Cosmos on the laptop<br/>prod: nightly GitHub Actions workflow"]
    STORE["Object storage<br/>dev: SeaweedFS · prod: Cloudflare R2"]
    ORCH -.- RAW
    ORCH -.- LAKE
    STORE -.- RAW
    STORE -.- LAKE

    classDef planned stroke-dasharray: 5 5
    class DASH planned
```

- **Ingest:** each source's response is stored unchanged in `raw`, then loaded into a typed bronze
  table with lineage columns; reruns replace a date instead of duplicating it
  ([ADR-0016](docs/adr/0016-ingestion-raw-files-then-bronze.md)).
- **Transform:** dbt builds staging views, silver tables and a gold star schema on Trino
  ([ADR-0014](docs/adr/0014-trino-as-query-and-transformation-engine.md),
  [ADR-0015](docs/adr/0015-dbt-medallion-layers-and-contracts.md)).
- **Serve:** gold tables are copied to Supabase (read-only REST API with row-level security) and
  to R2 as Parquet; the website reads Supabase on the server only
  ([ADR-0010](docs/adr/0010-serve-site-from-supabase-rest-with-read-only-rls.md)).

## Tech stack

| Area | Technology |
|---|---|
| Orchestration | Apache Airflow 3.4 + Astronomer Cosmos (dev), GitHub Actions (prod) |
| Ingestion | Python package (uv, PyArrow, PyIceberg) |
| Storage | Apache Iceberg tables, JDBC catalog on Postgres; SeaweedFS (dev), Cloudflare R2 (prod) |
| Query engine | Trino |
| Transformation | dbt Core 1.12 + dbt-trino |
| Serving | Supabase (Postgres REST API, row-level security), Parquet on R2 |
| Website | Next.js 16, TypeScript, on Vercel |
| Infrastructure | Docker Compose (local), OpenTofu (Supabase and Vercel projects) |
| Quality | dbt tests and contracts, pytest, Vitest, Playwright, pre-commit (ruff, sqlfluff, gitleaks), Dependabot |
| AI developer tools | dbt MCP server (read-only), Ollama (local model) |

## How it runs: dev on the laptop, prod on GitHub Actions

| | Dev (laptop, Docker on WSL2, 4 GB) | Prod (GitHub Actions) |
|---|---|---|
| Runs | one Airflow DAG per source; dbt as Airflow tasks (Cosmos) | one nightly workflow (17:15 UTC via an external trigger, or manual): ingest, `dbt build`, publish |
| Storage | SeaweedFS, catalog in local Postgres | Cloudflare R2, catalog in Supabase Postgres |
| Trino | Compose service | throwaway container in the job |
| Publish | dry run only | the **single writer** of the live data, only from `main` |

Both run the same code, configured only by environment variables. Decision and trade-offs:
[ADR-0012](docs/adr/0012-dev-on-laptop-prod-on-github-actions-single-writer.md); operations:
[prod pipeline runbook](docs/runbooks/prod-pipeline.md).

## Data sources and licences

| Source | Data | Licence |
|---|---|---|
| [ECB](https://www.ecb.europa.eu) via [Frankfurter](https://frankfurter.dev) | euro reference exchange rates | ECB reference rates, for information |
| [CBAR](https://www.cbar.az) | official AZN exchange rates | published by CBAR |
| [Open-Meteo](https://open-meteo.com) | 7-day forecasts, daily history since 2023 | CC BY 4.0 |
| [GeoNames](https://www.geonames.org) | city facts (population, elevation, coordinates) | CC BY 4.0 |
| [REST Countries](https://restcountries.com) | country facts | REST Countries terms of use |
| [GOV.UK FCDO](https://www.gov.uk/foreign-travel-advice) | UK travel advice | Open Government Licence v3.0 |
| [Wikidata](https://www.wikidata.org), [Wikimedia Commons](https://commons.wikimedia.org) | city cover photos | CC0; each photo under its own open licence, credited |

Full credits are on the site's [About page](https://wanderlake.vercel.app/about) and in
[docs/pipelines.md](docs/pipelines.md#attribution).

## Quality

- **dbt tests on every layer:** 150 data tests (keys, relationships, value ranges, completeness,
  and business rules such as "AZN/USD is the official 1.70" and reciprocal rates), plus source
  freshness checks. A failing test stops the publish, so the site keeps the last good data.
- **Enforced contracts** on silver and gold models (column names and types). A test checks that
  the Supabase migrations match the gold contracts, so a published column cannot change by accident.
- **CI on every pull request:** lint (ruff, sqlfluff, gitleaks), unit tests, Airflow DAG integrity,
  `dbt parse`, Airflow image build, OpenTofu checks, website build and end-to-end tests. `main` is
  protected by required checks.
- **AI drafts guard:** AI-drafted dbt descriptions carry a `(draft)` marker, and the required check
  "No unreviewed AI drafts in dbt docs" blocks a merge until a person has reviewed them
  ([ADR-0013](docs/adr/0013-ai-assisted-development-dbt-mcp-and-reviewed-ai-docs.md)).
- **Production safety:** failing sources are retried only when the error is temporary, and every
  publish verifies its row counts ([ADR-0017](docs/adr/0017-failure-and-retry-policy.md)).

## Documentation

- [Architecture decision records](docs/adr/README.md): 17 decisions with their trade-offs.
- [Runbooks](docs/runbooks/): [production pipeline](docs/runbooks/prod-pipeline.md) and
  [cloud setup](docs/runbooks/cloud-setup.md).
- [Pipelines](docs/pipelines.md): every source, the daily flow, publish and the prod workflow.
- [Data model](docs/data-model.md): every silver and gold table and its tests.
- [Website](docs/website.md): pages, rendering, tests and deploys.
- [Local development](docs/local-development.md): the full local guide and the developer tools.

## Run it locally

Prerequisites: Docker with Compose v2, `make`, [uv](https://docs.astral.sh/uv/), and about 4 GB of
RAM for Docker.

```bash
cp .env.example .env    # replace every change-me value
make setup              # Python dev tools and git hooks
make up                 # first start: builds the Airflow image, creates the buckets
make mode-query         # Postgres, SeaweedFS and Trino
make lakehouse-init     # bronze, silver and gold schemas
make lint test          # the same checks as CI
```

Airflow and Trino together use most of 4 GB, so the stack switches between memory modes:

| Mode | Running | Use it for | Memory (measured) |
|---|---|---|---|
| `make mode-ingest` | Postgres, SeaweedFS, Airflow | ingestion DAGs, backfills | about 1.3 GiB idle |
| `make mode-query` | Postgres, SeaweedFS, Trino | queries, `make dbt-build`, `make trino` | about 1.1 GiB idle |
| `make mode-full` | all of the above | the `wanderlake_transform` DAG (dbt from Airflow) | peak 2.4 GiB |

Airflow UI: http://localhost:8080 · Trino: http://localhost:8081 · `make down` stops everything.
The website runs on its own (`make web-install web-env web-dev`, data stack stopped). Run `make`
to list every target; details are in [docs/local-development.md](docs/local-development.md).

## Repository layout

| Path | Purpose |
|---|---|
| `ingestion/` | Python ingestion and publish package, the prod pipeline runner, tests |
| `airflow/dags/` | Airflow DAGs (thin wrappers around the package) |
| `dbt/` | dbt project: staging, silver and gold models, tests, seeds |
| `web/` | Next.js website |
| `supabase/migrations/` | the public API schema (tables, row-level security, grants) |
| `infra/` | Docker Compose stack, Airflow image, prod Trino settings, OpenTofu |
| `.github/workflows/` | CI and the production pipeline |
| `config/cities.yaml` | the cities covered (single source of truth) |
| `ai/`, `scripts/` | AI developer tools and the dbt MCP server wrapper |
| `docs/` | ADRs, runbooks and guides |

## License

MIT. See [LICENSE](LICENSE).
