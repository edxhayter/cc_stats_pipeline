# dbt build on Snowflake, chained AFTER the load task.
#
# dbt runs natively as a DBT PROJECT object (dbt Projects on Snowflake),
# deployed by scripts/dbt-deploy/deploy.sh from the deploy workflow, not by
# Terraform: it's code that changes on most PRs, and each deploy adds a new
# version that the next task run picks up. Terraform owns what stays put:
# this task, and the external access integration dbt deps needs (ci.tf).

# Tasks in one graph must share a database, schema and owner, so this sits
# beside the load task in the raw schema; the project it runs lives in the
# dbt-owned schema.
resource "snowflake_task" "dbt_build" {
  name     = "CRICKET_SCORECARDS_DBT_BUILD_TASK"
  database = var.snowflake_database_name
  schema   = module.snowflake_ingest.schema_name

  warehouse = var.snowflake_warehouse_name
  started   = var.snowflake_dbt_task_started
  after     = [module.snowflake_ingest.load_task_fqn]

  # A full build takes about a minute; 30 minutes leaves room for deps and
  # a cold warehouse without letting a hung run hold the warehouse for the
  # default hour.
  user_task_timeout_ms = 1800000

  comment = "dbt build of ${var.snowflake_dbt_project_name} after each scorecard load. Deployed by scripts/dbt-deploy/deploy.sh."

  sql_statement = "EXECUTE DBT PROJECT ${var.snowflake_database_name}.${var.snowflake_semantic_schema}.${var.snowflake_dbt_project_name} ARGS = 'build --target prod'"
}
