# Offline plan tests: a mocked AWS provider, so no credentials and no API calls.
# They prove the module graph resolves and pin the security-relevant settings.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
      arn        = "arn:aws:iam::111122223333:user/ci"
      user_id    = "AIDACIMOCK"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

run "defaults" {
  command = plan

  assert {
    condition     = output.raw_table == "incident_raw.incident_events" && output.validated_table == "incident_analytics.incidents_validated"
    error_message = "Table names must match dbt/ and dataops/aws_backend.py."
  }

  assert {
    condition     = local.data_bucket == "runbook-assistant-data-111122223333-us-east-1"
    error_message = "Bucket names must carry the account ID and Region."
  }

  assert {
    condition = alltrue([
      for config in values(module.athena_catalog.workgroup_configurations) :
      config.enforced && config.bytes_cutoff == 100 * 1024 * 1024
    ])
    error_message = "Every workgroup must enforce its configuration and the 100 MiB scan ceiling."
  }

  assert {
    condition = (
      module.athena_catalog.workgroup_configurations["incident-assistant"].output_location == "s3://runbook-assistant-athena-111122223333-us-east-1/assistant/"
      && module.athena_catalog.workgroup_configurations["incident-pipeline"].output_location == "s3://runbook-assistant-athena-111122223333-us-east-1/pipeline/"
    )
    error_message = "Each workgroup writes results under its own prefix, which its role is scoped to."
  }

  assert {
    condition = (
      module.athena_catalog.raw_table_parameters["projection.enabled"] == "true"
      && module.athena_catalog.raw_table_parameters["projection.batch_date.range"] == "2026-01-01,NOW"
      && endswith(module.athena_catalog.raw_table_parameters["storage.location.template"], "/raw/incident_events/batch_date=$${batch_date}/")
    )
    error_message = "The raw table must resolve batch_date partitions with partition projection."
  }

  assert {
    condition     = !contains(module.athena_catalog.raw_table_columns, "batch_date") && contains(module.athena_catalog.raw_table_columns, "event_ts")
    error_message = "batch_date is the partition key only; payload columns come from schema/incident_events.json."
  }

  assert {
    condition     = jsonencode(local.trusted_principals) == jsonencode(["arn:aws:iam::111122223333:root"])
    error_message = "Without operator_principal_arns, the roles trust the account root."
  }
}

run "assistant_policy_is_read_only" {
  command = plan

  assert {
    condition     = !strcontains(local.assistant_policy, "raw/") && !strcontains(local.assistant_policy, "incident_raw")
    error_message = "The assistant role must not reach raw data."
  }

  assert {
    condition = alltrue(flatten([
      for statement in jsondecode(local.assistant_policy).Statement : [
        for action in statement.Action :
        action == "s3:PutObject" || !can(regex("(Put|Delete|Create|Update)", action))
      ]
    ]))
    error_message = "The assistant may only write its own query results."
  }

  assert {
    condition = jsonencode(one([
      for statement in jsondecode(local.assistant_policy).Statement : statement.Resource
      if statement.Sid == "AssistantQueryResults"
    ])) == jsonencode(["arn:aws:s3:::runbook-assistant-athena-111122223333-us-east-1/assistant/*"])
    error_message = "The assistant writes query results only under assistant/."
  }
}

run "pipeline_cannot_change_raw_table" {
  command = plan

  assert {
    condition = alltrue([
      for resource in one([
        for statement in jsondecode(local.pipeline_policy).Statement : statement.Resource
        if statement.Sid == "WriteDbtTables"
      ]) : !strcontains(resource, "incident_raw")
    ])
    error_message = "Terraform owns the raw table; the pipeline role may write only dbt tables."
  }
}

run "operators_replace_account_root" {
  command = plan

  variables {
    operator_principal_arns = ["arn:aws:iam::111122223333:role/Operator"]
  }

  assert {
    condition     = jsonencode(local.trusted_principals) == jsonencode(["arn:aws:iam::111122223333:role/Operator"])
    error_message = "Listed operators must be the only trusted principals."
  }
}

run "scan_ceiling_has_athena_minimum" {
  command = plan

  variables {
    bytes_scanned_cutoff_mb = 5
  }

  expect_failures = [var.bytes_scanned_cutoff_mb]
}
