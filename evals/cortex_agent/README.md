# Cortex Agent evals

These files evaluate `CRICKET_SCORECARDS_ANALYST` with Snowflake's native
[Cortex Agent evaluations](https://docs.snowflake.com/en/user-guide/snowflake-cortex/cortex-agents-evaluations)
(`EXECUTE_AI_EVALUATION`). The results show in Snowsight, on the
**Evaluations** tab of the agent. You can also read them with SQL.

| File | Contents |
|---|---|
| `eval_cases.sql` | Cases table + 33 cases with ground truth, then (re)creates dataset `CRICKET_AGENT_EVALSET` |
| `agent_evaluation_config.yaml` | The agent and version (`LIVE`), the dataset and the metrics |
| `run_eval.sh` | Starts a run: rebuilds the dataset if the cases changed, uploads the config, names the run from git, can wait for the result |
| `run_eval.sql` | Reads the status, per-case scores and errors of a run |
| `../../terraform/envs/prod/agent_evals.tf` | Stage + file format that hold the config |

## Scope of the evals

The agent answers from live data. The data grows when new scorecards
arrive. Thus, most cases test **behaviour** and do not test exact figures.
The cases follow Snowflake's guidance for data that changes. The ground
truth of a case gives the content that a correct response must contain.
It also gives the content that the response must not contain.

Other checks cover the figures:

- The dbt tests check that the marts calculate the correct numbers.
- The verified queries fix the answers of the semantic view to frequent
  questions.

The cases are in these categories:

- **out_of_scope (3):** toss, venue, ball-by-ball. The agent must say that
  the data does not have this information, and must not call a tool.
- **semantics (7):**
  - averages per dismissal and economy per over
  - totals across all the teams of a player
  - pooled Match Factor and minimum samples
  - figures split by batting position
- **name_resolution (2):** surname only. "Gubbins" (one match) and "Ali"
  (several matches; the agent must not assume the real-world M Ali).
- **sim_vs_web (2):** simulated-season figures come from the data and
  never from the web. "Career" questions default to the simulated season.
- **web_context (2):** real-world background and pre-simulation history
  through web search, with a label and kept separate.
- **skill (5):** player-profile, match-report, selector and
  match-journalism (`agent_skills/`), in text.
  - No skill case expects `code_execution`, so a dashboard that the user
    did not ask for lowers the tool selection score.
  - A second selector case, for England, checks that the agent considers
    county players.
  - A journalism answer must end with the offer of the newspaper page.
- **dashboard (2):** explicit requests for a visual. These are the only
  cases that expect `code_execution`.
- **fixed_fact (10):** exact figures that new matches cannot change:
  - the completed Hampshire v Glamorgan match of 1 May 2026 (including its
    batting order)
  - April 2026
  - the completed England v New Zealand Test series

  If one of these figures changes, the dbt logic changed.

## Workflow

Terraform updates the agent. Then the evaluations score it.

To start a run from GitHub, do these steps:

1. Go to **Actions** and select **Agent evals**.
2. Select **Run workflow**.
3. Give a label for the run.

The workflow starts the run and does not wait for it.

To start a run on your computer, use these commands:

```sh
terraform -chdir=terraform/envs/prod apply
SNOWFLAKE_DATABASE=<db> evals/cortex_agent/run_eval.sh --label <what> --wait -- -c <connection>
```

NOTE: No event starts the evaluations. You start each run. Each run uses Snowflake
credits. Start a run only when a change to the agent or the semantic view
needs a measurement.

The evaluations run against the live agent. Thus, they report on a change
but do not stop it. The next step is a UAT environment, where the
evaluations run before a change gets to prod.

CAUTION: Do not select **Publish** for the agent in Snowsight. Publish
commits a version. Users then get that version and do not get the updates
from Terraform.

Do two or three runs for each change. Agent orchestration is
non-deterministic, so find the normal range before you call one drop a
regression.

- `answer_correctness` is the most stable metric.
- `tool_selection_accuracy` and `logical_consistency` move when the agent
  takes a different path.

Record the before and after scores of a change in its PR description.

### `run_eval.sh` details

- The script needs the Snowflake CLI and `jq`.
- The script rebuilds the cases table and the dataset only when
  `eval_cases.sql` changed. The table comment keeps a hash of the file.
- The script names each run `<label>-<git sha>[-dirty]-<UTC timestamp>`.
  Git is the history: `git show <sha>:evals/cortex_agent/eval_cases.sql`
  gives the cases of any run.
- Arguments after `--` go to each `snow sql` call.
- `--wait` polls until the run completes. Then the script prints the
  scores, the seconds and the input tokens for each question.

To roll back, revert the change in git and apply again.

**Privileges** (running role):

- a Cortex database role (for example `SNOWFLAKE.CORTEX_USER`)
- `EXECUTE TASK ON ACCOUNT`
- `CREATE DATASET` and `CREATE TABLE` on the schema
- `USAGE` + `MONITOR` on the agent
- `READ` on the stage
- access to the semantic view
