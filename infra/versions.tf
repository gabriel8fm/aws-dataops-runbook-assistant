terraform {
  # 1.7+ for mock providers in `terraform test` (infra/tests/).
  required_version = ">= 1.7"

  # terraform-aws-modules/s3-bucket 5.x requires aws >= 6.44.
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.44"
    }
  }

  # Local state by default (gitignored). For shared use, configure an S3 backend
  # with native locking:
  # backend "s3" {
  #   bucket       = "<state-bucket>"
  #   key          = "runbook-assistant/terraform.tfstate"
  #   region       = "us-east-1"
  #   use_lockfile = true
  # }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = local.tags
  }
}
