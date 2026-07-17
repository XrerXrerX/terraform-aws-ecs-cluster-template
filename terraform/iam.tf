# ---------------------------------------------------------------------------
# IAM: ECS instance role, task execution role, per-service task roles.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# ------------------------- ECS EC2 instance role ---------------------------
resource "aws_iam_role" "ecs_instance" {
  name               = "${local.name_prefix}-ecs-instance-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "ecs_instance" {
  role       = aws_iam_role.ecs_instance.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

# SSM Session Manager (shell access without SSH / bastion).
resource "aws_iam_role_policy_attachment" "ecs_instance_ssm" {
  role       = aws_iam_role.ecs_instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ecs_instance" {
  name = "${local.name_prefix}-ecs-instance-profile"
  role = aws_iam_role.ecs_instance.name
}

# ------------------------- Task execution role -----------------------------
# Pulls images from ECR, writes logs, reads SSM secrets referenced by task defs.
resource "aws_iam_role" "task_execution" {
  name               = "${local.name_prefix}-task-execution-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "task_execution_managed" {
  role       = aws_iam_role.task_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "task_execution_secrets" {
  statement {
    sid     = "ReadSsmSecrets"
    actions = ["ssm:GetParameters", "ssm:GetParameter"]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${local.account_id}:parameter/${local.name_prefix}/*"
    ]
  }
  statement {
    sid       = "DecryptSecrets"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.secrets.arn]
  }
}

resource "aws_iam_role_policy" "task_execution_secrets" {
  name   = "${local.name_prefix}-task-exec-secrets"
  role   = aws_iam_role.task_execution.id
  policy = data.aws_iam_policy_document.task_execution_secrets.json
}

# ------------------------- Per-service task roles ---------------------------
# Each service gets a minimal task role. Backend + ai-interview touch S3/SQS/SES.
resource "aws_iam_role" "task" {
  for_each           = toset(["frontend", "backend", "ai_grading", "ai_interview"])
  name               = "${local.name_prefix}-${each.key}-task-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

# Backend: S3 uploads bucket + SQS + SES send.
data "aws_iam_policy_document" "backend_task" {
  statement {
    sid     = "S3Uploads"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
    resources = [
      aws_s3_bucket.uploads.arn,
      "${aws_s3_bucket.uploads.arn}/*",
    ]
  }
  statement {
    sid = "SQS"
    actions = [
      "sqs:SendMessage", "sqs:ReceiveMessage", "sqs:DeleteMessage",
      "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ChangeMessageVisibility",
    ]
    resources = [aws_sqs_queue.main.arn, aws_sqs_queue.dlq.arn]
  }
  statement {
    sid       = "SES"
    actions   = ["ses:SendEmail", "ses:SendRawEmail"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "backend_task" {
  name   = "${local.name_prefix}-backend-task-policy"
  role   = aws_iam_role.task["backend"].id
  policy = data.aws_iam_policy_document.backend_task.json
}

# ai-interview: S3 interview media bucket (note: app also uses static keys,
# but granting the role is defence-in-depth and future-proofs a code change).
data "aws_iam_policy_document" "ai_interview_task" {
  statement {
    sid     = "S3InterviewMedia"
    actions = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
    resources = [
      aws_s3_bucket.interview_media.arn,
      "${aws_s3_bucket.interview_media.arn}/*",
    ]
  }
}

resource "aws_iam_role_policy" "ai_interview_task" {
  name   = "${local.name_prefix}-ai-interview-task-policy"
  role   = aws_iam_role.task["ai_interview"].id
  policy = data.aws_iam_policy_document.ai_interview_task.json
}
