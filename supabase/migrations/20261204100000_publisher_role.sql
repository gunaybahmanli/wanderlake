-- Low-privilege role for the production publisher (issue #49, ADR-0010 amendment).
--
-- wanderlake_publisher replaces the project owner (postgres) for everything the nightly job
-- writes: the published api tables, api.last_updated and ops.pipeline_runs. Migrations keep
-- running as the owner, in their own workflow step.
--
-- * Created NOLOGIN, without a password: no secret in git. `make prod-publisher-init` later sets
--   LOGIN and the password from .env (idempotent). This file never touches an existing role.
-- * Published tables: SELECT, INSERT, DELETE. The publish replaces each table in one transaction
--   (COPY into a temporary table LIKE the target, delete, insert), so no UPDATE or TRUNCATE.
-- * api.last_updated and ops.pipeline_runs: SELECT, INSERT, UPDATE (upserts), no DELETE.
-- * Row-level security is on for every api table (ADR-0010) and the owner bypassed it; the
--   publisher does not, so each api table gets a policy publisher_write for this role only
--   (USING and WITH CHECK true). Without it, its SELECT and DELETE would see no rows and its
--   INSERT would be rejected. The anon policy anon_read is unchanged.
-- * TEMPORARY on the database, for the staging tables.
-- * Nothing else: no CREATE on any schema, no access to wl_meta, iceberg_catalog, auth, storage
--   or other schemas, and no membership in postgres or any other role.
-- * Future api tables created by postgres get the same grants as the published tables; their
--   migration must add the publisher_write policy (a test checks every published table has it).
-- Idempotent: safe to run again.

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'wanderlake_publisher') then
    create role wanderlake_publisher nologin noinherit;
  end if;
  execute format('grant temporary on database %I to wanderlake_publisher', current_database());
end
$$;

grant usage on schema api, ops to wanderlake_publisher;

grant select, insert, delete on table
api.dim_country,
api.dim_city,
api.city_overview,
api.fct_exchange_rate,
api.fct_weather_daily,
api.agg_city_climate_monthly,
api.weather_forecast_latest,
api.travel_advice_current,
api.city_images
to wanderlake_publisher;

grant select, insert, update on table api.last_updated, ops.pipeline_runs to wanderlake_publisher;

alter default privileges for role postgres in schema api
grant select, insert, delete on tables to wanderlake_publisher;

do $$
declare
  t text;
begin
  foreach t in array array[
    'dim_country', 'dim_city', 'city_overview', 'fct_exchange_rate', 'fct_weather_daily',
    'agg_city_climate_monthly', 'weather_forecast_latest', 'travel_advice_current',
    'city_images', 'last_updated'
  ] loop
    execute format('drop policy if exists publisher_write on api.%I', t);
    execute format(
      'create policy publisher_write on api.%I as permissive for all to wanderlake_publisher '
      'using (true) with check (true)', t
    );
  end loop;
end
$$;
