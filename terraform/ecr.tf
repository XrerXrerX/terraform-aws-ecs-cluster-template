# ---------------------------------------------------------------------------
# ECR repositories (one per service image). CI/CD pushes here.
# ---------------------------------------------------------------------------
locals {
  ecr_repos = {
    frontend     = "${var.project}/frontend"
    backend      = "${var.project}/backend"
    ai_grading   = "${var.project}/ai-grading"
    ai_interview = "${var.project}/ai-interview"
  }
}

resource "aws_ecr_repository" "this" {
  for_each             = local.ecr_repos
  name                 = each.value
  image_tag_mutability = "MUTABLE"
  force_delete         = false

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = { Name = "${local.name_prefix}-ecr-${each.key}" }
}

# Keep only the last 20 images to control storage cost.
resource "aws_ecr_lifecycle_policy" "this" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep last 20 images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 20
      }
      action = { type = "expire" }
    }]
  })
}
