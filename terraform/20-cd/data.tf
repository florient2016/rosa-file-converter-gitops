data "aws_caller_identity" "current" {}

data "terraform_remote_state" "infra" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "${var.environment}/10-infra/terraform.tfstate"
    region = var.aws_region
  }
}

# Created by "rosa create oidc-provider" when the cluster was installed.
data "aws_iam_openid_connect_provider" "rosa" {
  url = var.oidc_endpoint_url
}
