# ---------------------------------------------------------------------------
# SQS: main queue consumed by the Laravel queue worker + a dead-letter queue.
# QUEUE name must match SQS_QUEUE in the backend env ("your-project-name-prod").
# ---------------------------------------------------------------------------
resource "aws_sqs_queue" "dlq" {
  name                      = "${var.project}-${var.environment}-dlq"
  message_retention_seconds = 1209600 # 14 days
  tags                      = { Name = "${local.name_prefix}-dlq" }
}

resource "aws_sqs_queue" "main" {
  name = "${var.project}-${var.environment}"

  # queue:work --timeout=300 => visibility timeout must be >= 300s.
  visibility_timeout_seconds = 360
  message_retention_seconds  = 345600 # 4 days
  receive_wait_time_seconds  = 10     # long polling

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = 5
  })

  tags = { Name = "${local.name_prefix}-queue" }
}
