# Pod identities through the ROSA STS / OIDC integration. A service account
# annotated with eks.amazonaws.com/role-arn gets a projected token that the
# AWS SDK exchanges for temporary credentials. No access key anywhere.
#
# Least privilege: the web front and the workers have two different roles.
#   web    : write uploads/, read converted/, send to the queue
#   worker : read uploads/, write converted/, receive and delete from the queue

locals {
  oidc_subjects = {
    web      = "system:serviceaccount:${local.app_namespace}:${var.app_name}-web"
    worker   = "system:serviceaccount:${local.app_namespace}:${var.app_name}-worker"
    grafana  = "system:serviceaccount:${local.monitoring_namespace}:grafana-sa"
    pipeline = "system:serviceaccount:${local.cicd_namespace}:ci-builder"
  }
}

data "aws_iam_policy_document" "trust" {
  for_each = local.oidc_subjects
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.rosa.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = [each.value]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["openshift", "sts.amazonaws.com"]
    }
  }
}

# ---------------------------------------------------------------- web front
resource "aws_iam_role" "web" {
  name                 = "${local.name_prefix}-${var.app_name}-web"
  assume_role_policy   = data.aws_iam_policy_document.trust["web"].json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "web" {
  statement {
    sid       = "ReadDbSecret"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [local.infra.rds_master_secret_arn]
  }
  statement {
    sid       = "Bucket"
    actions   = ["s3:ListBucket"]
    resources = [local.infra.app_bucket_arn]
  }
  statement {
    sid       = "WriteUploads"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${local.infra.app_bucket_arn}/uploads/*"]
  }
  statement {
    sid       = "ReadResults"
    actions   = ["s3:GetObject"]
    resources = ["${local.infra.app_bucket_arn}/converted/*"]
  }
  statement {
    sid       = "SendToQueue"
    actions   = ["sqs:SendMessage", "sqs:GetQueueAttributes"]
    resources = [local.infra.queue_arn]
  }
  statement {
    sid       = "WatchDlq"
    actions   = ["sqs:GetQueueAttributes"]
    resources = [local.infra.dlq_arn]
  }
}

resource "aws_iam_role_policy" "web" {
  name   = "${var.app_name}-web-access"
  role   = aws_iam_role.web.id
  policy = data.aws_iam_policy_document.web.json
}

# ---------------------------------------------------------------- workers
resource "aws_iam_role" "worker" {
  name                 = "${local.name_prefix}-${var.app_name}-worker"
  assume_role_policy   = data.aws_iam_policy_document.trust["worker"].json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "worker" {
  statement {
    sid       = "ReadDbSecret"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [local.infra.rds_master_secret_arn]
  }
  statement {
    sid       = "ReadUploads"
    actions   = ["s3:GetObject"]
    resources = ["${local.infra.app_bucket_arn}/uploads/*"]
  }
  statement {
    sid       = "WriteResults"
    actions   = ["s3:PutObject"]
    resources = ["${local.infra.app_bucket_arn}/converted/*"]
  }
  statement {
    sid = "ConsumeQueue"
    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:ChangeMessageVisibility",
      "sqs:GetQueueAttributes",
    ]
    resources = [local.infra.queue_arn]
  }
}

resource "aws_iam_role_policy" "worker" {
  name   = "${var.app_name}-worker-access"
  role   = aws_iam_role.worker.id
  policy = data.aws_iam_policy_document.worker.json
}

# ---------------------------------------------------------------- Grafana (CloudWatch)
resource "aws_iam_role" "grafana" {
  name               = "${local.name_prefix}-grafana-cloudwatch"
  assume_role_policy = data.aws_iam_policy_document.trust["grafana"].json
}

data "aws_iam_policy_document" "grafana" {
  statement {
    sid = "CloudWatchRead"
    actions = [
      "cloudwatch:DescribeAlarmsForMetric",
      "cloudwatch:DescribeAlarmHistory",
      "cloudwatch:DescribeAlarms",
      "cloudwatch:ListMetrics",
      "cloudwatch:GetMetricData",
      "cloudwatch:GetInsightRuleReport",
      "logs:DescribeLogGroups",
      "logs:GetLogGroupFields",
      "logs:StartQuery",
      "logs:StopQuery",
      "logs:GetQueryResults",
      "logs:GetLogEvents",
      "ec2:DescribeTags",
      "ec2:DescribeInstances",
      "ec2:DescribeRegions",
      "tag:GetResources",
      "rds:DescribeDBInstances",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "grafana" {
  name   = "cloudwatch-read"
  role   = aws_iam_role.grafana.id
  policy = data.aws_iam_policy_document.grafana.json
}

# ---------------------------------------------------------------- CI pipeline (Tekton)
# Push to this environment's repository only, and read the scan results.
resource "aws_iam_role" "pipeline" {
  count              = var.ci_enabled ? 1 : 0
  name               = "${local.name_prefix}-pipeline"
  assume_role_policy = data.aws_iam_policy_document.trust["pipeline"].json
}

data "aws_iam_policy_document" "pipeline" {
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "PushAndScan"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
    ]
    resources = [aws_ecr_repository.app.arn]
  }
}

resource "aws_iam_role_policy" "pipeline" {
  count  = var.ci_enabled ? 1 : 0
  name   = "ecr-push-${var.environment}"
  role   = aws_iam_role.pipeline[0].id
  policy = data.aws_iam_policy_document.pipeline.json
}
