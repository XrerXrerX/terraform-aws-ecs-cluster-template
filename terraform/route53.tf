# ---------------------------------------------------------------------------
# Route53 hosted zone, ACM certificate (DNS-validated), and alias records
# pointing every service subdomain at the ALB.
# ---------------------------------------------------------------------------
resource "aws_route53_zone" "main" {
  count = var.create_route53_zone ? 1 : 0
  name  = var.root_domain
  tags  = { Name = var.root_domain }
}

data "aws_route53_zone" "main" {
  count        = var.create_route53_zone ? 0 : 1
  name         = var.root_domain
  private_zone = false
}

locals {
  zone_id = var.create_route53_zone ? aws_route53_zone.main[0].zone_id : data.aws_route53_zone.main[0].zone_id
}

# ------------------------------ ACM ----------------------------------------
resource "aws_acm_certificate" "main" {
  domain_name               = var.root_domain
  subject_alternative_names = local.cert_sans
  validation_method         = "DNS"

  lifecycle { create_before_destroy = true }
  tags = { Name = "${local.name_prefix}-cert" }
}

resource "aws_route53_record" "cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.main.domain_validation_options :
    dvo.domain_name => {
      name   = dvo.resource_record_name
      record = dvo.resource_record_value
      type   = dvo.resource_record_type
    }
  }

  zone_id         = local.zone_id
  name            = each.value.name
  type            = each.value.type
  ttl             = 60
  records         = [each.value.record]
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "main" {
  certificate_arn         = aws_acm_certificate.main.arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation : r.fqdn]
}

# ------------------------------ Alias records ------------------------------
locals {
  alias_records = toset([
    local.fqdn.frontend,
    local.fqdn.frontend_www,
    local.fqdn.backend,
    local.fqdn.ai_interview,
    local.fqdn.ai_interview_api,
    local.fqdn.ai_grading,
  ])
}

resource "aws_route53_record" "alias" {
  for_each = local.alias_records
  zone_id  = local.zone_id
  name     = each.value
  type     = "A"

  alias {
    name                   = aws_lb.main.dns_name
    zone_id                = aws_lb.main.zone_id
    evaluate_target_health = true
  }
}
