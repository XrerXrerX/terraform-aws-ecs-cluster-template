# ---------------------------------------------------------------------------
# Scaling helper Lambdas:
#   ecs_drain       - graceful instance drain on ASG scale-in (lifecycle hook)
#   scaling_monitor - scheduled watchdog for PENDING tasks / stuck DRAINING
# ---------------------------------------------------------------------------

data "archive_file" "ecs_drain" {
  type        = "zip"
  source_file = "${path.module}/lambdas/ecs_drain/index.py"
  output_path = "${path.module}/.build/ecs_drain.zip"
}

data "archive_file" "scaling_monitor" {
  type        = "zip"
  source_file = "${path.module}/lambdas/scaling_monitor/index.py"
  output_path = "${path.module}/.build/scaling_monitor.zip"
}

# ------------------------------ IAM ----------------------------------------
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda_scaling" {
  name               = "${local.name_prefix}-lambda-scaling"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "lambda_scaling" {
  statement {
    sid = "Logs"
    actions = [
      "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents",
    ]
    resources = ["arn:aws:logs:${var.aws_region}:${local.account_id}:*"]
  }
  statement {
    sid = "Ecs"
    actions = [
      "ecs:ListContainerInstances", "ecs:DescribeContainerInstances",
      "ecs:UpdateContainerInstancesState", "ecs:ListServices",
      "ecs:DescribeServices", "ecs:ListTasks", "ecs:DescribeTasks",
    ]
    resources = ["*"]
  }
  statement {
    sid = "Asg"
    actions = [
      "autoscaling:CompleteLifecycleAction",
      "autoscaling:RecordLifecycleActionHeartbeat",
      "autoscaling:DescribeAutoScalingGroups",
      "autoscaling:SetDesiredCapacity",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "Notify"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }
  statement {
    sid       = "SelfInvoke"
    actions   = ["lambda:InvokeFunction"]
    resources = ["arn:aws:lambda:${var.aws_region}:${local.account_id}:function:${local.name_prefix}-*"]
  }
}

resource "aws_iam_role_policy" "lambda_scaling" {
  name   = "${local.name_prefix}-lambda-scaling"
  role   = aws_iam_role.lambda_scaling.id
  policy = data.aws_iam_policy_document.lambda_scaling.json
}

# ------------------------------ Functions ----------------------------------
resource "aws_lambda_function" "ecs_drain" {
  function_name    = "${local.name_prefix}-ecs-drain"
  role             = aws_iam_role.lambda_scaling.arn
  handler          = "index.handler"
  runtime          = "python3.12"
  filename         = data.archive_file.ecs_drain.output_path
  source_code_hash = data.archive_file.ecs_drain.output_base64sha256
  timeout          = 300
  memory_size      = 128

  environment {
    variables = {
      CLUSTER_NAME  = aws_ecs_cluster.main.name
      SNS_TOPIC_ARN = aws_sns_topic.alerts.arn
    }
  }

  tags = { Name = "${local.name_prefix}-ecs-drain" }
}

resource "aws_lambda_function" "scaling_monitor" {
  function_name    = "${local.name_prefix}-scaling-monitor"
  role             = aws_iam_role.lambda_scaling.arn
  handler          = "index.handler"
  runtime          = "python3.12"
  filename         = data.archive_file.scaling_monitor.output_path
  source_code_hash = data.archive_file.scaling_monitor.output_base64sha256
  timeout          = 120
  memory_size      = 128

  environment {
    variables = {
      CLUSTER_NAME  = aws_ecs_cluster.main.name
      ASG_NAME      = aws_autoscaling_group.ecs.name
      SNS_TOPIC_ARN = aws_sns_topic.alerts.arn
      ASG_MAX_SIZE  = tostring(var.asg_max_size)
    }
  }

  tags = { Name = "${local.name_prefix}-scaling-monitor" }
}

# ------------------------------ Triggers -----------------------------------
# Drain: EventBridge rule matching the ASG termination lifecycle action.
resource "aws_cloudwatch_event_rule" "drain" {
  name        = "${local.name_prefix}-ecs-drain"
  description = "ASG instance terminating -> drain ECS tasks"

  event_pattern = jsonencode({
    source      = ["aws.autoscaling"]
    detail-type = ["EC2 Instance-terminate Lifecycle Action"]
    detail = {
      AutoScalingGroupName = [aws_autoscaling_group.ecs.name]
    }
  })
}

resource "aws_cloudwatch_event_target" "drain" {
  rule      = aws_cloudwatch_event_rule.drain.name
  target_id = "ecs-drain"
  arn       = aws_lambda_function.ecs_drain.arn
}

resource "aws_lambda_permission" "drain" {
  statement_id  = "AllowEventBridgeDrain"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ecs_drain.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.drain.arn
}

# Monitor: scheduled every 2 minutes.
resource "aws_cloudwatch_event_rule" "monitor" {
  name                = "${local.name_prefix}-scaling-monitor"
  description         = "Watchdog for PENDING tasks / stuck draining"
  schedule_expression = "rate(2 minutes)"
}

resource "aws_cloudwatch_event_target" "monitor" {
  rule      = aws_cloudwatch_event_rule.monitor.name
  target_id = "scaling-monitor"
  arn       = aws_lambda_function.scaling_monitor.arn
}

resource "aws_lambda_permission" "monitor" {
  statement_id  = "AllowEventBridgeMonitor"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.scaling_monitor.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.monitor.arn
}

# Alarm if either Lambda errors.
resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  for_each = {
    drain   = aws_lambda_function.ecs_drain.function_name
    monitor = aws_lambda_function.scaling_monitor.function_name
  }
  alarm_name          = "${local.name_prefix}-lambda-${each.key}-errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  alarm_description   = "Scaling Lambda ${each.key} is erroring"
  dimensions          = { FunctionName = each.value }
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  treat_missing_data  = "notBreaching"
}
