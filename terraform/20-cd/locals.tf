locals {
  name_prefix = "${var.environment}-cd"
  oidc_host   = trimprefix(var.oidc_endpoint_url, "https://")

  # OpenShift namespaces of this environment (same names as in deploy/).
  app_namespace        = "${var.environment}-app"
  monitoring_namespace = "${var.environment}-monitoring"
  cicd_namespace       = "${var.environment}-cicd"

  common_tags = {
    Environment = var.environment
    Application = var.app_name
    Stack       = "${var.environment}-cd"
    Owner       = var.owner
    Cluster     = var.cluster_name
    ManagedBy   = "terraform"
  }

  infra = data.terraform_remote_state.infra.outputs
}
