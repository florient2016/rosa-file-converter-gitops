locals {
  # Every name starts with the environment: dev-infra-postgres, prod-infra-conversions...
  name_prefix = "${var.environment}-infra"

  common_tags = {
    Environment = var.environment
    Application = var.app_name
    Stack       = "${var.environment}-infra"
    Owner       = var.owner
    Cluster     = var.cluster_name
    ManagedBy   = "terraform"
  }
}
