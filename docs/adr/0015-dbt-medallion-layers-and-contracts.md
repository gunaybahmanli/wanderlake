# ADR-0015: dbt with medallion layers and enforced contracts on gold

- **Status:** Proposed
- **Date:** 2026-12-04

## Context

Raw source data lands in bronze ([ADR-0016](0016-ingestion-raw-files-then-bronze.md)). The
website, the API ([ADR-0010](0010-serve-site-from-supabase-rest-with-read-only-rls.md)) and
dashboards need clean, tested, stable tables. Transformations should be versioned SQL with tests
and documentation, run the same way on the laptop and in production, and changes to what the
website consumes must never happen by accident.

This decision was made in Phase 1 without an ADR of its own; this records it after the fact,
with the alternatives as assessed now.

## Decision

- **dbt Core** with the `dbt-trino` adapter ([ADR-0014](0014-trino-as-query-and-transformation-engine.md)),
  in `dbt/`, versions pinned in one file for every environment
  ([ADR-0007](0007-custom-airflow-image.md)).
- **Layers** (schemas in the Iceberg catalog):
  - **bronze:** sources only, data as received, never modified by dbt;
  - **staging** (`stg_*`, views in the `silver` schema): one per source, renaming, typing and
    de-duplicating (for example the latest load per day), no joins;
  - **silver** (tables): cleaned, joined, business rules (for example the unified exchange rates of
    [ADR-0008](0008-unified-exchange-rates.md));
  - **gold** (tables): a star schema (dimensions, facts) plus serving tables shaped for the
    website.
- **Gold has enforced contracts** (column names and data types in `_gold.yml`): a model that
  changes a column fails to build. The published API mirrors these contracts, and a test compares
  the Supabase migrations with `_gold.yml`, so changing a published column needs a migration in the
  same change.
- **Tests on every layer:** generic tests (not null, unique, relationships, accepted ranges) and
  singular tests for business rules (for example the AZN/USD peg). `dbt build` runs models and
  tests together; a failure stops the publish in production.
- **Documentation in YAML** for every model, source and column, kept complete with reviewed AI
  drafts ([ADR-0013](0013-ai-assisted-development-dbt-mcp-and-reviewed-ai-docs.md)).

## Alternatives considered

- **SQL scripts or Python jobs without dbt:** no dependency graph, tests or docs unless built by
  hand.
- **Two layers (bronze, then serving tables):** simpler, but business rules and website shapes get
  mixed, and every consumer re-implements cleaning.
- **Contracts on every layer:** more safety, but internal layers change often; the contract matters
  where other systems consume the data.

## Consequences

- A change to gold columns is visible and deliberate: contract, migration and website types change
  together.
- More models and schemas to maintain than a flat design; staging views keep the cost low.
- The dbt graph drives orchestration: Cosmos renders it as Airflow tasks on the laptop
  ([ADR-0009](0009-orchestrate-dbt-with-cosmos-and-assets.md)), and production runs `dbt build`.
