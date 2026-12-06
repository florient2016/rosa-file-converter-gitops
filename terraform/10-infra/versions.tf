terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial configuration: bucket (<env>-tfstate-...), key (<env>/10-infra/...)
  # and region are passed by scripts/lib.sh with -backend-config.
  # use_lockfile enables the native S3 state locking (Terraform >= 1.10).
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.common_tags
  }
}
