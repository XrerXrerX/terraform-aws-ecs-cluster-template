# ---------------------------------------------------------------------------
# SES bounce/complaint handling (no Lambda):
#   - Dedicated SNS topic for SES bounce & complaint events -> email to ops.
#   - Domain identity publishes Bounce & Complaint notifications to that topic.
#   - Account-level suppression auto-skips addresses that hard-bounce/complain.
#
# The domain identity (your-email.com) is verified out-of-band (SES console);
# aws_ses_identity_notification_topic references it by name (no import needed).
# ---------------------------------------------------------------------------

resource "aws_sns_topic" "ses_events" {
  name = "${local.name_prefix}-ses-events"
  tags = { Name = "${local.name_prefix}-ses-events" }
}

resource "aws_sns_topic_subscription" "ses_events_email" {
  for_each  = toset(var.alert_emails)
  topic_arn = aws_sns_topic.ses_events.arn
  protocol  = "email"
  endpoint  = each.value
}

# Allow the SES service to publish bounce/complaint notifications to the topic.
data "aws_iam_policy_document" "ses_events" {
  statement {
    sid     = "AllowSESPublish"
    actions = ["sns:Publish"]
    principals {
      type        = "Service"
      identifiers = ["ses.amazonaws.com"]
    }
    resources = [aws_sns_topic.ses_events.arn]
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "ses_events" {
  arn    = aws_sns_topic.ses_events.arn
  policy = data.aws_iam_policy_document.ses_events.json
}

# Route Bounce & Complaint notifications from the verified domain to SNS.
resource "aws_ses_identity_notification_topic" "bounce" {
  identity                 = var.root_domain
  notification_type        = "Bounce"
  topic_arn                = aws_sns_topic.ses_events.arn
  include_original_headers = true
}

resource "aws_ses_identity_notification_topic" "complaint" {
  identity                 = var.root_domain
  notification_type        = "Complaint"
  topic_arn                = aws_sns_topic.ses_events.arn
  include_original_headers = true
}

# Account-level suppression: SES automatically skips sending to addresses that
# have hard-bounced or complained (protects sender reputation).
resource "aws_sesv2_account_suppression_attributes" "main" {
  suppressed_reasons = ["BOUNCE", "COMPLAINT"]
}
