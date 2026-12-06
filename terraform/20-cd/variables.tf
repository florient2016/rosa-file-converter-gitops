variable "environment" {
  description = "Environment name, prefix of every resource: dev, uat or prod."
  type        = string

  validation {
    condition     = contains(["dev", "uat", "prod"], var.environment)
    error_message = "environment must be dev, uat or prod."
  }
}

variable "app_name" {
  type    = string
  default = "file-converter"
}

variable "owner" {
  type = string
}

variable "aws_region" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "state_bucket" {
  description = "State bucket of this environment (reads the 10-infra outputs)."
  type        = string
}

variable "oidc_endpoint_url" {
  description = "OIDC issuer of the ROSA HCP cluster, e.g. https://oidc.op1.openshiftapps.com/abc123."
  type        = string
}

variable "worker_role_arn" {
  description = "IAM role of the ROSA worker nodes (from rosa describe cluster)."
  type        = string
}

variable "attach_ecr_pull_to_worker_role" {
  description = "Attach AmazonEC2ContainerRegistryReadOnly to the worker role so the kubelet pulls from ECR without pull secret. With several environments on one cluster, only one of them may own this attachment."
  type        = bool
  default     = true
}

variable "ci_enabled" {
  description = "This environment runs the CI pipeline (build, test, scan, push): IAM role for Tekton."
  type        = bool
  default     = false
}

variable "ecr_keep_images" {
  description = "Number of tagged images kept in the ECR repository."
  type        = number
  default     = 30
}
