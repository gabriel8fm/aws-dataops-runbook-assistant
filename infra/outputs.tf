output "data_bucket" {
  description = "S3 bucket for raw partitions and dbt tables (RUNBOOK_DATA_BUCKET)."
  value       = module.data_bucket.s3_bucket_id
}

output "athena_results_bucket" {
  description = "S3 bucket for Athena query results (ATHENA_RESULTS_BUCKET)."
  value       = module.athena_results_bucket.s3_bucket_id
}

output "raw_table" {
  description = "Load target for pipeline.py --backend aws."
  value       = "${local.databases.raw}.${local.raw_table}"
}

output "validated_table" {
  description = "Table that dbt builds and the assistant reads."
  value       = "${local.databases.analytics}.${local.validated_table}"
}

output "pipeline_role_arn" {
  value = module.pipeline_role.arn
}

output "assistant_role_arn" {
  value = module.assistant_role.arn
}

output "workgroups" {
  value = module.athena_catalog.workgroup_names
}

output "env_exports" {
  description = "Shell exports for pipeline.py, runbook.py and dbt."
  value       = <<-EOT
    export AWS_REGION=${var.region}
    export RUNBOOK_DATA_BUCKET=${module.data_bucket.s3_bucket_id}
    export ATHENA_RESULTS_BUCKET=${module.athena_results_bucket.s3_bucket_id}
    export ATHENA_WORKGROUP=${local.workgroups.pipeline}
    export ATHENA_ASSISTANT_WORKGROUP=${local.workgroups.assistant}
  EOT
}
