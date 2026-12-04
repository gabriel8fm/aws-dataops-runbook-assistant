variable "databases" {
  description = "Glue databases to create, as name => description."
  type        = map(string)
}

variable "raw_table" {
  description = "External JSON table over Hive-style S3 partitions, resolved with partition projection on batch_date."
  type = object({
    database         = string
    name             = string
    location         = string
    projection_start = string
    columns = list(object({
      name    = string
      type    = string
      comment = optional(string)
    }))
  })

  validation {
    condition     = endswith(var.raw_table.location, "/")
    error_message = "raw_table.location must end with a slash."
  }
}

variable "workgroups" {
  description = "Athena workgroups as name => { description, output_location }. Each enforces its configuration."
  type = map(object({
    description     = string
    output_location = string
  }))
}

variable "bytes_scanned_cutoff_per_query" {
  description = "Per-query scan ceiling in bytes, applied to every workgroup."
  type        = number
}

variable "force_destroy" {
  description = "Delete workgroups even when they hold saved queries or history."
  type        = bool
  default     = false
}
