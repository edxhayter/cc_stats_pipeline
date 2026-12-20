# CI/CD

## Overview

This project uses four GitHub Actions workflows. A merge to `main` starts
the dbt deployment. You start the Terraform apply and the agent evaluations
by hand.

| Workflow | Starts | Does |
|---|---|---|
| `pr-checks.yml` | On each pull request (PR) to `main` | Runs `terraform fmt`, `validate` and `plan`. Shows the plan counts in the job summary and the full plan in the job log. Runs `dbt parse`. |
| `dbt-deploy.yml` | On merge to `main`, if the dbt project changed. Also a manual start. | Deploys a new version of the dbt project. Builds it. |
| `terraform-apply.yml` | Manual start only. The `prod` environment gates it. | Runs `terraform plan` and `terraform apply`. |
| `agent-evals.yml` | Manual start only. You give a label for the run. | Starts an agent evaluation run in Snowflake. |

```
PR ──────► terraform plan            (read the plan here)
     └───► dbt parse                 (no connection to Snowflake)

merge ───► dbt deploy ─► dbt build   (only if the dbt project changed)

manual ──► terraform apply           (when the infrastructure changes)
manual ──► agent evals               (when a change needs a measurement)
```

To start a manual workflow, go to **Actions**, select the workflow, then
select **Run workflow**.

## Why the apply and the evaluations are manual

- **Terraform apply.** The infrastructure does not change often. An apply
  must be a deliberate action. Read the plan in the PR before you start the apply.
- **Agent evaluations.** Each run uses Snowflake credits. Start a run only
  when a change to the agent or the semantic view needs a measurement.

## dbt deployment

- The workflow runs `scripts/dbt-deploy/deploy.sh`. A manual deployment
  uses the same script.
- Each deployment adds a new version to the `CC_SCORECARD_TRANSFORM` DBT
  PROJECT object.
- The dbt task builds the latest version after each scorecard load. The
  task is in `terraform/envs/prod/dbt_task.tf`.
- The PR checks only parse the dbt project. The models and tests run after
  the merge. Thus, a model that fails at run time stops the deployment. The
  PR check does not find this failure.

NOTE: The PR checks do not run the models. For a single maintainer, this is
sufficient. If more people contribute, add a dbt build to the PR checks.

## Changes to the infrastructure and dbt in one PR

The dbt project needs these Terraform objects:

- The external access integration `CC_STATS_DBT_DEPS`. Snowflake uses it
  to run `dbt deps`.
- The dbt task.

If a PR adds infrastructure that dbt needs, do these steps:

1. Start the **Terraform apply** workflow on the PR branch.
2. Make sure that the apply is successful.
3. Merge the PR.

The dbt deployment then finds the new objects.

## Agent evaluations

The evaluations run in Snowflake (`EXECUTE_AI_EVALUATION`). The workflow
runs `evals/cortex_agent/run_eval.sh`. The script does these steps:

1. It rebuilds the cases and the dataset if `eval_cases.sql` changed.
2. It uploads the configuration.
3. It starts the run.

The workflow does not wait for the run to complete. To see the scores, go
to Snowsight. Select **AI & ML**, then **Agents**, then
`CRICKET_SCORECARDS_ANALYST`, then **Evaluations**. You can also use
`evals/cortex_agent/run_eval.sql`.

## Identities

| Where | Identity | Authentication |
|---|---|---|
| AWS, PR plan | `gha-cc-stats-terraform-plan`. Read-only access and access to the state. | GitHub OIDC. Only `pull_request` runs in this repository. |
| AWS, apply | `gha-cc-stats-terraform-apply`. Read-only access, access to the state, and write access to the project bucket, KMS and IAM principals. | GitHub OIDC. Only jobs in the `prod` environment. |
| Snowflake, all jobs that connect to Snowflake | The maintainer's own Snowflake user and role | Key pair |

The AWS roles are in `terraform/envs/prod/ci.tf`. The apply role cannot
change the `gha-*` roles. Thus, CI cannot increase its own access. To
change the CI roles, do a local apply.

### Snowflake identity

CI uses your own Snowflake user with a key pair. The project cannot create
a service user. This has these effects:

- Snowflake shows each CI action as your user, with your role.
- GitHub keeps the private key as a secret.
- GitHub does not give secrets to workflows from forks.

CAUTION: A person with write access to the repository can use the key in a
workflow. Give write access only to the maintainer.

Use a second key for CI. Do not copy your local key. A Snowflake user can
have two public keys: `RSA_PUBLIC_KEY` and `RSA_PUBLIC_KEY_2`. With a
second key, you can remove the CI key and keep your local key. If you
cannot set the second key on your user, use your local key.

If the privilege to create a service user becomes available, add a
`snowflake_service_user` resource to `ci.tf`.

## One-time setup

CI cannot create the identities that it uses. Do these steps one time, on
your computer. Use these steps again for a new environment or a new CI
key.

### 1. Select the Snowflake key for CI

To use a second key (recommended):

1. Make the key pair:
   ```sh
   openssl genrsa 2048 | openssl pkcs8 -topk8 -v2 aes256 -inform PEM -out ci_key.p8
   openssl rsa -in ci_key.p8 -pubout -out ci_key.pub
   ```
2. In Snowflake, set the public key on your user:
   ```sql
   ALTER USER "<your user>" SET RSA_PUBLIC_KEY_2 = '<body of ci_key.pub, without the BEGIN and END lines>';
   ```

To use your local key, use the file in `snowflake_private_key_path`.

NOTE: The key must have a passphrase. The workflows use the passphrase.

CAUTION: Do not add key files to the repository. Git ignores `*.p8` and
`*.pub`.

### 2. Set the Terraform variables

1. In `terraform.tfvars`, set `tf_state_bucket_name`. Use the `bucket`
   value from `backend.hcl`.
2. If the daily load must run, set `snowflake_load_task_started = true`.
3. If this AWS account already has a GitHub OIDC provider, set
   `create_github_oidc_provider = false`.

### 3. Do a local apply

1. Log in to AWS:
   ```sh
   aws sso login --profile <profile>
   ```
2. Make a plan and read it:
   ```sh
   cd terraform/envs/prod
   terraform plan -out=ci.tfplan
   ```
3. Make sure that the plan does not change or destroy resources that you
   did not expect.
4. Apply the plan:
   ```sh
   terraform apply ci.tfplan
   ```

NOTE: The role must have the `CREATE INTEGRATION` privilege on the account.
Terraform needs it to create the external access integration.

### 4. Do a manual dbt deployment

Deploy dbt before the next scheduled load. If you do not, the dbt task has
no project to run.

```sh
SNOWFLAKE_DATABASE=<database> SNOWFLAKE_ROLE=<role> SNOWFLAKE_WAREHOUSE=<warehouse> \
  scripts/dbt-deploy/deploy.sh -- -c <connection>
```

### 5. Make the GitHub environment

1. In the repository, go to **Settings**, then **Environments**.
2. Make an environment with the name `prod`.
3. Add required reviewers.

The reviewers approve each Terraform apply, dbt deployment and evaluation
run.

CAUTION: The environment name must be `prod`. The AWS apply role trusts
only this name.

### 6. Set the GitHub variables and secrets

Do the steps in the next section.

## GitHub variables and secrets

Set the variables and secrets at the repository level. Go to **Settings**,
then **Secrets and variables**, then **Actions**.

CAUTION: Do not set them on the `prod` environment. The PR plan job does not
run in an environment, so it cannot read environment values. The job cannot
use an environment, because the AWS plan role trusts only `pull_request`
runs.

### Why some values are secrets

The repository is public. Any person can read the workflow logs. A
workflow log shows the values of variables, but GitHub masks secrets as
`***`. Thus, a value that identifies the account or the maintainer must be
a secret.

CAUTION: Do not make a short or common value a secret. GitHub masks each
occurrence of the text in the logs. For example, a secret `CORE` also masks
part of `SCORECARD_LINES`. The logs then become difficult to read.

### Variables

The variables are not secret. They contain only generic values.

| Name | Value |
|---|---|
| `AWS_REGION` | The AWS region, for example `eu-west-2` |
| `SNOWFLAKE_ORGANIZATION_NAME` | From `terraform.tfvars` |
| `SNOWFLAKE_ACCOUNT_NAME` | From `terraform.tfvars` |
| `SNOWFLAKE_ROLE` | From `terraform.tfvars` |
| `SNOWFLAKE_WAREHOUSE` | From `terraform.tfvars` |
| `SNOWFLAKE_SEMANTIC_SCHEMA` | The dbt schema, for example `CRICKET_SCORECARDS` |
| `SNOWFLAKE_LOAD_TASK_STARTED` | `true` if the daily load must run. If you do not set it, the value is `false`. |

### Secrets

| Name | Value |
|---|---|
| `SNOWFLAKE_PRIVATE_KEY` | The contents of the CI private key file (`.p8`) |
| `SNOWFLAKE_PRIVATE_KEY_PASSPHRASE` | The passphrase of that key |
| `SNOWFLAKE_USER` | Your Snowflake user (`snowflake_user` in `terraform.tfvars`) |
| `SNOWFLAKE_DATABASE` | From `terraform.tfvars` |
| `AWS_PLAN_ROLE_ARN` | `terraform output gha_terraform_plan_role_arn` |
| `AWS_APPLY_ROLE_ARN` | `terraform output gha_terraform_apply_role_arn` |
| `TF_STATE_BUCKET` | The `bucket` value in `backend.hcl` |
| `TF_STATE_KEY` | The `key` value in `backend.hcl` |
| `LANDING_BUCKET_NAME` | From `terraform.tfvars` |
| `SNOWFLAKE_STORAGE_AWS_IAM_USER_ARN` | The second-pass value in `terraform.tfvars` |
| `SNOWFLAKE_STORAGE_AWS_EXTERNAL_ID` | The second-pass value in `terraform.tfvars` |

You can set `AWS_PLAN_ROLE_ARN` and `AWS_APPLY_ROLE_ARN` only after the
local apply. The apply makes the roles.

AWS does not need a credential secret. GitHub uses OIDC to log in to AWS.

CAUTION: If you change a value in your local `terraform.tfvars`, change the
GitHub variable or secret too. If you do not, the next CI apply reverses
your change.

NOTE: You cannot read a secret after you set it. To change a secret, set it
again.

### Commands

You can set the values with the GitHub CLI. Run the commands from the
repository root.

```sh
gh secret set SNOWFLAKE_PRIVATE_KEY < path/to/ci_key.p8
gh secret set SNOWFLAKE_PRIVATE_KEY_PASSPHRASE   # prompts for the value
gh secret set TF_STATE_BUCKET --body <bucket>
# ...one command for each secret in the table

gh variable set AWS_REGION --body <region>
# ...one command for each variable in the table

# After the local apply:
gh secret set AWS_PLAN_ROLE_ARN --body "$(terraform -chdir=terraform/envs/prod output -raw gha_terraform_plan_role_arn)"
gh secret set AWS_APPLY_ROLE_ARN --body "$(terraform -chdir=terraform/envs/prod output -raw gha_terraform_apply_role_arn)"
```

## Troubleshooting

| Symptom | Cause | Action |
|---|---|---|
| In the job log, the `TF_VAR_*` values are empty. | The variables and secrets are on the `prod` environment, or are not set. | Set them at the repository level. |
| `Input required and not supplied: aws-region` | The `AWS_REGION` variable is not set. Secrets and variables are on different tabs. | Set the variable on the **Variables** tab. |
| The plan job cannot log in to AWS. | The local apply did not run, so the plan role does not exist. Or `AWS_PLAN_ROLE_ARN` is not set. | Do the local apply. Then set `AWS_PLAN_ROLE_ARN`. |
| The apply job cannot log in to AWS. | The job is not in an environment with the name `prod`. | Make sure that the environment name is `prod`. |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The OIDC subject from GitHub is different from the subject that the role trusts. This repository uses the immutable subject format, which includes the owner ID and the repository ID. | Read the subject prefix with `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`. Set `github_oidc_subject_prefix` to it. Do a local apply. |
| The dbt deployment fails with an error about the dbt version. | Snowflake does not support the version in `deploy.sh`. | Set `DBT_VERSION` to a supported version. Snowflake's documentation lists them. |

## Notes

- **dbt profile.** dbt Projects on Snowflake reads
  `dbt_projects_profiles.yml`. `.github/scripts/write-dbt-profiles.sh` makes
  this file during the deployment. Thus, the database name is not in the
  repository. Local dbt uses your own `profiles.yml`.
- **Local profile.** `deploy.sh` uploads a clean copy of the project. Your
  local `profiles.yml` stays on your computer.
- **Plan summary.** The PR check shows only the plan counts in the job
  summary. The job summary is public. The full plan is in the job log,
  where GitHub masks the secrets.
- **Terraform setup action.** `.github/actions/terraform-setup` cannot read
  the `vars` context. The workflows give the region, the state bucket and
  the state key to the action as inputs.
- **Provider preview features.** `providers.tf` enables the preview
  features of the Snowflake provider 2.x for these resources:
  - the stage, the file format, the table and the storage integration
  - the Cortex Agent
  - the external access integration
  - the parameters data source (for the web search check)

  The network rule is stable in provider 2.20. Thus, it is not in the list.
