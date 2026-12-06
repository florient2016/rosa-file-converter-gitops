# Public entry point of the environment:
#   * a DNS name in your Route 53 zone, e.g. file-converter-dev.example.com,
#     pointing to the load balancer of the OpenShift router;
#   * an IAM role that cert-manager uses (DNS-01 challenge) to obtain a free
#     Let's Encrypt certificate for that name, renewed automatically.

locals {
  name_prefix = "${var.environment}-edge"
  oidc_host   = trimprefix(var.oidc_endpoint_url, "https://")

  common_tags = {
    Environment = var.environment
    Application = var.app_name
    Stack       = "${var.environment}-edge"
    Owner       = var.owner
    Cluster     = var.cluster_name
    ManagedBy   = "terraform"
  }
}

data "aws_route53_zone" "public" {
  name         = var.base_domain
  private_zone = false
}

data "aws_iam_openid_connect_provider" "rosa" {
  url = var.oidc_endpoint_url
}

# CNAME to the router load balancer (the *.apps domain of the cluster stays usable).
resource "aws_route53_record" "app" {
  zone_id = data.aws_route53_zone.public.zone_id
  name    = var.app_hostname
  type    = "CNAME"
  ttl     = 300
  records = [var.router_hostname]
}

# ---------------------------------------------------------------- cert-manager
# The Issuer of the environment (namespace <env>-app) asks cert-manager to use
# the service account cert-manager-route53: cert-manager requests a token for
# it and assumes this role. Nothing is configured on the cluster-wide operator.
data "aws_iam_policy_document" "cert_manager_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.rosa.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = ["system:serviceaccount:${var.environment}-app:cert-manager-route53"]
    }
  }
}

resource "aws_iam_role" "cert_manager" {
  name               = "${local.name_prefix}-cert-manager"
  assume_role_policy = data.aws_iam_policy_document.cert_manager_trust.json
}

# Only TXT records (the ACME challenge), only in this zone.
data "aws_iam_policy_document" "cert_manager" {
  statement {
    sid       = "GetChange"
    actions   = ["route53:GetChange"]
    resources = ["arn:aws:route53:::change/*"]
  }
  statement {
    sid       = "TxtRecordsInZone"
    actions   = ["route53:ChangeResourceRecordSets", "route53:ListResourceRecordSets"]
    resources = [data.aws_route53_zone.public.arn]
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["TXT"]
    }
  }
}

resource "aws_iam_role_policy" "cert_manager" {
  name   = "route53-dns01"
  role   = aws_iam_role.cert_manager.id
  policy = data.aws_iam_policy_document.cert_manager.json
}
