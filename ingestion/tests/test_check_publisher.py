"""The publisher privilege check (ingestion.publish.check_publisher, make publisher-check)."""

from __future__ import annotations

from typing import Any

import pytest

from ingestion.publish import check_publisher as cp
from ingestion.publish.tables import TABLE_NAMES


class DbError(Exception):
    def __init__(self, sqlstate: str, message: str) -> None:
        super().__init__(message)
        self.sqlstate = sqlstate


class FakeConn:
    """Raises for statements that start with a denied prefix; records rollbacks."""

    def __init__(self, denied: tuple[str, ...] = (), code: str = "42501") -> None:
        self.denied, self.code = denied, code
        self.executed: list[str] = []
        self.rollbacks = 0

    def cursor(self) -> FakeConn:
        return self

    def __enter__(self) -> FakeConn:
        return self

    def __exit__(self, *exc: object) -> None:
        pass

    def execute(self, statement: str) -> None:
        self.executed.append(statement)
        if statement.startswith(self.denied):
            raise DbError(self.code, f"permission denied: {statement[:30]}")

    def rollback(self) -> None:
        self.rollbacks += 1


ALLOWED = cp.Check("allowed", ("select 1",), True)
DENIED = cp.Check("denied", ("create table api.x (id int)",), False)


def test_allowed_check_passes_when_it_succeeds_and_fails_otherwise() -> None:
    assert cp.run_check(FakeConn(), ALLOWED) == (True, "succeeded")
    passed, detail = cp.run_check(FakeConn(denied=("select",)), ALLOWED)
    assert not passed and detail.startswith("42501")


def test_denied_check_needs_insufficient_privilege() -> None:
    assert cp.run_check(FakeConn(denied=("create",)), DENIED)[0] is True
    assert cp.run_check(FakeConn(), DENIED) == (False, "succeeded, but must be denied")
    # Another error (for example a missing table) is not proof of a missing privilege.
    passed, detail = cp.run_check(FakeConn(denied=("create",), code="42P01"), DENIED)
    assert not passed and detail.startswith("42P01")


def test_every_check_is_rolled_back() -> None:
    conn = FakeConn(denied=("create", "drop", "truncate", "update api", "delete from ops"))
    results = cp.run_checks(conn)
    assert conn.rollbacks == len(cp.CHECKS) == len(results)
    assert not any(s.lstrip().lower().startswith("commit") for s in conn.executed)


def test_checks_cover_every_published_table_and_the_denials() -> None:
    labels = [c.label for c in cp.CHECKS]
    for table in TABLE_NAMES:
        assert f"publish api.{table} (temp table, delete, insert)" in labels
    denied = {c.label for c in cp.CHECKS if not c.allowed}
    assert {"create table in api", "read auth.users", "read storage.objects"} <= denied
    assert "set role postgres" in denied


def test_publish_steps_prove_rows_moved() -> None:
    """Under RLS without a policy, SELECT and DELETE see nothing: the asserts catch that."""
    steps = cp.publish_steps("dim_city")
    assert steps[0] == "create temporary table staging_dim_city (like api.dim_city) on commit drop"
    assert "select 1 / (count(*) > 0)::int from staging_dim_city" in steps
    assert "select 1 / (count(*) = 0)::int from api.dim_city" in steps


def test_connect_needs_the_publisher_password(monkeypatch: pytest.MonkeyPatch) -> None:
    with pytest.raises(SystemExit, match="PROD_PUBLISHER_DB_PASSWORD"):
        cp.connect({"SUPABASE_DB_HOST": "h", "SUPABASE_DB_USER": "postgres.ref"})

    seen: dict[str, Any] = {}
    import psycopg

    monkeypatch.setattr(psycopg, "connect", lambda **kw: seen.update(kw))
    cp.connect(
        {
            "SUPABASE_DB_HOST": "h",
            "SUPABASE_DB_USER": "postgres.abcref",
            "PROD_PUBLISHER_DB_PASSWORD": "pw",
        }
    )
    assert seen["user"] == "wanderlake_publisher.abcref"
    assert seen["autocommit"] is False and seen["sslmode"] == "require"
