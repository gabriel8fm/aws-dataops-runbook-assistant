variable "region" {
  description = "AWS Region for every resource. Must match AWS_REGION when running the pipeline and dbt."
  type        = string
  default     = "us-east-1"
}

variable "operator_principal_arns" {
  description = "IAM principals allowed to assume the pipeline and assistant roles, e.g. [\"arn:aws:iam::111122223333:role/Admin\"]. Empty trusts the account root, so any principal in the account that has sts:AssumeRole permission can assume the roles. No access keys are created."
  type        = list(string)
  default     = []
}

variable "force_destroy" {
  description = "Allow terraform destroy to empty and delete both buckets and the Athena query history. On by default so the demo can be removed."
  type        = bool
  default     = true
}

variable "partition_projection_start" {
  description = "First batch_date that Athena partition projection considers (YYYY-MM-DD). Later dates up to today are projected automatically."
  type        = string
  default     = "2026-01-01"

  validation {
    condition     = can(regex("^\\d{4}-\\d{2}-\\d{2}$", var.partition_projection_start))
    error_message = "partition_projection_start must be a date in YYYY-MM-DD format."
  }
}

variable "bytes_scanned_cutoff_mb" {
  description = "Per-query scan ceiling for both Athena workgroups, in MiB (Athena minimum: 10)."
  type        = number
  default     = 100

  validation {
    condition     = var.bytes_scanned_cutoff_mb >= 10
    error_message = "Athena requires a per-query cutoff of at least 10 MiB."
  }
}

variable "query_results_retention_days" {
  description = "Days to keep Athena query results before S3 lifecycle deletes them."
  type        = number
  default     = 7
}
