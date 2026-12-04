# Raw landing data (raw/incident_events/batch_date=YYYY-MM-DD/) and the tables
# dbt writes (dbt/<database>/<table>/<uuid>/).
module "data_bucket" {
  source  = "terraform-aws-modules/s3-bucket/aws"
  version = "~> 5.18"

  bucket        = local.data_bucket
  force_destroy = var.force_destroy

  control_object_ownership = true
  object_ownership         = "BucketOwnerEnforced"
  block_public_acls        = true
  block_public_policy      = true
  ignore_public_acls       = true
  restrict_public_buckets  = true

  attach_deny_insecure_transport_policy = true
  attach_require_latest_tls_policy      = true

  versioning = { enabled = true }

  server_side_encryption_configuration = {
    rule = {
      apply_server_side_encryption_by_default = { sse_algorithm = "AES256" }
    }
  }

  # Versioning keeps a replaced partition for a week, so a bad reload can be
  # rolled back from the previous object version.
  lifecycle_rule = [
    {
      id                                     = "expire-noncurrent-versions"
      enabled                                = true
      filter                                 = {}
      abort_incomplete_multipart_upload_days = 1
      noncurrent_version_expiration          = { noncurrent_days = 7 }
    },
  ]
}

# Athena query results for both workgroups (pipeline/ and assistant/ prefixes).
module "athena_results_bucket" {
  source  = "terraform-aws-modules/s3-bucket/aws"
  version = "~> 5.18"

  bucket        = local.results_bucket
  force_destroy = var.force_destroy

  control_object_ownership = true
  object_ownership         = "BucketOwnerEnforced"
  block_public_acls        = true
  block_public_policy      = true
  ignore_public_acls       = true
  restrict_public_buckets  = true

  attach_deny_insecure_transport_policy = true
  attach_require_latest_tls_policy      = true

  server_side_encryption_configuration = {
    rule = {
      apply_server_side_encryption_by_default = { sse_algorithm = "AES256" }
    }
  }

  lifecycle_rule = [
    {
      id                                     = "expire-query-results"
      enabled                                = true
      filter                                 = {}
      abort_incomplete_multipart_upload_days = 1
      expiration                             = { days = var.query_results_retention_days }
    },
  ]
}
