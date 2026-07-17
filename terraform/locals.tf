data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  name_prefix = "${var.project}-${var.environment}"
  account_id  = data.aws_caller_identity.current.account_id
  region      = var.aws_region

  # Fully-qualified domain names per service.
  fqdn = {
    frontend         = var.subdomains.frontend == "" ? var.root_domain : "${var.subdomains.frontend}.${var.root_domain}"
    frontend_www     = "www.${var.root_domain}"
    backend          = "${var.subdomains.backend}.${var.root_domain}"
    ai_interview     = "${var.subdomains.ai_interview}.${var.root_domain}"
    ai_interview_api = "${var.subdomains.ai_interview_api}.${var.root_domain}"
    ai_grading       = "${var.subdomains.ai_grading}.${var.root_domain}"
  }

  # Subject Alternative Names for the ACM cert. The apex (root_domain) is the
  # cert's domain_name, so it is intentionally excluded here to avoid a
  # perpetual diff (ACM lists domain_name automatically).
  cert_sans = distinct([
    local.fqdn.frontend_www,
    local.fqdn.backend,
    local.fqdn.ai_interview,
    local.fqdn.ai_interview_api,
    local.fqdn.ai_grading,
  ])

  # Effective image tag per service.
  tags = {
    frontend     = coalesce(var.service_image_tags.frontend, var.image_tag)
    backend      = coalesce(var.service_image_tags.backend, var.image_tag)
    ai_grading   = coalesce(var.service_image_tags.ai_grading, var.image_tag)
    ai_interview = coalesce(var.service_image_tags.ai_interview, var.image_tag)
  }
}
