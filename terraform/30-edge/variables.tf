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

variable "oidc_endpoint_url" {
  description = "OIDC issuer of the ROSA HCP cluster."
  type        = string
}

variable "base_domain" {
  description = "Public Route 53 hosted zone you own, e.g. example.com."
  type        = string
}

variable "app_hostname" {
  description = "Public name of the application for this environment, e.g. file-converter-dev.example.com."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9.-]+$", var.app_hostname))
    error_message = "app_hostname must be a lower case DNS name."
  }
}

variable "router_hostname" {
  description = "DNS name of the load balancer of the default OpenShift router (read by scripts/35-edge.sh)."
  type        = string
}
