#!/usr/bin/env bash
# GitHub Environment "production" for .github/workflows/prod-pipeline.yml (ADR-0012): creates the
# environment, limits it to the main branch only, and sets its secrets from .env.
# Run with: make prod-github-env
# Production is published only from main, after merge; feature branches are never allowed
# (docs/runbooks/prod-pipeline.md, "Changes that affect production").
#
# Secret values go to gh on stdin, never as arguments, and are never printed. Settings that are
# not secret (bucket names, catalog name, region...) live in the workflow file instead.
#
# Supabase logins (issue #49):
#   SUPABASE_OWNER_DB_*  the project owner (postgres.<ref>); used only by the migrate step
#   SUPABASE_DB_*        the publisher: wanderlake_publisher.<ref> with PROD_PUBLISHER_DB_PASSWORD
# Rollback to publishing as the owner: PUBLISH_AS=owner make prod-github-env
set -euo pipefail

REPO="${GITHUB_REPOSITORY:-gunaybahmanli/wanderlake}"
ENVIRONMENT=production
BRANCHES=main  # fixed on purpose: never add a feature branch
PUBLISH_AS="${PUBLISH_AS:-publisher}"
POLICIES="repos/$REPO/environments/$ENVIRONMENT/deployment-branch-policies"

# Secret name in GitHub = value from .env (the prod pipeline reads the generic names).
: "${TF_VAR_cloudflare_account_id:?}" "${CLOUD_S3_ACCESS_KEY:?}" "${CLOUD_S3_SECRET_KEY:?}"
: "${SUPABASE_DB_HOST:?}" "${SUPABASE_DB_USER:?}" "${PROD_ICEBERG_CATALOG_DB_PASSWORD:?}"
: "${REST_COUNTRIES_API_KEY:?}" "${TF_VAR_supabase_db_password:?}"
PROJECT_REF="${SUPABASE_DB_USER#*.}"
case "$PUBLISH_AS" in
    publisher)
        : "${PROD_PUBLISHER_DB_PASSWORD:?set PROD_PUBLISHER_DB_PASSWORD in .env (make prod-publisher-init)}"
        PUBLISHER_USER="wanderlake_publisher.$PROJECT_REF"
        PUBLISHER_PASSWORD="$PROD_PUBLISHER_DB_PASSWORD"
        ;;
    owner) # rollback: publish as the project owner again
        PUBLISHER_USER="$SUPABASE_DB_USER"
        PUBLISHER_PASSWORD="$TF_VAR_supabase_db_password"
        ;;
    *) echo "PUBLISH_AS must be publisher or owner, got: $PUBLISH_AS" >&2; exit 1 ;;
esac
declare -A SECRETS=(
    [S3_ENDPOINT]="https://${TF_VAR_cloudflare_account_id}.r2.cloudflarestorage.com"
    [S3_ACCESS_KEY]="$CLOUD_S3_ACCESS_KEY"
    [S3_SECRET_KEY]="$CLOUD_S3_SECRET_KEY"
    [ICEBERG_CATALOG_DB_HOST]="$SUPABASE_DB_HOST"
    [ICEBERG_CATALOG_DB_USER]="wanderlake_catalog.$PROJECT_REF"
    [ICEBERG_CATALOG_DB_PASSWORD]="$PROD_ICEBERG_CATALOG_DB_PASSWORD"
    [REST_COUNTRIES_API_KEY]="$REST_COUNTRIES_API_KEY"
    # Publisher (guard, ops.pipeline_runs, ingestion.publish): wanderlake_publisher, or the
    # owner with PUBLISH_AS=owner. The host is ICEBERG_CATALOG_DB_HOST (same pooler).
    [SUPABASE_DB_USER]="$PUBLISHER_USER"
    [SUPABASE_DB_PASSWORD]="$PUBLISHER_PASSWORD"
    # Owner: only the workflow's migrate step reads these (DDL in supabase/migrations).
    [SUPABASE_OWNER_DB_USER]="$SUPABASE_DB_USER"
    [SUPABASE_OWNER_DB_PASSWORD]="$TF_VAR_supabase_db_password"
)

echo "== environment $ENVIRONMENT (deployment branches: $BRANCHES)"
gh api --method PUT "repos/$REPO/environments/$ENVIRONMENT" --silent --input - <<'JSON'
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON

# Branch policies: add main, then drop any other branch policy.
existing="$(gh api "$POLICIES" --jq '.branch_policies[] | "\(.id) \(.name)"')"
for branch in $BRANCHES; do
    if ! grep -qx "[0-9]* $branch" <<<"$existing"; then
        gh api --method POST "$POLICIES" -f name="$branch" -f type=branch --silent
    fi
done
wanted=" $BRANCHES "
while read -r policy_id policy_name; do
    if [[ -n "$policy_id" && "$wanted" != *" $policy_name "* ]]; then
        gh api --method DELETE "$POLICIES/$policy_id" --silent
    fi
done <<<"$existing"

for name in "${!SECRETS[@]}"; do
    printf '%s' "${SECRETS[$name]}" | gh secret set "$name" --env "$ENVIRONMENT" --repo "$REPO"
done

echo "== publisher login: $PUBLISH_AS"
echo "== secrets in $ENVIRONMENT (names and dates only)"
gh secret list --env "$ENVIRONMENT" --repo "$REPO"
gh api "$POLICIES" --jq '"allowed branches: " + ([.branch_policies[].name] | join(", "))'
