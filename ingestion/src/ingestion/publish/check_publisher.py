"""Prove the publisher role's privileges against the live database (make publisher-check).

    python -m ingestion.publish.check_publisher

Logs in as wanderlake_publisher.<project ref> with PROD_PUBLISHER_DB_PASSWORD (issue #49) and
checks that it can do what the publish does, and nothing else:

- allowed: for every published table, the publish's own steps (temporary table LIKE the target,
  delete, insert); the upserts on api.last_updated and ops.pipeline_runs; reading them back;
- denied: DDL (create table in api, ops and public, create schema, drop and truncate), UPDATE on
  a published table, DELETE on ops.pipeline_runs, reading auth, storage, wl_meta and
  iceberg_catalog, and becoming postgres.

Every check runs in its own transaction, which is always rolled back: nothing is changed, and
readers of the API never see the deletes. Prints one line per check, never a password; exits 1
if any check fails.

Needs (from .env, see the Makefile): SUPABASE_DB_HOST, SUPABASE_DB_PORT, SUPABASE_DB_NAME,
SUPABASE_DB_USER (the owner's, for the project ref) and PROD_PUBLISHER_DB_PASSWORD.
"""

from __future__ import annotations

import os
import sys
from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any

from ingestion.publish.tables import TABLE_NAMES

ROLE = "wanderlake_publisher"
INSUFFICIENT_PRIVILEGE = "42501"
DIVISION_BY_ZERO = "22012"


@dataclass(frozen=True)
class Check:
    label: str
    statements: tuple[str, ...]
    allowed: bool  # True: must succeed; False: must fail with insufficient_privilege


def publish_steps(table: str) -> tuple[str, ...]:
    """What supabase.replace_table does, with the staging table filled from the target itself.

    The asserts (1 / false = division by zero) prove that rows really moved: row-level security
    without a policy for the role would make SELECT and DELETE see nothing and pass silently.
    Every published table has rows in prod, so an empty table also fails the check."""
    staging = f"staging_{table}"
    return (
        f"create temporary table {staging} (like api.{table}) on commit drop",
        f"insert into {staging} select * from api.{table}",
        f"select 1 / (count(*) > 0)::int from {staging}",  # the role can read the rows
        f"delete from api.{table}",
        f"select 1 / (count(*) = 0)::int from api.{table}",  # ...and delete them
        f"insert into api.{table} select * from {staging}",
        f"select 1 / ((select count(*) from api.{table}) = (select count(*) from {staging}))::int",
    )


CHECKS: tuple[Check, ...] = (
    Check(
        "connected as wanderlake_publisher, not a member of postgres",
        (
            f"select 1 / (current_user = '{ROLE}')::int",
            f"select 1 / (not pg_has_role('{ROLE}', 'postgres', 'member'))::int",
        ),
        True,
    ),
    *(
        Check(f"publish api.{t} (temp table, delete, insert)", publish_steps(t), True)
        for t in TABLE_NAMES
    ),
    Check(
        "upsert api.last_updated",
        (
            "insert into api.last_updated (id, published_at, run_id) "
            "values (true, now(), 'publisher-check') "
            "on conflict (id) do update set published_at = excluded.published_at, "
            "run_id = excluded.run_id",
        ),
        True,
    ),
    Check(
        "insert and update ops.pipeline_runs",
        (
            "insert into ops.pipeline_runs (run_id, run_attempt, environment, trigger, status) "
            "values ('publisher-check', 1, 'prod', 'check', 'running') "
            "on conflict (run_id, run_attempt) do update set status = 'running'",
            "update ops.pipeline_runs set status = 'succeeded' where run_id = 'publisher-check'",
            "select count(*) from ops.pipeline_runs",
        ),
        True,
    ),
    Check("create table in api", ("create table api.publisher_check (id int)",), False),
    Check("create table in ops", ("create table ops.publisher_check (id int)",), False),
    Check("create table in public", ("create table public.publisher_check (id int)",), False),
    Check("create schema", ("create schema publisher_check",), False),
    Check("drop table api.dim_city", ("drop table api.dim_city",), False),
    Check("truncate api.dim_city", ("truncate api.dim_city",), False),
    Check("update api.dim_city", ("update api.dim_city set city_id = city_id",), False),
    Check("delete from ops.pipeline_runs", ("delete from ops.pipeline_runs",), False),
    Check("read auth.users", ("select count(*) from auth.users",), False),
    Check("read storage.objects", ("select count(*) from storage.objects",), False),
    Check(
        "read wl_meta.schema_migrations", ("select count(*) from wl_meta.schema_migrations",), False
    ),
    Check(
        "read iceberg_catalog.iceberg_tables",
        ("select count(*) from iceberg_catalog.iceberg_tables",),
        False,
    ),
    Check("set role postgres", ("set role postgres",), False),
)


def run_check(conn: Any, check: Check) -> tuple[bool, str]:
    """(passed, detail). Always rolls back."""
    try:
        with conn.cursor() as cur:
            for statement in check.statements:
                cur.execute(statement)
        succeeded, detail = True, "succeeded"
    except Exception as exc:  # noqa: BLE001 - every database error is a result here
        code = getattr(exc, "sqlstate", None)
        succeeded = False
        if code == DIVISION_BY_ZERO:  # one of the 1 / (condition)::int asserts
            detail = f"{code}: assert failed (rows not seen or not moved: RLS policy missing?)"
        else:
            detail = f"{code or type(exc).__name__}: {' '.join(str(exc).split())[:120]}"
    finally:
        conn.rollback()
    if check.allowed:
        return succeeded, detail
    if succeeded:
        return False, "succeeded, but must be denied"
    return detail.startswith(INSUFFICIENT_PRIVILEGE), detail


def run_checks(conn: Any, checks: tuple[Check, ...] = CHECKS) -> list[tuple[Check, bool, str]]:
    return [(check, *run_check(conn, check)) for check in checks]


def connect(env: Mapping[str, str] | None = None) -> Any:
    import psycopg

    env = os.environ if env is None else env
    missing = [
        n
        for n in ("SUPABASE_DB_HOST", "SUPABASE_DB_USER", "PROD_PUBLISHER_DB_PASSWORD")
        if not env.get(n)
    ]
    if missing:
        raise SystemExit(f"missing environment variables: {', '.join(missing)}")
    project_ref = env["SUPABASE_DB_USER"].split(".", 1)[-1]
    return psycopg.connect(
        host=env["SUPABASE_DB_HOST"],
        port=int(env.get("SUPABASE_DB_PORT") or 5432),
        user=f"{ROLE}.{project_ref}",
        password=env["PROD_PUBLISHER_DB_PASSWORD"],
        dbname=env.get("SUPABASE_DB_NAME") or "postgres",
        sslmode="require",
        connect_timeout=15,
        application_name="wanderlake-publisher-check",
        autocommit=False,  # every check is one transaction, rolled back
    )


def main() -> int:
    with connect() as conn:
        results = run_checks(conn)
    for check, passed, detail in results:
        want = "allowed" if check.allowed else "denied"
        print(f"{'ok  ' if passed else 'FAIL'}  {check.label:<58} ({want}) {detail}")
    failed = sum(not passed for _, passed, _ in results)
    print(f"\n{len(results) - failed} of {len(results)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
