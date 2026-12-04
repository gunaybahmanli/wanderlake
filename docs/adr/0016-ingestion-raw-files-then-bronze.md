# ADR-0016: Ingestion: immutable raw files, then bronze with lineage columns

- **Status:** Accepted
- **Date:** 2026-12-04

## Context

Wanderlake ingests from many external sources (ECB through Frankfurter, CBAR, Open-Meteo,
GeoNames, REST Countries, FCDO, Wikimedia, our own city config). Sources change their formats,
answer with errors or web pages, revise recent values, and sometimes disappear. We need to be able
to reprocess history after a bug fix, rerun any day safely, and tell where every row came from.

Every source module follows the same pattern, introduced with the first pipeline (Frankfurter)
without an ADR of its own; this records it after the fact, with the alternatives as assessed now.

## Decision

Two steps per source, both in the `ingestion` package (called by the Airflow DAGs on the laptop
and by `python -m ingestion.run` in production):

1. **Ingest to raw:** store the source's response **unchanged** in object storage, under a
   key that names the source and its date or snapshot (for example
   `raw/frankfurter/rates/date=YYYY-MM-DD/rates.json`,
   `raw/geonames/cities15000/snapshot_date=YYYY-MM-DD/cities15000.zip`), with object metadata
   (for example the rate date the file is for). Where a source can answer with something unusable,
   the response is checked before it is stored (for example CBAR's web page instead of XML, or
   Open-Meteo data that does not match the cities). Rerunning a date overwrites the same key.
2. **Load to bronze:** parse the raw file into an Iceberg table (PyIceberg, typed schema) and
   **replace** the rows of that date or snapshot in one commit (`replace_rows` /
   `replace_range`: an overwrite with a filter), so a rerun never duplicates.
   Every bronze row carries lineage columns: `_ingested_at` (raw file written), `_loaded_at`
   (bronze row written), `_source_file` (the full s3:// key it came from) and `_dag_run_id` (the
   Airflow run, or `gha__<run>-<attempt>` in production).

Bronze keeps values as received (nested values as JSON strings, HTML unchanged); cleaning,
de-duplication and business rules belong to dbt ([ADR-0015](0015-dbt-medallion-layers-and-contracts.md)).
Weekly and monthly sources are loaded as snapshots (`snapshot_date`); in production they run only
when their latest snapshot is older than their period, on the laptop on their own DAG schedule.

## Alternatives considered

- **Load straight from the API into tables:** fewer moving parts, but a parsing bug loses data
  until the source is fetched again, which is impossible for revised or removed data, and there is
  no record of what the source actually said.
- **Append-only bronze** (every load adds rows): simple, but reruns create duplicates that every
  consumer must remove; replacing by date keeps bronze idempotent while history stays in raw.
- **Cleaning in the loader:** one step less, but mixes source quirks with business rules and makes
  reprocessing depend on Python changes instead of SQL models.

## Consequences

- Any day can be rerun or backfilled safely; a fixed parser can reload bronze from raw without
  calling the source again.
- Raw storage grows with every run (small: JSON, XML and one zip a month).
- Each row is traceable to its file and run; the dbt docs describe the lineage columns.
- Sources that revise data (Open-Meteo's archive) are handled by re-fetching a recent window and
  replacing it.
