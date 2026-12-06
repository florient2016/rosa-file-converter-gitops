variable "environment" {
  description = "Environment name, used as prefix of every resource and in tags: dev, uat or prod."
  type        = string

  validation {
    condition     = contains(["dev", "uat", "prod"], var.environment)
    error_message = "environment must be dev, uat or prod."
  }
}

variable "app_name" {
  description = "Application name, used in names and in the Application tag."
  type        = string
  default     = "file-converter"
}

variable "owner" {
  description = "Owner tag value."
  type        = string
}

variable "aws_region" {
  description = "AWS region of the ROSA cluster."
  type        = string
}

variable "force_destroy" {
  description = "Allow terraform destroy to remove a non-empty state bucket (all versions)."
  type        = bool
  default     = true
}
