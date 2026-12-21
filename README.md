# Cricket Scorecard Data Pipeline

This pipeline loads raw `.txt` cricket scorecards from a local landing
folder into Snowflake. dbt parses them into a star schema. A Snowflake
Semantic View gives the star schema to a Cortex Agent. You can chat with the
agent in Snowsight and in CoWork.

- Terraform manages the infrastructure.
- dbt does the transformation.
- Snowflake's native agent evaluations measure the agent.

## Architecture

![Pipeline architecture](docs/diagrams/pipeline-architecture-aws.drawio.png)

The data flow has these steps:

1. A local `launchd` job syncs the scorecard files to an encrypted S3
   bucket.
2. A Snowflake storage integration and external stage read the bucket.
3. The load task `SCORECARD_LINES_LOAD_TASK` runs `COPY INTO`
   `CRICKET_SCORECARDS_RAW.SCORECARD_LINES` each day at 03:00 UTC.
4. After the load task, the dbt task `CRICKET_SCORECARDS_DBT_BUILD_TASK`
   runs `dbt build`. dbt parses the raw text with SQL into staging,
   intermediate and mart models.
5. The marts feed a Snowflake Semantic View.
6. The semantic view is the Cortex Analyst tool of the
   `CRICKET_SCORECARDS_ANALYST` agent.

dbt runs in Snowflake as the `CC_SCORECARD_TRANSFORM` `DBT PROJECT` object
(dbt Projects on Snowflake, dbt Core 1.12.3). A full build takes about 100
seconds. The project does not use an external orchestrator, for example
Airflow or Step Functions. Refer to [Decisions](#decisions).

## Cortex Agent

`CRICKET_SCORECARDS_ANALYST` answers questions about the simulated
seasons (2026 onwards). Terraform defines all parts of the agent (`terraform/envs/prod/`):

- **Spec:** `agent_spec.yaml.tftpl` holds the response and orchestration
  instructions, the sample questions, the tools and the skills.
  `cortex_agent.tf` pins the orchestration model to `claude-sonnet-5-5`.
- **Tools:**
  - Cortex Analyst over `SV_CRICKET_SCORECARDS`, for simulated-season
    figures.
  - Web search, only for real-world background and for history from
    before the simulation. Simulated figures take priority. The agent
    labels the real-world record as a separate item.
  - Code execution, for the newspaper page (offered after the article) and
    for a visual that the user asks for.
- **Skills:** `agent_skills/<name>/SKILL.md`. Terraform uploads them to the
  `AGENT_SKILLS` stage on apply. The skills are:
  - `player-profile`
  - `match-report`
  - `selector` (includes county players for an international side)
  - `match-journalism` (broadsheet articles and columns in Markdown, with
    an offer to lay them out as a newspaper page)
  - `dashboard` (HTML dashboards, only on request)
- **Match Factor:** performance relative to the match average (1.0 =
  average). The default is a figure pooled across matches. The agent gives
  a single-match figure only for a question about one match, with the
  label "in this match". Newspaper copy uses traditional figures. Refer to
  [docs/dbt-modeling-plan.md](docs/dbt-modeling-plan.md#advanced-metrics-match-factor).

Terraform updates the live version of the agent. Snowsight and CoWork
serve the live version while no other version is committed.

CAUTION: Do not select **Publish** for the agent in Snowsight. Publish
commits a version. Users then get that frozen copy and do not get the
changes from later applies.

To list the agent in CoWork, the owner of
`SNOWFLAKE_INTELLIGENCE_OBJECT_DEFAULT` runs `ALTER SNOWFLAKE INTELLIGENCE
... ADD AGENT` one time. Without this step, open the agent from Snowsight:
**AI & ML**, then **Agents**.

### Evals

[evals/cortex_agent/](evals/cortex_agent/README.md) scores the live agent
with `EXECUTE_AI_EVALUATION`. The 33 cases test behaviour: out-of-scope
questions, semantics, name resolution, simulated data against web data,
skills and dashboards. A small set of cases checks fixed facts that new
data cannot change.

After an apply, you can start a run with this command:

```sh
SNOWFLAKE_DATABASE=<db> evals/cortex_agent/run_eval.sh --label <what> --wait -- -c <connection>
```

You can also start the manual **Agent evals** workflow in GitHub Actions.
Do two or three runs and record the before and after scores in the PR.
The next step is a UAT environment, where the evals run before a change
gets to prod.

## CI/CD

![CI/CD flow](docs/diagrams/cicd-flow-aws.drawio.png)

Four GitHub Actions workflows check and deploy the project. A merge to
`main` starts the dbt deployment. You start the Terraform apply and the
agent evaluations by hand.

| Trigger | Result |
|---|---|
| Each pull request (PR) | `pr-checks.yml` runs `terraform fmt`, `validate` and `plan`. The job summary shows the plan counts. The job log holds the full plan. The workflow also runs `dbt parse`. |
| Merge to `main`, if the dbt project changed (or a manual start) | `dbt-deploy.yml` runs `scripts/dbt-deploy/deploy.sh`. The script adds a new version to the `DBT PROJECT` object. Then the workflow runs `snow dbt execute ... build`. After that, the dbt task builds this version after each load. |
| Manual start only | `terraform-apply.yml` runs `terraform apply`. The `prod` GitHub environment gates it. The infrastructure does not change often, so an apply must be a deliberate action. Read the plan in the PR first. |
| Manual start only | `agent-evals.yml` starts the agent evaluations. Each run uses Snowflake credits. |

CI logs in to AWS with GitHub OIDC. CI logs in to Snowflake as the
maintainer's own user, with a key pair. The project cannot create a
service user. The repository is public, so values that identify the
account are GitHub secrets. Generic values are GitHub variables.

For the setup, the identities, and the GitHub variables and secrets, refer
to [docs/cicd.md](docs/cicd.md).

## Decisions

| Area | Decision | Reason |
|---|---|---|
| Local → S3 push | `launchd` agent with `WatchPaths` (no fixed interval) | The job starts when a new scorecard file lands. There is no polling delay. |
| AWS auth (uploader) | IAM user and scoped policy in Terraform. You make the access key outside Terraform (`aws iam create-access-key`) and keep it in a gitignored local `.env`. | The secret stays out of the Terraform state. Rotation is a manual task: delete and make the key again, then update `.env`. |
| Object encryption | The upload script sends `--sse aws:kms` with no key ID | The bucket's default-encryption CMK is the single source of truth for the key. If you rotate the key, the script stays correct. |
| Terraform state locking | S3 native (`use_lockfile=true`), no DynamoDB | GA since Terraform 1.11. One less resource and a smaller IAM surface. |
| Snowflake database | Terraform references an existing database through a variable (see `terraform.tfvars`, gitignored). Terraform creates only the new `CRICKET_SCORECARDS_RAW` schema. | Terraform does not own a shared database that it has no reason to manage. Tracked code does not contain an account-specific name. |
| Ingestion trigger | A Snowflake Task runs `COPY INTO` each day (no Snowpipe) | The scorecards arrive in batches. No SQS or event infrastructure is necessary. |
| Warehouse | Terraform references an existing warehouse | The warehouse was already provisioned. |
| Raw file parsing | SQL in dbt (gaps-and-islands and regex), no Python or Snowpark | A prototype passed validation against a real sample file. |
| dbt hosting | **dbt Projects on Snowflake** (native). A task runs `EXECUTE DBT PROJECT` after the load task. | No Fargate, ECR or container infrastructure. |
| Mart materialisation | Marts are tables. Staging and intermediate models are views. | The agent queries the marts many times. With marts as views, a full build took about 17 minutes. With marts as tables, it takes about 100 seconds. |
| Semantic layer | Snowflake Semantic Views through the `dbt_semantic_view` package, with verified queries | Free and native. Cortex Analyst reads this object. |
| Match Factor | Per-match blend for single games. Pooled over matches for periods. | A zero-runs spell gets a reward and not a NULL. Pooling stops one freak match from dominating a season. |
| Agent deployment | Terraform updates the live agent. No committed versions. | Git is the history. Versions add value only when a UAT environment gates promotion. |
| Agent model | Pinned to Sonnet 5.5, not `auto` | Orchestration only plans tool calls and writes the answer. Sonnet is about ⅓ faster than `auto` (Opus), with no real drop in eval scores. |
| Agent skills | Defined in Terraform with the agent | The skills are part of the agent, so they deploy with the agent and not with the evals. |
| Agent evals | Behaviour-focused cases against live data, plus a small fixed-fact subset | No frozen data clone or twin agent to maintain. The dbt tests own data correctness. |
| Orchestration | None. Snowflake Task `AFTER` dependencies only. | Two dependent steps in one system do not justify Airflow or Step Functions. MWAA runs 24/7 at any load (about $358/month base). |
| CI/CD | The Snowflake CLI deploys dbt on merge. You start the Terraform apply and the agent evaluations by hand. | Most PRs change dbt. The infrastructure does not change often. A dbt deployment through Terraform needs a custom file upload, locks the state at each change, and deletes the project history on replacement. An apply must be a deliberate action. Each evaluation run uses credits. |

## Terraform resources

**AWS: implemented**
- `aws_s3_bucket` (+ versioning, public access block)
- `aws_kms_key` / `aws_kms_alias` (customer-managed key)
- `aws_s3_bucket_server_side_encryption_configuration` (default SSE-KMS)
- `aws_s3_bucket_policy` (deny non-TLS / non-KMS)
- `aws_iam_user` + scoped policy (uploader). Terraform does not manage the access key. Refer to [Decisions](#decisions).
- `aws_iam_role` that the Snowflake storage integration trusts (two-pass apply, see `terraform/modules/snowflake-ingest/main.tf`)
- Backend: S3 with `use_lockfile = true`

**Snowflake: implemented**
- `snowflake_schema` (`CRICKET_SCORECARDS_RAW`) in an existing database (referenced by variable, not hardcoded)
- `snowflake_storage_integration` + `snowflake_stage`
- `snowflake_file_format` (`FIELD_DELIMITER = 'NONE'`: the whole line is one column)
- `snowflake_table` for `CRICKET_SCORECARDS_RAW.SCORECARD_LINES`
- `snowflake_task` (load task: `COPY INTO` each day; a variable sets `started`)
- `snowflake_task` (dbt task in `dbt_task.tf`: `EXECUTE DBT PROJECT ... ARGS = 'build --target prod'`, `AFTER` the load task)
- `snowflake_cortex_agent` (`CRICKET_SCORECARDS_ANALYST`)
- `snowflake_stage` + `snowflake_execute` for the agent's skills
- `snowflake_stage` + `snowflake_file_format` for the eval config
- `check` that web search is enabled on the account
- `snowflake_network_rule` + `snowflake_external_access_integration` `CC_STATS_DBT_DEPS` (`ci.tf`): Snowflake uses them to run `dbt deps`

**AWS: CI/CD (`ci.tf`)**
- GitHub OIDC provider
- `gha-cc-stats-terraform-plan` role (PR plans) and `gha-cc-stats-terraform-apply` role (`prod` environment only)

**Snowflake: planned, not yet built**
- `snowflake_role` + grants (separate loader, dbt and agent users)
- Migrate the deprecated `snowflake_file_format`, `snowflake_stage` and `snowflake_storage_integration` to their replacement resources

## dbt project

- **Sources:** `CRICKET_SCORECARDS_RAW.SCORECARD_LINES`
- **Staging (views):** `stg_scorecard_lines`, `stg_blocks` (gaps-and-islands block segmentation), `stg_row_classification` (row-type detection)
- **Intermediate (views):** batting, bowling, fall-of-wickets and fielding rows; innings totals; partnerships; match header and result; batting and bowling Match Factor
- **Seeds:** `player_name_overrides` (splits printed names that two players share, one season at a time) and `player_attributes` (real-world bowling type, batting hand and England qualification)
- **Marts (tables):** `dim_player`, `dim_team`, `dim_match`, `fact_batting`, `fact_bowling`, `fact_fielding`, `fact_fow`, `fact_partnership`, `fact_player_match_summary`, `fact_team_match_summary`, `fact_player_format_profile` (the role of each player per format and season)
- **Maintenance (views):** `player_name_clashes_todo`, `player_attributes_todo`. These views list the rows that the seeds do not have.
- **Semantic layer:** `sv_cricket_scorecards`. It holds the full star schema, season and period metrics (including pooled Match Factor) and verified queries for the most frequent questions.

Design and conventions: [docs/dbt-modeling-plan.md](docs/dbt-modeling-plan.md).
Local development: [dbt/cc_scorecard_transform/README.md](dbt/cc_scorecard_transform/README.md).

### Deploying to Snowflake

The project runs in Snowflake as the `CC_SCORECARD_TRANSFORM` `DBT PROJECT`
object. After each load, the dbt task (`terraform/envs/prod/dbt_task.tf`)
runs `dbt build --target prod` on the latest version.

The `dbt-deploy.yml` workflow adds a new version when a merge changes the
dbt project. To deploy by hand, run this command:

```sh
SNOWFLAKE_DATABASE=<db> SNOWFLAKE_ROLE=<role> SNOWFLAKE_WAREHOUSE=<wh> \
  scripts/dbt-deploy/deploy.sh -- -c <connection>
```

The script uploads a clean copy of the project with a generated profile.
The profile does not contain secrets. Your local `profiles.yml` stays on
your computer. To see the files that the script uploads, set `DRY_RUN=1`.

To load and build at once, run the load task. The dbt task runs after it:

```sql
EXECUTE TASK <db>.CRICKET_SCORECARDS_RAW.SCORECARD_LINES_LOAD_TASK;
```

### Keeping reference data up to date

The two seeds hold facts that the scorecards do not contain, so a person
must maintain them. Warn-level tests report each backlog on each `dbt
build`. The maintenance views list the rows to add.

**After each load**, if the build gives a warning, run these commands:

```sh
cd dbt/cc_scorecard_transform
dbt show -s player_name_clashes_todo --limit 100
dbt show -s player_attributes_todo --limit 200
```

- **`player_name_clashes_todo`, `NEW_CLASH`:** the data shows that this
  name belongs to two players. Add one row for each player to
  `seeds/player_name_overrides.csv` for the current season. Split the
  players by team. For a pair in one side, split them by batting position
  and set `role`, so that bowling and stumpings go to the correct player.
- **`player_attributes_todo`:** players this season with no attributes
  row. The view sorts them by use (most first) and gives the columns in
  the seed's order.
  1. Fill in `bowling_type`, `bowling_arm`, `batting_hand`,
     `england_qualified`, `source` and `checked_on`.
  2. Paste the rows into `seeds/player_attributes.csv`.

  Cricket Captain generates the youth players, so the web does not know
  them. Take their details from the game (`source` = "Cricket Captain").
  The test warns only about regular players (3 or more matches). Fill in
  the other players when you have time.

**At the start of each season** (April), each shared name shows as
`UNRESOLVED`. Use the new season's evidence to add rows for the new season
(`valid_from` 1 April, `valid_to` 31 March). If the evidence shows the same
player, use last season's label again.

Then run `dbt build`. The build loads the seeds, and the warnings clear.

## Open items

- UAT environment for the agent, with evals gating promotion to prod
- Visual requests: Sonnet sometimes answers with the built-in chart of Cortex Analyst and does not use the dashboard skill
- Batting Match Factor: decide whether to blend it like bowling (see the modeling doc)
- Roles and grants, including who can use the agent in CoWork

## Build order

1. ~~AWS module (S3 + KMS + IAM), with a check of the local sync from end to end~~ ✅
2. ~~Snowflake ingestion module (storage integration, stage, file format, raw table, load task)~~ ✅
3. ~~dbt staging and intermediate models~~ ✅
4. ~~dbt marts~~ ✅
5. ~~Semantic view + Cortex Agent, with evals~~ ✅
6. ~~dbt task, chained `AFTER` the load task~~ ✅
7. ~~CI/CD pipelines (PR checks, dbt deployment on merge, manual apply and evaluations). Refer to [docs/cicd.md](docs/cicd.md).~~ ✅
8. UAT environment for the agent
9. BI tool connection
