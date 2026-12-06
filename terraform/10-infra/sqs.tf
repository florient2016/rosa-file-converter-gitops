# The queue between the web front and the workers.
#   web front  -> SendMessage
#   workers    -> ReceiveMessage / ChangeMessageVisibility / DeleteMessage
# A message that fails queue_max_receives times goes to the dead letter queue
# (DLQ): nothing is lost, and an alert asks a human to look at it.

resource "aws_sqs_queue" "dlq" {
  name                      = "${local.name_prefix}-conversions-dlq"
  message_retention_seconds = 1209600 # 14 days, the maximum: time to investigate
  sqs_managed_sse_enabled   = true

  tags = {
    Name = "${local.name_prefix}-conversions-dlq"
  }
}

resource "aws_sqs_queue" "conversions" {
  name                       = "${local.name_prefix}-conversions"
  visibility_timeout_seconds = var.queue_visibility_timeout
  message_retention_seconds  = 86400 # 1 day: the browser stops waiting long before
  receive_wait_time_seconds  = 20    # long polling by default
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = var.queue_max_receives
  })

  tags = {
    Name = "${local.name_prefix}-conversions"
  }
}

# Only the main queue may send its failed messages to the DLQ.
resource "aws_sqs_queue_redrive_allow_policy" "dlq" {
  queue_url = aws_sqs_queue.dlq.id
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.conversions.arn]
  })
}

data "aws_iam_policy_document" "sqs_tls_only" {
  for_each = {
    conversions = aws_sqs_queue.conversions.arn
    dlq         = aws_sqs_queue.dlq.arn
  }
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["sqs:*"]
    resources = [each.value]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_sqs_queue_policy" "conversions" {
  queue_url = aws_sqs_queue.conversions.id
  policy    = data.aws_iam_policy_document.sqs_tls_only["conversions"].json
}

resource "aws_sqs_queue_policy" "dlq" {
  queue_url = aws_sqs_queue.dlq.id
  policy    = data.aws_iam_policy_document.sqs_tls_only["dlq"].json
}
