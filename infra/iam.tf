# Two roles with no access keys. Operators assume them (the AWS counterpart of
# service account impersonation). Policies are built with jsonencode so
# `terraform test` can assert on their exact content offline.

locals {
  data_bucket_arn    = "arn:${local.partition}:s3:::${local.data_bucket}"
  results_bucket_arn = "arn:${local.partition}:s3:::${local.results_bucket}"
  glue_arn           = "arn:${local.partition}:glue:${var.region}:${local.account_id}"
  athena_arn         = "arn:${local.partition}:athena:${var.region}:${local.account_id}"
  validated_prefix   = "${local.dbt_prefix}/${local.databases.analytics}/${local.validated_table}"

  # Loads raw partitions, counts them, and runs dbt build. It cannot change the
  # raw table definition, which Terraform owns.
  pipeline_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "RawAndDbtObjects"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
        Resource = [
          "${local.data_bucket_arn}/${local.raw_prefix}/*",
          "${local.data_bucket_arn}/${local.dbt_prefix}/*",
        ]
      },
      {
        Sid      = "ListRawAndDbtPrefixes"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.data_bucket_arn]
        Condition = {
          StringLike = {
            "s3:prefix" = [
              local.raw_prefix, "${local.raw_prefix}/*",
              local.dbt_prefix, "${local.dbt_prefix}/*",
            ]
          }
        }
      },
      {
        Sid      = "PipelineQueryResults"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = ["${local.results_bucket_arn}/pipeline/*"]
      },
      {
        Sid      = "BucketLocation"
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:ListBucket"]
        Resource = [local.results_bucket_arn]
      },
      {
        Sid      = "DataBucketLocation"
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation"]
        Resource = [local.data_bucket_arn]
      },
      {
        Sid    = "PipelineWorkgroup"
        Effect = "Allow"
        Action = [
          "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults",
          "athena:StopQueryExecution", "athena:GetWorkGroup", "athena:BatchGetQueryExecution",
        ]
        Resource = ["${local.athena_arn}:workgroup/${local.workgroups.pipeline}"]
      },
      {
        Sid      = "DataCatalog"
        Effect   = "Allow"
        Action   = ["athena:GetDataCatalog"]
        Resource = ["${local.athena_arn}:datacatalog/AwsDataCatalog"]
      },
      {
        Sid    = "ReadCatalog"
        Effect = "Allow"
        Action = [
          "glue:GetDatabase", "glue:GetTable", "glue:GetTables",
          "glue:GetPartition", "glue:GetPartitions", "glue:BatchGetPartition",
        ]
        Resource = concat(
          ["${local.glue_arn}:catalog"],
          [for database in values(local.databases) : "${local.glue_arn}:database/${database}"],
          [for database in values(local.databases) : "${local.glue_arn}:table/${database}/*"],
        )
      },
      {
        # dbt lists schemas with GetDatabases, which needs database/* (names only).
        Sid      = "ListDatabases"
        Effect   = "Allow"
        Action   = ["glue:GetDatabases"]
        Resource = ["${local.glue_arn}:catalog", "${local.glue_arn}:database/*"]
      },
      {
        Sid    = "WriteDbtTables"
        Effect = "Allow"
        Action = [
          "glue:CreateTable", "glue:UpdateTable", "glue:DeleteTable", "glue:BatchDeleteTable",
          "glue:GetTableVersions", "glue:DeleteTableVersion", "glue:BatchDeleteTableVersion",
        ]
        Resource = [
          "${local.glue_arn}:catalog",
          "${local.glue_arn}:database/${local.databases.analytics}",
          "${local.glue_arn}:database/${local.databases.assertions}",
          "${local.glue_arn}:table/${local.databases.analytics}/*",
          "${local.glue_arn}:table/${local.databases.assertions}/*",
        ]
      },
    ]
  })

  # Reads one Glue table through one workgroup. No access to raw data.
  assistant_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AssistantWorkgroup"
        Effect = "Allow"
        Action = [
          "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults",
          "athena:StopQueryExecution", "athena:GetWorkGroup",
        ]
        Resource = ["${local.athena_arn}:workgroup/${local.workgroups.assistant}"]
      },
      {
        Sid    = "ReadValidatedTable"
        Effect = "Allow"
        Action = ["glue:GetDatabase", "glue:GetTable", "glue:GetPartition", "glue:GetPartitions"]
        Resource = [
          "${local.glue_arn}:catalog",
          "${local.glue_arn}:database/${local.databases.analytics}",
          "${local.glue_arn}:table/${local.databases.analytics}/${local.validated_table}",
        ]
      },
      {
        Sid      = "ReadValidatedObjects"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = ["${local.data_bucket_arn}/${local.validated_prefix}/*"]
      },
      {
        Sid      = "ListValidatedPrefix"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.data_bucket_arn]
        Condition = {
          StringLike = { "s3:prefix" = [local.validated_prefix, "${local.validated_prefix}/*"] }
        }
      },
      {
        Sid      = "AssistantQueryResults"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = ["${local.results_bucket_arn}/assistant/*"]
      },
      {
        Sid      = "BucketLocation"
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation"]
        Resource = [local.data_bucket_arn, local.results_bucket_arn]
      },
      {
        Sid      = "ListResults"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.results_bucket_arn]
        Condition = {
          StringLike = { "s3:prefix" = ["assistant", "assistant/*"] }
        }
      },
    ]
  })

  operator_trust = {
    Operators = {
      actions    = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]
      principals = [{ type = "AWS", identifiers = local.trusted_principals }]
    }
  }
}

module "pipeline_policy" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-policy"
  version = "~> 6.12"

  name        = "incident-pipeline"
  description = "Incident pipeline: writes raw partitions and runs dbt on Athena"
  policy      = local.pipeline_policy
}

module "assistant_policy" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-policy"
  version = "~> 6.12"

  name        = "incident-assistant-reader"
  description = "Runbook assistant: reads incidents_validated through one Athena workgroup"
  policy      = local.assistant_policy
}

module "pipeline_role" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role"
  version = "~> 6.12"

  name                     = "incident-pipeline"
  use_name_prefix          = false
  description              = "Incident pipeline: loads raw batches and runs dbt build"
  max_session_duration     = 3600
  trust_policy_permissions = local.operator_trust
  policies                 = { pipeline = module.pipeline_policy.arn }
}

module "assistant_role" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role"
  version = "~> 6.12"

  name                     = "incident-assistant-reader"
  use_name_prefix          = false
  description              = "Runbook assistant: read-only on incident_analytics.incidents_validated"
  max_session_duration     = 3600
  trust_policy_permissions = local.operator_trust
  policies                 = { assistant = module.assistant_policy.arn }
}
