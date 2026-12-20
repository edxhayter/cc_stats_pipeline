#!/usr/bin/env bash
# Deploy dbt/cc_scorecard_transform as a new version of its DBT PROJECT
# object (dbt Projects on Snowflake). The dbt-deploy workflow runs this when
# a merge to main changes the dbt project. For a manual deployment, use the
# same script. The dbt task (terraform/envs/prod/dbt_task.tf) builds the
# latest version after each load.
#
# Uploads a clean copy of the project: a local profiles.yml (key paths, a
# passphrase), target/, logs/ and installed packages stay behind, and
# .github/scripts/write-dbt-profiles.sh writes a secret-free profile into
# the copy. Snowflake runs dbt deps itself, through the external access
# integration in terraform/envs/prod/ci.tf.
#
# Usage:
#   SNOWFLAKE_DATABASE=<db> SNOWFLAKE_ROLE=<role> SNOWFLAKE_WAREHOUSE=<wh> \
#     scripts/dbt-deploy/deploy.sh [-- SNOW_FLAGS...]
#
#   Local:  ... scripts/dbt-deploy/deploy.sh -- -c <connection>
#   CI:     scripts/dbt-deploy/deploy.sh -- -x
#
# Optional:
#   SNOWFLAKE_SCHEMA   dbt's schema, where the project object lives
#                      (default CRICKET_SCORECARDS)
#   DBT_PROJECT_NAME   default CC_SCORECARD_TRANSFORM (Terraform's
#                      snowflake_dbt_project_name)
#   DBT_EAI            default CC_STATS_DBT_DEPS (ci.tf)
#   DBT_VERSION        dbt Core version on Snowflake (default 1.12.3)
#   DRY_RUN=1          build the upload and print the command, don't deploy
set -euo pipefail

snow_flags=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --) shift; snow_flags=("$@"); break ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

: "${SNOWFLAKE_DATABASE:?set SNOWFLAKE_DATABASE}"
: "${SNOWFLAKE_ROLE:?set SNOWFLAKE_ROLE (the role that owns the dbt task)}"
: "${SNOWFLAKE_WAREHOUSE:?set SNOWFLAKE_WAREHOUSE}"
export SNOWFLAKE_SCHEMA="${SNOWFLAKE_SCHEMA:-CRICKET_SCORECARDS}"
project_name="${DBT_PROJECT_NAME:-CC_SCORECARD_TRANSFORM}"
eai="${DBT_EAI:-CC_STATS_DBT_DEPS}"
dbt_version="${DBT_VERSION:-1.12.3}"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
build="$work/dbt/cc_scorecard_transform"
mkdir -p "$build"

rsync -a \
  --exclude profiles.yml --exclude dbt_projects_profiles.yml --exclude .user.yml \
  --exclude target/ --exclude logs/ \
  --exclude dbt_packages/ --exclude dbt_internal_packages/ \
  --exclude venv/ --exclude .venv/ \
  "$repo/dbt/cc_scorecard_transform/" "$build/"

# write-dbt-profiles.sh writes to dbt/cc_scorecard_transform/ under the
# current directory.
(cd "$work" && "$repo/.github/scripts/write-dbt-profiles.sh")

sha="$(git -C "$repo" rev-parse HEAD)"
if ! git -C "$repo" diff --quiet HEAD -- dbt/cc_scorecard_transform; then
  echo "Warning: dbt/cc_scorecard_transform has uncommitted changes; deploying them anyway." >&2
fi

cmd=(snow dbt deploy "$project_name"
  --source "$build"
  --profiles-dir "$build"
  --default-target prod
  --dbt-version "$dbt_version"
  --external-access-integration "$eai"
  --git-commit "$sha"
  --database "$SNOWFLAKE_DATABASE" --schema "$SNOWFLAKE_SCHEMA"
  --role "$SNOWFLAKE_ROLE" --warehouse "$SNOWFLAKE_WAREHOUSE")
# In GitHub Actions the CLI detects the branch and repository itself.
[[ -z "${GITHUB_ACTIONS:-}" ]] && cmd+=(--git-branch "$(git -C "$repo" rev-parse --abbrev-ref HEAD)")
cmd+=(${snow_flags[@]+"${snow_flags[@]}"})

if [[ "${DRY_RUN:-}" == 1 ]]; then
  echo "[dry run] files to upload:"
  (cd "$build" && find . -type f -not -path './models/*' -not -path './tests/*' -not -path './seeds/*' -not -path './macros/*' | sort | sed 's/^/  /')
  echo "  (+ $(cd "$build" && find models tests seeds macros -type f 2>/dev/null | wc -l | tr -d ' ') files under models/, tests/, seeds/, macros/)"
  echo "[dry run] ${cmd[*]}"
  exit 0
fi

"${cmd[@]}"
echo "Deployed ${SNOWFLAKE_DATABASE}.${SNOWFLAKE_SCHEMA}.${project_name} at ${sha:0:7}."
