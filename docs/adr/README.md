# Architecture Decision Records

Each ADR records one significant decision: its context, the decision, the alternatives considered
and the consequences.

| ADR | Title | Status | Date |
|---|---|---|---|
| [0001](0001-use-apache-airflow-3.md) | Use Apache Airflow 3 for orchestration | Accepted (amended 2026-12-04) | 2026-11-18 |
| [0002](0002-use-seaweedfs-for-local-object-storage.md) | Use SeaweedFS as the local S3-compatible object store | Accepted (amended 2026-12-04) | 2026-11-18 |
| [0003](0003-use-iceberg-with-sql-catalog.md) | Use Apache Iceberg with a SQL catalog in Postgres | Accepted (amended 2026-12-04) | 2026-11-18 |
| [0004](0004-hybrid-run-model.md) | Hybrid run model: full stack on the laptop, always-on version on free cloud tiers | Accepted (amended 2026-12-04) | 2026-11-18 |
| [0005](0005-use-opentofu.md) | Use OpenTofu for infrastructure as code | Accepted (amended 2026-12-04) | 2026-11-18 |
| [0006](0006-accept-unsigned-opentofu-providers.md) | Accept unsigned OpenTofu providers (Supabase, Vercel) | Accepted | 2026-11-18 |
| [0007](0007-custom-airflow-image.md) | Custom Airflow image with dbt in a separate virtualenv | Accepted (amended 2026-12-04) | 2026-11-19 |
| [0008](0008-unified-exchange-rates.md) | Unified exchange rates: ECB primary, CBAR for missing currencies, EUR base | Accepted (amended 2026-11-24) | 2026-11-20 |
| [0009](0009-orchestrate-dbt-with-cosmos-and-assets.md) | Orchestrate dbt with Cosmos and asset-based scheduling | Accepted (amended 2026-12-04) | 2026-11-22 |
| [0010](0010-serve-site-from-supabase-rest-with-read-only-rls.md) | Serve the public site from Supabase's REST API with read-only RLS (no custom backend) | Accepted (amended 2026-12-04) | 2026-11-22 |
| [0011](0011-city-images-from-wikimedia-commons-via-wikidata.md) | City images from Wikimedia Commons via Wikidata | Accepted (amended 2026-12-04) | 2026-11-24 |
| [0012](0012-dev-on-laptop-prod-on-github-actions-single-writer.md) | Dev on the laptop, prod on GitHub Actions, single writer to production | Accepted (amended 2026-12-04) | 2026-11-24 |
| [0013](0013-ai-assisted-development-dbt-mcp-and-reviewed-ai-docs.md) | AI-assisted development: dbt MCP (read-only) and human-reviewed AI documentation | Accepted (amended 2026-12-04) | 2026-11-27 |
| [0014](0014-trino-as-query-and-transformation-engine.md) | Trino as the query and transformation engine | Accepted | 2026-12-04 |
| [0015](0015-dbt-medallion-layers-and-contracts.md) | dbt with medallion layers and enforced contracts | Accepted | 2026-12-04 |
| [0016](0016-ingestion-raw-files-then-bronze.md) | Ingestion: immutable raw files, then bronze with lineage columns | Accepted | 2026-12-04 |
| [0017](0017-failure-and-retry-policy.md) | Failure and retry policy | Accepted (amended 2026-12-04) | 2026-12-04 |

## Adding an ADR

Copy [`0000-template.md`](0000-template.md) to the next free number with a short kebab-case name
(for example `0018-use-kafka-for-streaming.md`), fill it in with status Proposed, and add it to
this table in the same pull request; set it to Accepted when the pull request is merged.

## Changing an ADR

Never rewrite an accepted ADR's text: it is the record of what was decided, when and why.

- **The decision still holds, but details changed** (a setting, a new consumer, a follow-up
  done): add a section at the end, `## Amendment (YYYY-MM-DD): short title`, with what changed and
  why, and set the status to "Accepted (amended YYYY-MM-DD)" with the latest amendment's date.
  The date line keeps the original date.
- **The decision is replaced:** write a new ADR, and mark the old one "Superseded by ADR-XXXX"
  (that status line is the only edit to it).
- ADRs are never deleted. Keep this table in step with the files: same title, status and date.
