# Local development

Running the stack on a laptop (Docker on WSL2, 4 GB), browsing storage, the lakehouse commands, adding a city, and the developer tools. Back to the [README](../README.md).

## Run locally

Prerequisites: Docker with Docker Compose v2, `make`, and about 3 GB of free RAM for the `core` profile.

1. Create your local environment file and replace every `change-me` value:

   ```bash
   cp .env.example .env
   ```

2. Start the services. Profiles group them so the stack fits in about 4 GB of RAM:

   | Profile | Services |
   |---|---|
   | `core` | Postgres + pgvector, SeaweedFS, Airflow |
   | `query` | Trino (Iceberg lakehouse engine) |

   ```bash
   make up                       # same as: make up PROFILE=core
   make up PROFILE="core query"  # core plus Trino
   make ps                       # wait until every service is "healthy" (Airflow takes 1-2 minutes)
   ```

   Airflow runs on a custom image, `wanderlake-airflow:local`, built from [`infra/airflow/`](../infra/airflow/): the official Airflow 3.4.0 image plus PyIceberg, Astronomer Cosmos, and dbt-trino in a separate virtualenv ([ADR-0007](adr/0007-custom-airflow-image.md)). `make up` builds it the first time; after changing anything in `infra/airflow/`, run `make build` and then `make up` again.

   **Memory tips (4 GB machines).** Airflow and Trino together use most of a 4 GB WSL machine, so switch between three modes instead of leaving everything running:

   | Mode | Running | Use it for | Memory (measured) |
   |---|---|---|---|
   | `make mode-ingest` | postgres, seaweedfs, airflow (trino stopped) | ingestion DAGs, backfills | about 1.3 GiB idle |
   | `make mode-query` | postgres, seaweedfs, trino (airflow stopped) | Trino queries, `make dbt-*` | about 1.1 GiB idle |
   | `make mode-full` | postgres, seaweedfs, airflow, trino | `wanderlake_transform` (dbt from Airflow needs Trino) | peak 2.4 GiB during a transform run (airflow 1.36 GiB, trino 1.04 GiB); WSL `available` never below 676 MB |

   - Full mode is the tightest: run it for `wanderlake_transform` (about 8-10 minutes) and go back to `make mode-ingest` afterwards. If WSL `available` memory (`free -m`) falls below about 500 MB, stop Trino first.
   - All modes work whether the containers exist or not, and they wait until the services are healthy. On a brand-new install, run `make up` once first: it also runs the one-shot bucket setup.
   - Trino does not restart on its own (`restart: "no"`), so a WSL restart never brings the whole stack back at once.
   - Run backfills one date at a time (`MAX_ACTIVE_RUNS=1`, the default).
   - **One Airflow task at a time** (`AIRFLOW__CORE__PARALLELISM=1`, `mem_limit: 2g`). Airflow idles at about 1.0 GiB, and every running task adds about 0.45 GiB, because Airflow 3 runs each task in its own supervisor and worker processes (the GeoNames load measured 1.48 GiB at its peak). Two tasks at once, such as `frankfurter_rates` and `cbar_rates` at 16:30, could pass 1.9 GiB, so tasks queue instead; that costs about a minute a day. This is sized for an 8 GB laptop with WSL limited to 4 GB: **revisit both settings after the RAM upgrade.**
   - Stop the stack (`make down`) before building images (`make build`).

3. Open the services:

   | Service | URL / port | Login |
   |---|---|---|
   | Airflow UI | http://localhost:8080 | `AIRFLOW_ADMIN_USER` / `AIRFLOW_ADMIN_PASSWORD` from `.env` |
   | S3 API (SeaweedFS) | http://localhost:8333 (path-style) | `S3_ACCESS_KEY` / `S3_SECRET_KEY` from `.env` |
   | SeaweedFS filer UI | http://localhost:8888/buckets/ | none (read-only file browser, local only) |
   | SeaweedFS master UI | http://localhost:9333 | none (cluster status) |
   | Postgres | `localhost:5432`, database `wanderlake` | `POSTGRES_USER` / `POSTGRES_PASSWORD` from `.env` |
   | Trino (profile `query`) | http://localhost:8081 (web UI), or `make trino` | any user name, no password (local only) |

   On first start, the one-shot `s3-init` container creates the `raw` and `lakehouse` buckets.

4. Useful commands:

   ```bash
   make logs                  # follow all logs
   make logs SERVICE=airflow  # follow one service
   make psql                  # psql shell in the wanderlake database
   ```

5. Stop everything (data is kept in Docker volumes):

   ```bash
   make down
   ```

   `make down` stops the services of every profile. To also delete all data, run `docker compose --env-file .env -f infra/compose/compose.yaml --profile '*' down -v`.

### Browsing object storage from the command line

SeaweedFS has no MinIO-style console. Use any S3 client with path-style addressing, for example the AWS CLI in Docker (no local install needed):

```bash
set -a; . ./.env; set +a
aws_s3() {
  docker run --rm --network host \
    -e AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY" -e AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY" \
    -e AWS_DEFAULT_REGION="$S3_REGION" -e AWS_ENDPOINT_URL="$S3_ENDPOINT" \
    amazon/aws-cli:2.41.0 s3 "$@"
}
aws_s3 ls                          # list buckets
aws_s3 ls s3://raw --recursive     # list files in a bucket
```

Or use the SeaweedFS shell inside the container:

```bash
docker exec -it wanderlake-seaweedfs-1 weed shell
> s3.bucket.list
> fs.ls /buckets/raw
```

## Lakehouse

Lakehouse tables are [Apache Iceberg](https://iceberg.apache.org/) tables queried with Trino ([ADR-0003](adr/0003-use-iceberg-with-sql-catalog.md)):

- **Catalog:** Iceberg JDBC catalog in Postgres (database `iceberg_catalog`, its own role).
- **Data files:** the SeaweedFS bucket `lakehouse`, under `s3://lakehouse/warehouse/`.
- **Layers** (one Iceberg schema each): `bronze` (raw data as delivered), `silver` (cleaned and conformed), `gold` (modelled for the API, website and dashboards).

```bash
make up PROFILE="core query"   # Trino needs Postgres and SeaweedFS from core
make lakehouse-init            # create the bronze, silver and gold schemas (idempotent)
make lakehouse-smoke-test      # write, read and drop a test table; shows its files
make trino                     # interactive Trino shell on the iceberg catalog
```

Example queries in the Trino shell:

```sql
SHOW SCHEMAS FROM iceberg;
SHOW TABLES FROM iceberg.bronze;
SELECT * FROM iceberg.bronze."<table>$snapshots";   -- Iceberg table history
```

## Cities

[`config/cities.yaml`](../config/cities.yaml) is the single source of truth for the cities Wanderlake covers. Every city-aware connector reads it through `ingestion.config.load_cities()`, which validates it (unique slug ids, ISO country and currency codes, coordinate ranges, IANA time zone, `rate_source`).

To add a city:

1. Add an entry to `config/cities.yaml` with all fields: `id` (lowercase kebab-case, e.g. `new-york-city`), `name`, `country_code` (ISO 3166-1 alpha-2), `timezone` (IANA, e.g. `Asia/Baku`), `latitude` and `longitude` (city centre, 4 decimals), `currency` (ISO 4217).
2. Set `rate_source`: `ecb` if the currency is EUR or appears in the [ECB euro reference rates](https://www.ecb.europa.eu/stats/policy_and_exchange_rates/euro_reference_exchange_rates/html/index.en.html), otherwise `cbar`.
3. Set `inside_airbnb`: `true` if the city is on the Inside Airbnb [Get the Data](https://insideairbnb.com/get-the-data/) page, `false` if not, `null` if not checked yet.
4. Run `make test`: the config tests fail with a message naming the city and field if anything is wrong. Update the expected id list in `ingestion/tests/test_config.py`.

The Airflow container mounts `config/` read-only at `/opt/wanderlake/config`, so DAGs read the same file.

## Development

Prerequisites: [uv](https://docs.astral.sh/uv/) and `make`.

| Command | What it does |
|---|---|
| `make setup` | Installs the Python dev tools (ruff, sqlfluff, pre-commit, pytest) with uv and installs the git pre-commit hooks |
| `make lint` | Runs every pre-commit hook on all files: whitespace and file checks, ruff, sqlfluff and gitleaks |
| `make format` | Formats Python code and applies safe lint fixes with ruff |
| `make test` | Runs the pytest suite (DAG integrity tests are skipped, since Airflow is not installed locally) |
| `make test-dags` | Runs the DAG integrity tests inside the running Airflow container (needs `make up`) |

Run `make` on its own to list all targets. The hooks also run automatically on every `git commit`.

CI (GitHub Actions) runs the same checks on every pull request and push to `main`: lint, unit tests, and DAG integrity against Airflow 3.4.0. Dependabot opens weekly grouped updates for GitHub Actions and Python dependencies.

## Developer tools

AI helpers for working on the dbt project, both local and both kept away from production
([ADR-0013](adr/0013-ai-assisted-development-dbt-mcp-and-reviewed-ai-docs.md)).

**dbt MCP server (read-only).** Claude Code can inspect the dbt project through the official
open-source [dbt MCP server](https://github.com/dbt-labs/dbt-mcp) (dbt Labs), configured at
project scope in [`.mcp.json`](../.mcp.json) and started by
[`scripts/dbt-mcp.sh`](../scripts/dbt-mcp.sh) (`dbt-mcp` 2.10.3, pinned).

- **Tools:** only `list`, `parse`, `compile`, `show`, `get_lineage_dev` and `get_node_details_dev`: project discovery, lineage, model and column details, compiled SQL and small previews (`show` returns 5 rows by default). `build`, `run`, `test`, `seed`, `clone`, `docs` and every dbt platform toolset are off.
- **Database:** the laptop's dev Trino only (target `local`), as the Trino user `wanderlake_mcp`, which Trino's access control limits to reads ([`rules.json`](../infra/compose/trino/etc/rules.json)). This second layer matters because `show` runs the SQL it is given: SQL with its own `LIMIT` is not wrapped.
- **Start:** `make mode-query` (Trino), `make dbt-venv` once (local dbt in `.venv-dbt`, same pins as CI and prod), then open Claude Code in the repository and approve the project server `dbt` when asked.
- **Check:** `/mcp` in Claude Code (or `claude mcp list`) shows `dbt` as connected. `make mcp-check` starts the server on its own, lists its tools and fails if any tool that writes is exposed; `make mcp-check ARGS="--lineage model.wanderlake.fct_exchange_rate --node city_overview"` also calls two tools.

**AI-drafted dbt docs (human-reviewed).** `make docs-draft` (needs `make mode-query` and
`make dbt-venv`) finds models, seeds, source tables and columns without a description, including
columns that exist in Trino but are missing from the YAML, and asks a local
[Ollama](https://ollama.com) model (`llama3.2:3b` by default, `OLLAMA_MODEL` to change) for a
one-sentence draft from the name, the model SQL, the column type and up to 3 sample values (read
as `wanderlake_mcp`, `LIMIT 5`). Nothing leaves the machine.

- Drafts are written into the YAML with the prefix `(draft) `. Review each one, fix it, and remove the marker. Existing descriptions are never changed; very short ones are only listed. Options: `ARGS="--select <name> --dry-run"`.
- `make docs-check`, and the CI job "No unreviewed AI drafts in dbt docs", fail while any `(draft)` marker remains, so unreviewed AI text cannot reach `main` unnoticed.
- Ollama runs on Windows. WSL (NAT networking) reaches it at the Windows host, which is WSL's default gateway (`ip route`); the script tries `OLLAMA_HOST`, then `localhost`, then the gateway, and stops with instructions if none answers. Ollama must listen on all interfaces (`OLLAMA_HOST=0.0.0.0` in the Windows environment).
