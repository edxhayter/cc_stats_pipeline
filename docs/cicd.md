# CI/CD

GitHub Actions, four workflows. Only dbt deploys automatically; infra and
evals are started by hand (Actions → workflow → **Run workflow**).

| Workflow | Trigger | Does |
|---|---|---|
| `pr-checks.yml` | PR to `main` | `terraform fmt/validate/plan` (plan in the job summary); `dbt parse` |
| `dbt-deploy.yml` | merge to `main` touching the dbt project; manual | dbt deploy + build |
| `terraform-apply.yml` | manual only | `terraform plan` + `apply` |
| `agent-evals.yml` | manual only, with a run label | starts an agent eval run in Snowflake |

```
PR ──► terraform plan (read it here)
   └─► dbt parse (no Snowflake connection)

merge ──► dbt deploy ─► dbt build prod          (only if dbt changed)

by hand ──► terraform apply                      (when infra changed)
by hand ──► agent evals                          (when worth measuring)
```

**Why apply and evals are manual.** Infra changes rarely and an apply
should be deliberate: the PR's plan shows what it would do, and you run the
apply when you're ready. Eval runs cost Snowflake credits, so they run when
an agent or semantic view change is worth measuring, not on every merge.

**Order when a PR needs both.** dbt needs some infra (the external access
integration for `dbt deps`, the dbt task). If a PR adds infra that dbt
depends on, run **Terraform apply** from the PR branch before merging, so
the dbt deploy on merge finds it.

**dbt.** The deploy step is `scripts/dbt-deploy/deploy.sh`, the same script
used by hand; each deploy adds a version to the `CC_SCORECARD_TRANSFORM`
`DBT PROJECT`, and the dbt task (`terraform/envs/prod/dbt_task.tf`) builds
the latest version after every scorecard load. PRs only parse the project;
models and tests run for real on merge, so a model that fails at runtime
fails the deploy rather than the PR. Fine for a single-maintainer project;
add a slim CI build if that changes.

**Evals** run entirely in Snowflake (`EXECUTE_AI_EVALUATION`) via
`evals/cortex_agent/run_eval.sh`, which rebuilds the cases and dataset if
`eval_cases.sql` changed, uploads the config, starts the run and exits.
Scores are in Snowsight under the agent's **Evaluations** tab, or via
`evals/cortex_agent/run_eval.sql`.

## Identities

| Where | Identity | Auth |
|---|---|---|
| AWS, PR plan | `gha-cc-stats-terraform-plan` — read-only + state | GitHub OIDC, any `pull_request` in this repo |
| AWS, apply | `gha-cc-stats-terraform-apply` — read-only + state + project bucket/KMS/IAM principals | GitHub OIDC, `prod` environment only |
| Snowflake, everything | the maintainer's own user and role | Key pair |

The AWS roles are in `terraform/envs/prod/ci.tf`. The apply role has no IAM
rights over the `gha-*` roles, so CI can't widen its own access — changes
to `ci.tf`'s roles need a local apply.

**Snowflake runs as you.** Creating a service user needs privileges this
project doesn't have, so CI uses your own user with a key pair. What that
means:

- Everything CI does shows in Snowflake as you, with your role.
- The private key sits in GitHub secrets. Anyone with write access to the
  repo could use it from a workflow, so keep write access to yourself.
  Secrets aren't passed to workflows from forks.
- Prefer a **second key** for CI over copying your local one: Snowflake
  users hold two public keys (`RSA_PUBLIC_KEY` and `RSA_PUBLIC_KEY_2`), so
  CI's key can be revoked without breaking your local setup. If you can't
  set the second key on your own user, the existing key works.

Swap in a `snowflake_service_user` (in `ci.tf`) if the privileges ever
become available.

## One-off bootstrap

CI can't create the identities it runs as, so this happens locally once.

1. Choose CI's Snowflake key. To add a second one (recommended):
   ```sh
   openssl genrsa 2048 | openssl pkcs8 -topk8 -v2 aes256 -inform PEM -out ci_key.p8
   openssl rsa -in ci_key.p8 -pubout -out ci_key.pub
   ```
   then, in Snowflake, as yourself:
   `ALTER USER "<your user>" SET RSA_PUBLIC_KEY_2 = '<ci_key.pub body, no BEGIN/END lines>';`
   Otherwise use the key Terraform already uses locally
   (`snowflake_private_key_path`). Either way it must be encrypted — the
   workflows expect a passphrase. Keep key files out of the repo (`*.p8` /
   `*.pub` are gitignored).
2. In `terraform.tfvars` set `tf_state_bucket_name`. If this AWS account
   already has a GitHub OIDC provider, set
   `create_github_oidc_provider = false`.
3. `terraform apply` locally. Creating the external access integration
   needs a role with `CREATE INTEGRATION` on the account. To have the dbt
   task working before the first CI deploy, deploy dbt by hand too:
   `SNOWFLAKE_DATABASE=<db> SNOWFLAKE_ROLE=<role> SNOWFLAKE_WAREHOUSE=<wh>
   scripts/dbt-deploy/deploy.sh -- -c <connection>`.
4. Create a `prod` environment in the repo settings and add
   required reviewers — it gates every apply, dbt deploy and eval run.
5. Add the variables and secrets below.

## GitHub variables and secrets

Repository **variables** (Settings → Secrets and variables → Actions →
Variables). Not secret — configuration the workflows pass to Terraform in
place of the gitignored `terraform.tfvars`:

| Name | Value |
|---|---|
| `AWS_REGION` | e.g. `eu-west-2` |
| `AWS_PLAN_ROLE_ARN` | `terraform output gha_terraform_plan_role_arn` |
| `AWS_APPLY_ROLE_ARN` | `terraform output gha_terraform_apply_role_arn` (can live on the `prod` environment instead) |
| `TF_STATE_BUCKET` | `backend.hcl` `bucket` |
| `TF_STATE_KEY` | `backend.hcl` `key` |
| `LANDING_BUCKET_NAME` | `terraform.tfvars` |
| `SNOWFLAKE_ORGANIZATION_NAME` | `terraform.tfvars` |
| `SNOWFLAKE_ACCOUNT_NAME` | `terraform.tfvars` |
| `SNOWFLAKE_USER` | your Snowflake user (`snowflake_user` in `terraform.tfvars`) |
| `SNOWFLAKE_ROLE` | `terraform.tfvars` |
| `SNOWFLAKE_WAREHOUSE` | `terraform.tfvars` |
| `SNOWFLAKE_DATABASE` | `terraform.tfvars` |
| `SNOWFLAKE_SEMANTIC_SCHEMA` | e.g. `CRICKET_SCORECARDS` |
| `SNOWFLAKE_STORAGE_AWS_IAM_USER_ARN` | second-pass value from `terraform.tfvars` |
| `SNOWFLAKE_STORAGE_AWS_EXTERNAL_ID` | second-pass value from `terraform.tfvars` |
| `SNOWFLAKE_LOAD_TASK_STARTED` | `true` once the daily load should run; unset means `false` |

Any setting you change in your local `terraform.tfvars` must change here
too, or the next CI apply reverts it.

Repository **secrets** (… → Actions → Secrets). Repository-level rather
than on the `prod` environment, because the PR plan job needs them
too and runs outside that environment:

| Name | Value |
|---|---|
| `SNOWFLAKE_PRIVATE_KEY` | contents of CI's `.p8` key file (step 1) |
| `SNOWFLAKE_PRIVATE_KEY_PASSPHRASE` | its passphrase |

AWS needs no secret: GitHub signs in through OIDC.

## Notes

- **dbt profile**: dbt Projects on Snowflake reads
  `dbt_projects_profiles.yml`, generated in CI by
  `.github/scripts/write-dbt-profiles.sh` so the database name stays out
  of tracked code. Local dbt keeps using your own `profiles.yml`.
- **Provider preview flags**: `providers.tf` enables the 2.x provider's
  preview gates for the stage/file format/table/storage integration
  resources the ingest module uses, as well as the new network rule and
  external access integration. Expect the first CI plan to be the first
  2.x plan of those resources — check it for drift before merging.
