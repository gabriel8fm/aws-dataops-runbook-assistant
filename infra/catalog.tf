# Glue databases, the raw table with partition projection, and the two Athena
# workgroups. There is no official terraform-aws-modules module for the Glue
# Data Catalog or Athena, so a local module wraps the raw resources.
# S3 locations use the bucket names from locals (known at plan time), not module
# outputs, so `terraform test` can assert on them before apply.
module "athena_catalog" {
  source = "./modules/athena-catalog"

  databases = {
    (local.databases.raw)        = "Raw incident events in S3, one partition per delivery date. Terraform owns the table."
    (local.databases.analytics)  = "dbt models: staging views and incidents_validated."
    (local.databases.assertions) = "Failing rows stored by dbt tests (store_failures)."
  }

  raw_table = {
    database         = local.databases.raw
    name             = local.raw_table
    location         = "s3://${local.data_bucket}/${local.raw_prefix}/"
    columns          = local.raw_columns
    projection_start = var.partition_projection_start
  }

  workgroups = {
    (local.workgroups.pipeline) = {
      description     = "Loader partition counts and dbt build. Scan ceiling enforced."
      output_location = "s3://${local.results_bucket}/pipeline/"
    }
    (local.workgroups.assistant) = {
      description     = "Runbook assistant read-only queries. Scan ceiling enforced."
      output_location = "s3://${local.results_bucket}/assistant/"
    }
  }

  bytes_scanned_cutoff_per_query = var.bytes_scanned_cutoff_mb * 1024 * 1024
  force_destroy                  = var.force_destroy
}
