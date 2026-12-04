output "database_names" {
  value = [for database in aws_glue_catalog_database.this : database.name]
}

output "raw_table_parameters" {
  description = "Table parameters, including the partition projection settings."
  value       = aws_glue_catalog_table.raw.parameters
}

output "raw_table_columns" {
  value = [for column in aws_glue_catalog_table.raw.storage_descriptor[0].columns : column.name]
}

output "workgroup_names" {
  value = { for name, workgroup in aws_athena_workgroup.this : name => workgroup.name }
}

output "workgroup_configurations" {
  description = "Enforcement, scan ceiling and result location per workgroup."
  value = {
    for name, workgroup in aws_athena_workgroup.this : name => {
      enforced        = workgroup.configuration[0].enforce_workgroup_configuration
      bytes_cutoff    = workgroup.configuration[0].bytes_scanned_cutoff_per_query
      output_location = workgroup.configuration[0].result_configuration[0].output_location
    }
  }
}
