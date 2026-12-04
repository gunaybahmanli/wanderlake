#!/usr/bin/env bash
# Prod publisher role in Supabase Postgres (issue #49, ADR-0010): lets wanderlake_publisher log in
# with PROD_PUBLISHER_DB_PASSWORD. Idempotent: re-running re-syncs the password and changes
# nothing else. Run with: make prod-publisher-init
#
# The role and its grants come from the migration supabase/migrations/*_publisher_role.sql
# (NOLOGIN, no password in git). Apply it first (the prod workflow's migrate step does); this
# script fails if the role does not exist yet. Through the session pooler the role logs in as
# wanderlake_publisher.<project ref>.
#
# Needs (from .env, see the Makefile): SUPABASE_DB_HOST, SUPABASE_DB_PORT, SUPABASE_DB_USER,
# SUPABASE_DB_NAME, SUPABASE_DB_PASSWORD (owner) and PROD_PUBLISHER_DB_PASSWORD.
# psql runs in the Postgres image; passwords are passed as environment variables, never as args.
set -euo pipefail

: "${SUPABASE_DB_HOST:?}" "${SUPABASE_DB_USER:?}" "${SUPABASE_DB_PASSWORD:?}"
: "${PROD_PUBLISHER_DB_PASSWORD:?set PROD_PUBLISHER_DB_PASSWORD in .env}"
PORT="${SUPABASE_DB_PORT:-5432}"
DB="${SUPABASE_DB_NAME:-postgres}"
ROLE=wanderlake_publisher
IMAGE="${PSQL_IMAGE:-pgvector/pgvector:0.8.7-pg17-bookworm}"

# Same as catalog-init.sh: the password is sent as a SCRAM-SHA-256 verifier computed here, never
# as plain text (an ALTER ROLE statement can end up in server logs).
PUBLISHER_PW_SCRAM="$(python3 - <<'PY'
import base64, hashlib, hmac, os
password = os.environ["PROD_PUBLISHER_DB_PASSWORD"].encode()
salt, iterations = os.urandom(16), 4096
salted = hashlib.pbkdf2_hmac("sha256", password, salt, iterations)
client_key = hmac.new(salted, b"Client Key", "sha256").digest()
stored_key = hashlib.sha256(client_key).digest()
server_key = hmac.new(salted, b"Server Key", "sha256").digest()
b64 = lambda b: base64.b64encode(b).decode()
print(f"SCRAM-SHA-256${iterations}:{b64(salt)}${b64(stored_key)}:{b64(server_key)}")
PY
)"
export PUBLISHER_PW_SCRAM

PGPASSWORD="$SUPABASE_DB_PASSWORD" \
    docker run --rm -i -e PGPASSWORD -e PUBLISHER_PW_SCRAM -e PGSSLMODE=require "$IMAGE" \
    psql -v ON_ERROR_STOP=1 -X -q -h "$SUPABASE_DB_HOST" -p "$PORT" -U "$SUPABASE_DB_USER" \
    -d "$DB" -v role="$ROLE" <<'SQL'
\getenv pw PUBLISHER_PW_SCRAM
SELECT NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role') AS missing \gset
\if :missing
  \echo 'role wanderlake_publisher does not exist: apply the Supabase migrations first'
  SELECT 1 / 0 AS apply_migrations_first;
\endif
ALTER ROLE :"role" WITH LOGIN PASSWORD :'pw';
SELECT rolname, rolcanlogin, rolsuper, rolcreaterole, rolcreatedb, rolinherit
FROM pg_roles WHERE rolname = :'role';
SQL

echo "publisher role ready: $ROLE (check it with: make publisher-check)"
