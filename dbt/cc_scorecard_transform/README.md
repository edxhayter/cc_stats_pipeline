# cc_scorecard_transform

This dbt project parses the raw scorecard lines in
`CRICKET_SCORECARDS_RAW.SCORECARD_LINES` into a star schema. It also
builds the semantic view `sv_cricket_scorecards`, which the Cortex Agent
uses through Cortex Analyst.

## Where it runs

- The project runs in Snowflake as the `CC_SCORECARD_TRANSFORM` `DBT
  PROJECT` object (dbt Projects on Snowflake, dbt Core 1.12.3).
- `scripts/dbt-deploy/deploy.sh` adds a new version of the object. The
  `dbt-deploy.yml` workflow runs this script after a merge to `main` that
  changes the project. You can also run the script by hand.
- After each load, the dbt task `CRICKET_SCORECARDS_DBT_BUILD_TASK` runs
  `build --target prod` on the latest version. The task is in
  `terraform/envs/prod/dbt_task.tf`.
- Snowflake runs `dbt deps` through the external access integration
  `CC_STATS_DBT_DEPS`. The packages are `dbt_utils` and
  `dbt_semantic_view`.

## Layers

| Folder | Materialization | Contents |
|---|---|---|
| `models/staging/` | view | Source definition, one row for each raw line, block segmentation (gaps-and-islands), row classification |
| `models/intermediate/` | view | Batting, bowling, fall-of-wickets and fielding rows, innings totals, partnerships, match header and result, Match Factor |
| `models/marts/` | table | `dim_*` and `fact_*` tables for the agent and for BI |
| `models/maintenance/` | view | `player_name_clashes_todo` and `player_attributes_todo`: the rows that the seeds do not have |
| `seeds/` | seed | `player_name_overrides` (season-scoped name splits, April to March) and `player_attributes` (real-world bowling type, batting hand, England qualification) |
| `models/semantic/` | semantic view | `sv_cricket_scorecards`, built with the `dbt_semantic_view` package |

Warn-level tests report the seed backlog on each build. Singular tests are
in `tests/`.

## Local development

1. Make your own `profiles.yml` with a profile named
   `cc_scorecard_transform`. Git ignores this file.
2. Run `dbt deps`.
3. For checks, use the read-only commands: `dbt parse`, `dbt compile` and
   `dbt show`.

CAUTION: Run `dbt build`, `dbt run` and `dbt seed` only as a deliberate
action. The dev target writes to the live schema, the same schema that the
agent reads.

The PR checks run `dbt parse` only. The models and tests run in Snowflake
after the merge.

## Related documents

- Seed maintenance: [Keeping reference data up to date](../../README.md#keeping-reference-data-up-to-date)
- Design and conventions: [docs/dbt-modeling-plan.md](../../docs/dbt-modeling-plan.md)
- Deployment and CI: [docs/cicd.md](../../docs/cicd.md)
