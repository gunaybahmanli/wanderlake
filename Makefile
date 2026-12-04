.DEFAULT_GOAL := help
.PHONY: help setup lint format test clean up down ps logs psql s3-ls backfill test-dags \
	tofu-init tofu-fmt tofu-validate tofu-plan tofu-apply \
	web-install web-dev web-lint web-build web-test web-env web-e2e \
	trino lakehouse-init lakehouse-smoke-test build mode-query mode-ingest mode-full weather-backfill \
	config-load dbt-deps dbt-build dbt-test dbt-source-freshness dbt-docs dbt-manifest \
	publish api-check publisher-check prod-catalog-init prod-publisher-init prod-github-env \
	dbt-venv mcp-check docs-draft docs-check

PROFILE ?= core
SERVICE ?=
BUCKET ?= raw
DAG ?=
ARGS ?=
DBT_MCP_VERSION := 2.10.3
START ?=
END ?=
REPROCESS ?= none
MAX_ACTIVE_RUNS ?= 1
WEATHER_START ?= 2023-01-01

# dbt runs in a one-off container of the compose service "dbt" (our Airflow image, dbt in
# /opt/dbt-venv, project mounted read-write). It needs Trino (make mode-query), not Airflow.
DBT_RUN = $(COMPOSE_ALL) run --rm --no-deps dbt
DBT_DOCS_PORT ?= 8082
REQUIRE_TRINO = @docker inspect -f '{{.State.Health.Status}}' wanderlake-trino-1 2>/dev/null | grep -q healthy \
	|| { echo "Trino is not running: run 'make mode-query' first."; exit 1; }

# OpenTofu: load the root .env (credentials + TF_VAR_*) into the environment, then run in infra/tofu.
TOFU_DIR := infra/tofu
TOFU_PLAN := wanderlake.tfplan
# The website's Supabase anon key is passed on from SUPABASE_ANON_KEY, so .env holds it once.
TOFU = test -f .env || { echo "Missing .env: run 'cp .env.example .env' and fill it in."; exit 1; }; \
	set -a && . ./.env && TF_VAR_supabase_anon_key="$${SUPABASE_ANON_KEY:-}" && set +a && cd $(TOFU_DIR) && tofu
# Compose: PROFILE may list several profiles, e.g. make up PROFILE="core query".
# COMPOSE_ALL enables every profile, so exec/run/ps/logs/down reach any running service.
COMPOSE_BASE := docker compose --env-file .env -f infra/compose/compose.yaml
COMPOSE := $(COMPOSE_BASE) $(foreach p,$(PROFILE),--profile $(p))
COMPOSE_ALL := $(COMPOSE_BASE) --profile '*'
TRINO_CLI := $(COMPOSE_ALL) exec -T trino trino --catalog iceberg

help: ## Show this help
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'

setup: ## Install dev dependencies and git hooks
	@uv sync
	@uv run pre-commit install

lint: ## Run all pre-commit hooks on every file
	@uv run pre-commit run --all-files

format: ## Format and auto-fix Python code with ruff
	@uv run ruff format .
	@uv run ruff check --fix .

test: ## Run the test suite (DAG integrity tests are skipped without Airflow)
	@uv run pytest

test-dags: ## Run DAG integrity tests inside the running Airflow container
	@$(COMPOSE_ALL) exec airflow bash -c 'set -e; \
		export PYTHONPATH="/tmp/test-deps:$$PYTHONPATH" DAGS_FOLDER=/opt/airflow/dags; \
		python -c "import pytest" 2>/dev/null || pip install --quiet --disable-pip-version-check --target /tmp/test-deps pytest; \
		python -m pytest -p no:cacheprovider --rootdir=/tmp -v /opt/wanderlake/tests/dags'

clean: ## Remove tool caches
	@rm -rf .ruff_cache .pytest_cache
	@find . -type d -name __pycache__ -not -path './.venv/*' -prune -exec rm -rf {} +

build: ## Build the custom Airflow image (wanderlake-airflow:local) from infra/airflow
	@$(COMPOSE_ALL) build airflow

up: ## Start PROFILE (default core); several at once: make up PROFILE="core query"
	@test -f .env || { echo "Missing .env: run 'cp .env.example .env' and fill it in."; exit 1; }
	@$(COMPOSE) up -d

# Modes for a 4 GB machine: Airflow and Trino are not meant to run together for long.
# All modes work whether the containers exist yet or not (compose creates what is missing).
mode-query: ## Query mode: postgres + seaweedfs + trino running, airflow stopped
	@$(COMPOSE_ALL) stop airflow
	@$(COMPOSE_ALL) up -d --wait postgres seaweedfs trino
	@$(COMPOSE_ALL) ps --format 'table {{.Service}}\t{{.Status}}'

mode-ingest: ## Ingest mode: core profile running (postgres, seaweedfs, airflow), trino stopped
	@$(COMPOSE_ALL) stop trino
	@$(COMPOSE_BASE) --profile core up -d --wait postgres seaweedfs airflow
	@$(COMPOSE_ALL) ps --format 'table {{.Service}}\t{{.Status}}'

mode-full: ## Full mode: core + trino (wanderlake_transform needs Airflow and Trino; watch memory)
	@$(COMPOSE_BASE) --profile core --profile query up -d --wait postgres seaweedfs airflow trino
	@$(COMPOSE_ALL) ps --format 'table {{.Service}}\t{{.Status}}'

down: ## Stop all services of every profile (data volumes are kept)
	@$(COMPOSE_ALL) down

ps: ## Show service status and health
	@$(COMPOSE_ALL) ps -a

logs: ## Follow logs (all services, or one: make logs SERVICE=airflow)
	@$(COMPOSE_ALL) logs -f --tail=200 $(SERVICE)

psql: ## Open psql in the wanderlake database
	@$(COMPOSE_ALL) exec postgres sh -c 'psql -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"'

s3-ls: ## List objects in a bucket (default: make s3-ls BUCKET=raw)
	@$(COMPOSE_ALL) run --rm --no-deps --entrypoint aws s3-init s3 ls "s3://$(BUCKET)" --recursive --human-readable

backfill: ## Backfill: make backfill DAG=x START=YYYY-MM-DD END=YYYY-MM-DD [REPROCESS=completed] [MAX_ACTIVE_RUNS=1]
	@test -n "$(DAG)" -a -n "$(START)" -a -n "$(END)" || { echo "Usage: make backfill DAG=<dag_id> START=YYYY-MM-DD END=YYYY-MM-DD"; exit 1; }
	@$(COMPOSE_ALL) exec airflow airflow backfill create --dag-id "$(DAG)" --from-date "$(START)" --to-date "$(END)" \
		--reprocess-behavior "$(REPROCESS)" --max-active-runs "$(MAX_ACTIVE_RUNS)"

tofu-init: ## OpenTofu: download pinned providers (updates .terraform.lock.hcl)
	@$(TOFU) init -input=false

tofu-fmt: ## OpenTofu: format all .tf files
	@$(TOFU) fmt -recursive

tofu-validate: ## OpenTofu: validate the configuration
	@$(TOFU) validate

tofu-plan: ## OpenTofu: show changes and save an encrypted plan for tofu-apply
	@$(TOFU) plan -input=false -out=$(TOFU_PLAN)

tofu-apply: ## OpenTofu: apply exactly the plan saved by tofu-plan
	@test -f $(TOFU_DIR)/$(TOFU_PLAN) || { echo "No saved plan: run 'make tofu-plan' first and review it."; exit 1; }
	@$(TOFU) apply -input=false $(TOFU_PLAN) && rm -f $(TOFU_PLAN)

web-install: ## Website: install exact dependencies from web/package-lock.json
	@cd web && npm ci --no-fund

web-dev: ## Website: run the Next.js dev server on http://localhost:3000
	@cd web && npm run dev

web-lint: ## Website: run ESLint
	@cd web && npm run lint

web-build: ## Website: production build
	@cd web && npm run build

web-test: ## Website: run the unit tests (Vitest)
	@cd web && npm test

# Playwright runs in its official image (browser and system libraries included), so nothing is
# installed on the host. The image tag must equal the installed @playwright/test, so it is read
# from web/package-lock.json (Dependabot updates the package; the image follows by itself).
PLAYWRIGHT_VERSION := $(shell python3 -c "import json; print(json.load(open('web/package-lock.json'))['packages']['node_modules/@playwright/test']['version'])" 2>/dev/null)
PLAYWRIGHT_IMAGE = mcr.microsoft.com/playwright:v$(PLAYWRIGHT_VERSION)-noble

web-e2e: ## Website: end-to-end tests (Playwright, Chromium) on a fixture build; optional locally, CI runs them
	@test -n "$(PLAYWRIGHT_VERSION)" || { echo "Cannot read @playwright/test from web/package-lock.json."; exit 1; }
	@echo "Builds web/ with fixture data (replaces web/.next), then runs Playwright in $(PLAYWRIGHT_IMAGE)."
	@echo "Stop the data stack first (make down): Chromium needs a few hundred MB."
	@cd web && DATA_SOURCE=fixture npm run build
	@docker run --rm --network host --user "$$(id -u):$$(id -g)" -e HOME=/tmp -e CI=1 \
		-v "$(CURDIR)/web":/work -w /work $(PLAYWRIGHT_IMAGE) npx playwright test

web-env: ## Website: write web/.env.local (Supabase URL and anon key) from the root .env, for local dev
	@test -f .env || { echo "Missing .env: run 'cp .env.example .env' and fill it in."; exit 1; }
	@./web/scripts/write-env-local.sh

trino: ## Open the Trino CLI on the iceberg catalog (needs PROFILE including query)
	@$(COMPOSE_ALL) exec trino trino --catalog iceberg

lakehouse-init: ## Create the bronze, silver and gold Iceberg schemas (idempotent)
	@$(COMPOSE_ALL) exec -T trino bash /opt/wanderlake/sql/bootstrap.sh

lakehouse-smoke-test: ## Create, write, read and drop a temporary Iceberg table; show its files
	@echo "== 1. create iceberg.bronze.smoke_test, insert a row, read it back"
	@$(TRINO_CLI) --file /opt/wanderlake/sql/smoke-test.sql
	@echo "== 2. files under s3://lakehouse/warehouse/bronze/"
	@$(COMPOSE_ALL) run --rm --no-deps --entrypoint aws s3-init s3 ls s3://lakehouse/warehouse/bronze/ --recursive --human-readable
	@echo "== 3. drop the table"
	@$(TRINO_CLI) --execute "DROP TABLE iceberg.bronze.smoke_test"
	@echo "== 4. files after the drop"
	@$(COMPOSE_ALL) run --rm --no-deps --entrypoint aws s3-init s3 ls s3://lakehouse/warehouse/bronze/ --recursive --human-readable || echo "(none)"

weather-backfill: ## One-time Open-Meteo history backfill, month by month (WEATHER_START=2023-01-01)
	@$(COMPOSE_ALL) exec -T airflow python -m ingestion.sources.open_meteo backfill --start "$(WEATHER_START)"

config-load: ## Copy config/cities.yaml into iceberg.bronze.config_cities (full replace)
	@$(COMPOSE_ALL) run --rm --no-deps --entrypoint python airflow -m ingestion.sources.config_cities

dbt-deps: ## dbt: install packages (dbt_utils)
	@$(DBT_RUN) deps

dbt-manifest: ## dbt: parse the project into dbt/target/manifest.json for Cosmos (rerun after model changes)
	@$(DBT_RUN) parse
	@echo "dbt/target/manifest.json updated: wanderlake_transform picks it up on the next DAG parse."

# Developer tools (ADR-0013): local dbt for the dbt MCP server and make docs-draft.
dbt-venv: ## Dev tools: local dbt in .venv-dbt (same pins as the image, CI and prod)
	@uv venv --allow-existing -q .venv-dbt --python 3.12
	@uv pip install -q --python .venv-dbt -r infra/airflow/requirements-dbt.txt
	@.venv-dbt/bin/dbt --version 2>/dev/null | grep installed

mcp-check: ## Dev tools: start the dbt MCP server, fail if any tool can write (ARGS="--lineage ...")
	$(REQUIRE_TRINO)
	@uvx --quiet --from dbt-mcp==$(DBT_MCP_VERSION) python scripts/mcp_check.py $(ARGS) 2>/dev/null

docs-draft: ## Dev tools: draft missing dbt descriptions with local Ollama, marked (draft)
	$(REQUIRE_TRINO)
	@if [ -f .env ]; then set -a; . ./.env; set +a; fi; uv run python -m ai.docs_draft $(ARGS)

docs-check: ## Dev tools: fail while any (draft) description is unreviewed (also in CI)
	@uv run python -m ai.check_draft_docs

dbt-build: ## dbt: build all models and run all tests (needs make mode-query)
	$(REQUIRE_TRINO)
	@$(DBT_RUN) build

dbt-test: ## dbt: run tests only (needs make mode-query)
	$(REQUIRE_TRINO)
	@$(DBT_RUN) test

dbt-source-freshness: ## dbt: check source freshness (needs make mode-query)
	$(REQUIRE_TRINO)
	@$(DBT_RUN) source freshness

dbt-docs: ## dbt: generate docs and serve them on http://localhost:8082 (needs make mode-query)
	$(REQUIRE_TRINO)
	@$(DBT_RUN) docs generate
	@echo "dbt docs on http://localhost:$(DBT_DOCS_PORT) (Ctrl+C to stop)"
	@$(COMPOSE_ALL) run --rm --no-deps -p $(DBT_DOCS_PORT):$(DBT_DOCS_PORT) dbt \
		docs serve --host 0.0.0.0 --port $(DBT_DOCS_PORT) --no-browser

prod-catalog-init: ## Prod: Iceberg catalog role, schema and tables in Supabase (one-time, idempotent)
	@test -f .env || { echo "Missing .env"; exit 1; }
	@set -a && . ./.env && SUPABASE_DB_PASSWORD="$${TF_VAR_supabase_db_password:-}" && set +a \
		&& bash infra/prod/catalog-init.sh

prod-publisher-init: ## Prod: let wanderlake_publisher log in with PROD_PUBLISHER_DB_PASSWORD (idempotent; after the migration)
	@test -f .env || { echo "Missing .env"; exit 1; }
	@set -a && . ./.env && SUPABASE_DB_PASSWORD="$${TF_VAR_supabase_db_password:-}" && set +a \
		&& bash infra/prod/publisher-init.sh

publisher-check: ## Prod: prove wanderlake_publisher can publish and nothing else (rolled back, changes nothing)
	@test -f .env || { echo "Missing .env"; exit 1; }
	@set -a && . ./.env && set +a \
		&& PYTHONPATH=ingestion/src uv run --no-sync python -m ingestion.publish.check_publisher

prod-github-env: ## Prod: GitHub Environment "production" (main only) and its secrets from .env
	@test -f .env || { echo "Missing .env"; exit 1; }
	@set -a && . ./.env && set +a && bash infra/prod/github-environment.sh

publish: ## Cloud: publish gold to Supabase (api) and R2 Parquet, then verify row counts (needs Airflow)
	@docker inspect -f '{{.State.Health.Status}}' wanderlake-airflow-1 2>/dev/null | grep -q healthy \
		|| { echo "Airflow is not running: run 'make mode-full' (or mode-ingest) first."; exit 1; }
	@$(COMPOSE_ALL) exec -T airflow python -m ingestion.publish

api-check: ## Cloud: prove the public REST API is read-only for the anon key (SELECT ok, writes rejected)
	@test -f .env || { echo "Missing .env"; exit 1; }
	@set -a && . ./.env && set +a && ./supabase/check-read-only.sh
