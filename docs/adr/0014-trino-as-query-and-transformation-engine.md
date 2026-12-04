# ADR-0014: Trino as the query and transformation engine

- **Status:** Accepted
- **Date:** 2026-12-04

## Context

Bronze tables are Iceberg tables written by the ingestion package (PyIceberg) into a JDBC catalog
([ADR-0003](0003-use-iceberg-with-sql-catalog.md)). Something has to run SQL on them: dbt builds
silver and gold from bronze, the publish job reads gold, and developers query all layers. The
engine has to:

- read and write Iceberg through the same JDBC catalog, on SeaweedFS locally and on R2 in
  production;
- fit the laptop's memory budget next to Postgres and SeaweedFS (4 GB WSL,
  [ADR-0004](0004-hybrid-run-model.md)), and also run as a short-lived process in a CI job;
- be supported by dbt with incremental models (Iceberg `MERGE`) and enforced contracts;
- be the same engine in dev and prod, so models and tests behave the same
  ([ADR-0012](0012-dev-on-laptop-prod-on-github-actions-single-writer.md)).

This decision was made in Phase 1 (step 2, recorded in ADR-0003's implementation section) without
an ADR of its own; this records it after the fact, with the alternatives as assessed now.

## Decision

- **Trino** (`trinodb/trino:484`, single node: coordinator and worker in one process) with the
  Iceberg connector configured for the JDBC catalog. The catalog file
  (`infra/compose/trino/catalog/iceberg.properties`) reads every setting from environment
  variables, so the same file serves dev and prod.
- **Dev:** a compose service in the `query` profile (`make mode-query`), JVM heap 768 MB, 384 MB
  per query, container limit 1.2 GB. Not kept running together with Airflow for long.
- **Prod:** a throwaway container in the nightly job, with its own settings
  (`infra/prod/trino/etc`: 8 GB heap, 4 GB per query, 10 GB limit), started and removed by the
  workflow.
- **dbt** uses the `dbt-trino` adapter (target `local` or `prod`, [ADR-0015](0015-dbt-medallion-layers-and-contracts.md)).
- **No Trino authentication:** it is only reachable inside the compose network or the CI runner.
  In dev, file-based access control gives AI tooling a read-only user
  ([ADR-0013](0013-ai-assisted-development-dbt-mcp-and-reviewed-ai-docs.md)).

## Alternatives considered

- **Spark (SQL or PySpark):** the most common Iceberg engine and the original plan, but a JVM
  cluster (driver and executors) is heavy for 4 GB and slow to start for small daily batches.
  Kept on the roadmap for workloads that need it.
- **DuckDB:** very light and fast, but an embedded single-process engine: dbt would have to write
  Iceberg tables through DuckDB's Iceberg extension into our JDBC catalog, shared with PyIceberg,
  which was not evaluated. A candidate to revisit for small local analysis.
- **A cloud warehouse (BigQuery, Snowflake, MotherDuck):** different SQL from the local stack,
  accounts and free-tier limits, and data outside our own Iceberg storage.

## Consequences

- One SQL dialect and one engine from the laptop to production; the dbt project needs no
  per-environment logic.
- Trino's single-node memory settings must be sized explicitly (heap, per-query memory, headroom);
  the laptop's settings limit how large a query can be.
- Every production run pays a cold Trino start (the workflow waits up to 3 minutes for it) and
  remote catalog commits.
- Trino needs the Iceberg catalog tables to exist first (created by the Postgres init script locally
  and `make prod-catalog-init` in production).
