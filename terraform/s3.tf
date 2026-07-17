# ---------------------------------------------------------------------------
# S3 buckets
#   uploads         - Laravel private uploads (candidate docs, images, etc.)
#   interview_media - AI interview video recordings
#   alb_logs        - ALB access logs
# ---------------------------------------------------------------------------
resource "random_id" "bucket_suffix" {
  byte_length = 3
}

locals {
  uploads_bucket   = "${local.name_prefix}-uploads-${random_id.bucket_suffix.hex}"
  interview_bucket = "${local.name_prefix}-interview-media-${random_id.bucket_suffix.hex}"
  alb_logs_bucket  = "${local.name_prefix}-alb-logs-${random_id.bucket_suffix.hex}"
}

# ------------------------------ uploads ------------------------------------
resource "aws_s3_bucket" "uploads" {
  bucket = local.uploads_bucket
  tags   = { Name = local.uploads_bucket }
}

resource "aws_s3_bucket_public_access_block" "uploads" {
  bucket                  = aws_s3_bucket.uploads.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "uploads" {
  bucket = aws_s3_bucket.uploads.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_cors_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id
  cors_rule {
    allowed_methods = ["GET", "PUT", "POST", "HEAD"]
    allowed_origins = ["https://${local.fqdn.frontend}", "https://${local.fqdn.frontend_www}"]
    allowed_headers = ["*"]
    max_age_seconds = 3000
  }
}

# --------------------------- interview media -------------------------------
resource "aws_s3_bucket" "interview_media" {
  bucket = local.interview_bucket
  tags   = { Name = local.interview_bucket }
}

resource "aws_s3_bucket_public_access_block" "interview_media" {
  bucket                  = aws_s3_bucket.interview_media.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "interview_media" {
  bucket = aws_s3_bucket.interview_media.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_cors_configuration" "interview_media" {
  bucket = aws_s3_bucket.interview_media.id
  cors_rule {
    allowed_methods = ["GET", "PUT", "POST", "HEAD"]
    allowed_origins = ["https://${local.fqdn.ai_interview}"]
    allowed_headers = ["*"]
    max_age_seconds = 3000
  }
}

# Interview recordings are large & transient — expire after 90 days.
resource "aws_s3_bucket_lifecycle_configuration" "interview_media" {
  bucket = aws_s3_bucket.interview_media.id
  rule {
    id     = "expire-recordings"
    status = "Enabled"
    filter { prefix = "sessions/" }
    expiration { days = 90 }
  }
}

# ------------------------------ ALB logs -----------------------------------
resource "aws_s3_bucket" "alb_logs" {
  bucket        = local.alb_logs_bucket
  force_destroy = true
  tags          = { Name = local.alb_logs_bucket }
}

resource "aws_s3_bucket_public_access_block" "alb_logs" {
  bucket                  = aws_s3_bucket.alb_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  rule {
    id     = "expire-logs"
    status = "Enabled"
    filter {}
    expiration { days = 30 }
  }
}

# ALB log delivery account differs per region; use the service principal policy.
data "aws_elb_service_account" "main" {}

data "aws_iam_policy_document" "alb_logs" {
  statement {
    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.main.arn]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.alb_logs.arn}/*"]
  }
  statement {
    principals {
      type        = "Service"
      identifiers = ["logdelivery.elasticloadbalancing.amazonaws.com"]
    }
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.alb_logs.arn}/*"]
  }
}

resource "aws_s3_bucket_policy" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  policy = data.aws_iam_policy_document.alb_logs.json
}
