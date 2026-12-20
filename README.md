# Cricket Scorecard Data Pipeline

Ingests raw `.txt` cricket scorecards from a local landing folder into
Snowflake, parses them into a structured star schema, and serves them
through a Snowflake Semantic View to a Cortex Agent you can chat with in
Snowsight (and CoWork). Infra is managed with Terraform; transformation with
dbt; the agent is evaluated with Snowflake's native agent evaluations.

## Architecture

![Pipeline architecture](docs/diagrams/pipeline-architecture-aws.drawio.png)

**Flow:** a local `launchd` job syncs scorecard files to an encrypted S3
bucket → a Snowflake storage integration/external stage reads from that
bucket → a scheduled Snowflake Task runs `COPY INTO` a raw table → `dbt
build` parses the raw text with SQL into staging, intermediate and mart
models → the marts feed a Snowflake Semantic View → the semantic view is
the Cortex Analyst tool of the `CRICKET_SCORECARDS_ANALYST` agent.

dbt runs in Snowflake as a `DBT PROJECT` object. A Snowflake task runs
`dbt build` after each load. The project does not use an external
orchestrator, for example Airflow or Step Functions. Refer to
[Decisions](#decisions).

## Cortex Agent

`CRICKET_SCORECARDS_ANALYST` answers questions about the 2026 simulated
season. Everything about it is in Terraform (`terraform/envs/prod/`):

- **Spec** — `agent_spec.yaml.tftpl`: response and orchestration
  instructions, sample questions, tools and skills. The orchestration model
  is pinned to `claude-sonnet-5-5` in `cortex_agent.tf`.
- **Tools** — Cortex Analyst over `SV_CRICKET_SCORECARDS` for every
  simulated-season figure; web search only for real-world background and
  history from before the simulation (simulated figures win, and the
  real-world record is signposted separately); code execution for the
  newspaper page (offered after the article) and when a visual is asked
  for.
- **Skills** — `agent_skills/<name>/SKILL.md`, uploaded to the
  `AGENT_SKILLS` stage on apply: `player-profile`, `match-report`,
  `selector` (county players included for an international side),
  `match-journalism` (broadsheet articles and columns in Markdown, with an
  offer to lay them out as a newspaper page) and `dashboard` (HTML dashboards, only on request).
- **Match Factor** — performance relative to the match average (1.0 =
  average). Pooled across matches by default; a single-match figure only
  for a question about one match, labelled "in this match". Newspaper
  copy uses traditional figures instead. See
  [docs/dbt-modeling-plan.md](docs/dbt-modeling-plan.md#advanced-metrics-match-factor).

Terraform updates the agent's live version directly, which is what
Snowsight and CoWork serve while no other version is committed. So don't
**Publish** it in Snowsight: that commits a version, and users would get
that frozen copy instead of later applies. To list it in CoWork, the owner
of `SNOWFLAKE_INTELLIGENCE_OBJECT_DEFAULT` runs `ALTER SNOWFLAKE
INTELLIGENCE ... ADD AGENT` once; otherwise open it from Snowsight → AI & ML
→ Agents.

### Evals

[evals/cortex_agent/](evals/cortex_agent/README.md) scores the live agent
with `EXECUTE_AI_EVALUATION`: 33 cases on behaviour (out-of-scope
questions, semantics, name resolution, simulated data vs web, skills,
dashboards) plus a few fixed facts that new data can't change. After an
apply:

```sh
SNOWFLAKE_DATABASE=<db> evals/cortex_agent/run_eval.sh --label <what> --wait -- -c <connection>
```

Run it two or three times and record before/after scores in the PR. A UAT
environment, where evals run before a change reaches prod, is the intended
next step.

## CI/CD

![CI/CD flow](docs/diagrams/cicd-flow-aws.drawio.png)

The CI/CD workflows are in draft (PR #4). Until the merge of PR #4, all
deployments are manual.

| When | What occurs |
|---|---|
| Each pull request (PR) | `terraform plan` runs. The plan shows in the job summary. `dbt parse` runs. |
| Merge to `main`, if the dbt project changed | `scripts/dbt-deploy/deploy.sh` adds a new version to the `DBT PROJECT` object and builds it. After that, the dbt task builds this version after each load. |
| Manual start only | `terraform apply`. The infrastructure changes rarely, so an apply must be a deliberate action. Read the plan in the PR first. |
| Manual start only | The agent evaluations. Each run uses Snowflake credits. |

CI logs in to Snowflake as the maintainer's own user, with a key pair. The
project cannot create a service user.

For the setup, the identities, and the GitHub variables and secrets, refer
to [docs/cicd.md](docs/cicd.md).

## Decisions

| Area | Decision | Why |
|---|---|---|
| Local → S3 push | `launchd` agent with `WatchPaths` (not a fixed interval) | Fires immediately when a new scorecard file lands, no polling delay |
| AWS auth (uploader) | IAM user + scoped policy in Terraform; access key created out-of-band (`aws iam create-access-key`), stored in a gitignored local `.env` | Keeps the secret out of Terraform state entirely; rotation is manual (delete/recreate the key, update `.env`) |
| Object encryption | Upload script sends `--sse aws:kms` but never a specific key ID | The bucket's own default-encryption CMK is the single source of truth for which key is used — the script can't drift out of sync if the key is ever rotated |
| Terraform state locking | S3 native (`use_lockfile=true`), no DynamoDB | GA since Terraform 1.11 — one less resource, smaller IAM surface |
| Snowflake database | Existing database referenced by variable (see `terraform.tfvars`, gitignored); only a new `CRICKET_SCORECARDS_RAW` schema is created | Avoids Terraform owning a shared database it has no reason to manage, and avoids hardcoding an account-specific name in tracked code |
| Ingestion trigger | Scheduled `COPY INTO` via Snowflake Task (not Snowpipe), daily | Matches batch framing (scorecards arrive in batches, not continuously); no SQS/event infra |
| Warehouse | Existing warehouse referenced, not created | Already provisioned |
| Raw file parsing | Pure SQL in dbt (gaps-and-islands + regex), not Python/Snowpark | Prototyped and validated against a real sample file |
| dbt hosting | **dbt Projects on Snowflake** (native). A task runs `EXECUTE DBT PROJECT` after the load task. | No Fargate, ECR or container infrastructure |
| Mart materialisation | Marts as tables; staging and intermediate as views | Marts are queried repeatedly by the agent; views made a full build take ~17 minutes vs ~1 |
| Semantic layer | Snowflake Semantic Views via `dbt_semantic_view` package, with verified queries | Free, native, what Cortex Analyst actually reads |
| Match Factor | Per-match blend for single games; pooled over matches for periods | A zero-runs spell is rewarded rather than NULLed; pooling stops one freak match dominating a season |
| Agent deployment | Terraform updates the live agent; no committed versions | Git is the history; versions only add value once a UAT environment gates promotion |
| Agent model | Pinned to Sonnet 5.5 rather than `auto` | Orchestration only plans tool calls and writes the answer; ~⅓ faster than auto (Opus) with no real drop in eval scores |
| Agent skills | Defined in Terraform alongside the agent | They're part of the agent, so they deploy with it, not with the evals |
| Agent evals | Behaviour-focused cases against live data, plus a small fixed-fact subset | No frozen data clone or twin agent to maintain; data correctness belongs to dbt tests |
| Orchestration | None — Snowflake Task `AFTER` dependencies only | Two dependent steps in one system don't justify Airflow/Step Functions; MWAA runs ~24/7 regardless of load (~$358/mo base) |
| CI/CD | The Snowflake CLI deploys dbt on merge. Terraform apply and the agent evaluations start manually. | dbt changes in most PRs. The infrastructure changes rarely. A dbt deployment through Terraform needs a custom file upload, locks the state at each change, and deletes the project history on replacement. An apply must be a deliberate action. Each evaluation run uses credits. |

## Terraform resources

**AWS — implemented**
- `aws_s3_bucket` (+ versioning, public access block)
- `aws_kms_key` / `aws_kms_alias` (customer-managed key)
- `aws_s3_bucket_server_side_encryption_configuration` (default SSE-KMS)
- `aws_s3_bucket_policy` (deny non-TLS / non-KMS)
- `aws_iam_user` + scoped policy (uploader) — access key deliberately *not* managed here, see [Decisions](#decisions)
- `aws_iam_role` trusted by the Snowflake storage integration (two-pass apply — see `terraform/modules/snowflake-ingest/main.tf`)
- Backend: S3 with `use_lockfile = true`

**Snowflake — implemented**
- `snowflake_schema` (`CRICKET_SCORECARDS_RAW`) inside an existing database (referenced by variable, not hardcoded)
- `snowflake_storage_integration` + `snowflake_stage`
- `snowflake_file_format` (`FIELD_DELIMITER = 'NONE'` — whole line as one column)
- `snowflake_table` for `CRICKET_SCORECARDS_RAW.SCORECARD_LINES`
- `snowflake_task` (load task — daily `COPY INTO`; `started` set by variable)
- `snowflake_task` (dbt task — `EXECUTE DBT PROJECT ... ARGS = 'build'`, `AFTER` the load task)
- `snowflake_cortex_agent` (`CRICKET_SCORECARDS_ANALYST`)
- `snowflake_stage` + `snowflake_execute` for the agent's skills
- `snowflake_stage` + `snowflake_file_format` for the eval config
- `check` that web search is enabled on the account
- `snowflake_network_rule` + `snowflake_external_access_integration` (`ci.tf`): Snowflake uses them to run `dbt deps`

**AWS — CI/CD (`ci.tf`)**
- GitHub OIDC provider
- `gha-cc-stats-terraform-plan` role (PR plans) and `gha-cc-stats-terraform-apply` role (`prod` environment only)

**Snowflake — planned, not yet built**
- `snowflake_role` + grants (loader / dbt / agent users, separated)
- Migrate deprecated `snowflake_file_format`, `snowflake_stage` and `snowflake_storage_integration` to their replacement resources

## dbt project

- **Sources:** `CRICKET_SCORECARDS_RAW.SCORECARD_LINES`
- **Staging (views):** `stg_scorecard_lines`, `stg_blocks` (gaps-and-islands block segmentation), `stg_row_classification` (row-type detection)
- **Intermediate (views):** batting, bowling, fall-of-wickets and fielding rows; innings totals; partnerships; match header and result; batting and bowling Match Factor
- **Seeds:** `player_name_overrides` (splits printed names shared by two players, one season at a time) and `player_attributes` (real-world bowling type, batting hand and England qualification)
- **Marts (tables):** `dim_player`, `dim_team`, `dim_match`, `fact_batting`, `fact_bowling`, `fact_fielding`, `fact_fow`, `fact_partnership`, `fact_player_match_summary`, `fact_team_match_summary`, `fact_player_format_profile` (each player's role per format and season)
- **Maintenance (views):** `player_name_clashes_todo`, `player_attributes_todo` — what the seeds are missing
- **Semantic layer:** `sv_cricket_scorecards` — the full star schema, season and period metrics (including pooled Match Factor) and verified queries for the questions expected most

Design and conventions: [docs/dbt-modeling-plan.md](docs/dbt-modeling-plan.md).

### Deploying to Snowflake

The project runs in Snowflake as the `CC_SCORECARD_TRANSFORM` `DBT PROJECT`
object. The dbt task (`terraform/envs/prod/dbt_task.tf`) runs `dbt build`
on the latest version after each load.

The `dbt-deploy.yml` workflow adds a new version when a merge changes the
dbt project. To deploy manually, run this command:

```sh
SNOWFLAKE_DATABASE=<db> SNOWFLAKE_ROLE=<role> SNOWFLAKE_WAREHOUSE=<wh> \
  scripts/dbt-deploy/deploy.sh -- -c <connection>
```

The script uploads a clean copy of the project with a generated profile.
The profile does not contain secrets. Your local `profiles.yml` stays on
your computer. To see the files that the script uploads, set `DRY_RUN=1`.

To load and build immediately, run the load task. The dbt task runs after
it:

```sql
EXECUTE TASK <db>.CRICKET_SCORECARDS_RAW.SCORECARD_LINES_LOAD_TASK;
```

### Keeping reference data up to date

The two seeds hold what the scorecards can't tell us, so they need a person.
Warn-level tests report each backlog on every `dbt build`; the maintenance
views list exactly what to add.

**After each load**, if the build warns:

```sh
cd dbt/cc_scorecard_transform
dbt show -s player_name_clashes_todo --limit 100
dbt show -s player_attributes_todo --limit 200
```

- **`player_name_clashes_todo`, `NEW_CLASH`:** a name the data shows is two
  players. Add a row per player to `seeds/player_name_overrides.csv` for
  the current season — split by team, or by batting position for a pair in
  one side (with `role` set so bowling and stumpings go to the right one).
- **`player_attributes_todo`:** players this season with no attributes
  row, most-used first, already in the seed's column order. Fill in
  `bowling_type`, `bowling_arm`, `batting_hand`, `england_qualified`,
  `source` and `checked_on`, and paste the rows into
  `seeds/player_attributes.csv`. Youth players are generated by Cricket
  Captain, so take their details from the game (`source` = "Cricket
  Captain"); the web won't know them. The test only nags about regulars
  (3+ matches); fill the rest when convenient.

**At the start of each season** (April): every shared name shows up as
`UNRESOLVED`. Add rows for the new season (`valid_from` 1 April,
`valid_to` 31 March) from the new season's evidence, reusing last season's
label when it's clearly the same player.

Then `dbt build` (seeds load as part of it) and the warnings clear.

## Open items

- CI/CD: do the one-time setup in [docs/cicd.md](docs/cicd.md). The workflows cannot run before the setup.
- UAT environment for the agent, with evals gating promotion to prod
- Visual requests: Sonnet sometimes answers with Cortex Analyst's built-in chart instead of the dashboard skill
- Batting Match Factor: whether to blend like bowling (see the modeling doc)
- Roles and grants, including who can use the agent in CoWork

## Build order

1. ~~AWS module (S3 + KMS + IAM) — confirm local sync end to end~~ ✅
2. ~~Snowflake ingestion module (storage integration, stage, file format, raw table, load task)~~ ✅
3. ~~dbt staging and intermediate models~~ ✅
4. ~~dbt marts~~ ✅
5. ~~Semantic view + Cortex Agent, with evals~~ ✅
6. ~~dbt task, chained `AFTER` the load task~~ ✅
7. CI/CD pipelines (PR checks, dbt deployment on merge, manual apply and evaluations). Built. Refer to [docs/cicd.md](docs/cicd.md). The one-time setup is necessary.
8. UAT environment for the agent
9. BI tool connection
