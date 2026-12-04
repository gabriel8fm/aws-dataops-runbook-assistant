# Raw resources on purpose: terraform-aws-modules has no Glue Data Catalog or
# Athena module. Keep this module small and covered by infra/tests.

resource "aws_glue_catalog_database" "this" {
  for_each = var.databases

  name        = each.key
  description = each.value
}

resource "aws_glue_catalog_table" "raw" {
  database_name = aws_glue_catalog_database.this[var.raw_table.database].name
  name          = var.raw_table.name
  description   = "Synthetic incident events. One JSONL object per batch_date partition."
  table_type    = "EXTERNAL_TABLE"

  parameters = {
    classification                        = "json"
    EXTERNAL                              = "TRUE"
    "projection.enabled"                  = "true"
    "projection.batch_date.type"          = "date"
    "projection.batch_date.format"        = "yyyy-MM-dd"
    "projection.batch_date.range"         = "${var.raw_table.projection_start},NOW"
    "projection.batch_date.interval"      = "1"
    "projection.batch_date.interval.unit" = "DAYS"
    "storage.location.template"           = "${var.raw_table.location}batch_date=$${batch_date}/"
  }

  partition_keys {
    name    = "batch_date"
    type    = "date"
    comment = "Delivery date of the batch, taken from the S3 path."
  }

  storage_descriptor {
    location      = var.raw_table.location
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"

    ser_de_info {
      name                  = "json"
      serialization_library = "org.openx.data.jsonserde.JsonSerDe"
      parameters = {
        "ignore.malformed.json" = "FALSE"
        "case.insensitive"      = "TRUE"
      }
    }

    dynamic "columns" {
      for_each = var.raw_table.columns

      content {
        name    = columns.value.name
        type    = columns.value.type
        comment = columns.value.comment
      }
    }
  }
}

resource "aws_athena_workgroup" "this" {
  for_each = var.workgroups

  name          = each.key
  description   = each.value.description
  force_destroy = var.force_destroy

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true
    bytes_scanned_cutoff_per_query     = var.bytes_scanned_cutoff_per_query

    engine_version {
      selected_engine_version = "Athena engine version 3"
    }

    result_configuration {
      output_location = each.value.output_location

      encryption_configuration {
        encryption_option = "SSE_S3"
      }
    }
  }
}
