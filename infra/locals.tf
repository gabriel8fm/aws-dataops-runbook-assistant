locals {
  name = "runbook-assistant"
  tags = {
    app  = "runbook-assistant"
    data = "synthetic"
  }

  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # Bucket names are global, so they carry the account ID and Region.
  data_bucket    = "${local.name}-data-${local.account_id}-${var.region}"
  results_bucket = "${local.name}-athena-${local.account_id}-${var.region}"
  raw_prefix     = "raw/incident_events"
  dbt_prefix     = "dbt"

  databases = {
    raw        = "incident_raw"
    analytics  = "incident_analytics"
    assertions = "incident_assertions"
  }
  raw_table       = "incident_events"
  validated_table = "incidents_validated"

  workgroups = {
    pipeline  = "incident-pipeline"
    assistant = "incident-assistant"
  }

  # schema/incident_events.json is shared with the Python loader. Raw columns
  # stay lenient: timestamps are strings in raw and typed in dbt's
  # base_incident_events, so a bad value is reported by a test instead of
  # failing every query. batch_date comes from the S3 path (partition key).
  schema     = jsondecode(file("${path.module}/../schema/incident_events.json"))
  glue_types = { STRING = "string", INTEGER = "bigint", TIMESTAMP = "string" }
  raw_columns = [
    for field in local.schema : {
      name    = field.name
      type    = local.glue_types[field.type]
      comment = field.description
    } if field.name != "batch_date"
  ]

  trusted_principals = length(var.operator_principal_arns) > 0 ? var.operator_principal_arns : [
    "arn:${local.partition}:iam::${local.account_id}:root"
  ]
}
