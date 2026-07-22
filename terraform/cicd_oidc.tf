# ---------------------------------------------------------------------------
# GitHub Actions OIDC -> AWS (keyless CI/CD). No long-lived AWS keys in GitHub.
#
# Two roles (each optional):
#   - github_deploy    : APP CI/CD (build image -> ECR -> update ECS). Narrow.
#   - github_terraform : INFRA CI/CD (terraform plan/apply). Broad (Administrator),
#                        locked down by GitHub Environment approval + repo sub.
#
# The OIDC provider is created once for the account. If you already have a
# GitHub OIDC provider, set github_oidc_provider_arn to reuse it.
# ---------------------------------------------------------------------------
variable "enable_github_oidc" {
  type        = bool
  default     = false
  description = "Create the app-deploy role (ECR push + ECS update)."
}

variable "github_repositories" {
  type        = list(string)
  default     = []
  description = "App repos allowed to assume the deploy role, e.g. [\"your-space-/your-project-name-backend\"]."
}

variable "enable_terraform_oidc" {
  type        = bool
  default     = false
  description = "Create the Terraform-CI role (broad perms) for the infra repo."
}

variable "terraform_repository" {
  type        = string
  default     = ""
  description = "Repo that holds this Terraform, e.g. \"your-space-/your-project-name-infra\"."
}

variable "github_oidc_provider_arn" {
  type        = string
  default     = ""
  description = "Reuse an existing GitHub OIDC provider ARN instead of creating one."
}

locals {
  need_oidc            = var.enable_github_oidc || var.enable_terraform_oidc
  create_oidc_provider = local.need_oidc && var.github_oidc_provider_arn == ""
  github_oidc_arn = var.github_oidc_provider_arn != "" ? var.github_oidc_provider_arn : (
    local.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : ""
  )
}

resource "aws_iam_openid_connect_provider" "github" {
  count           = local.create_oidc_provider ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

# ===========================================================================
# APP deploy role (ECR + ECS) — narrow
# ===========================================================================
data "aws_iam_policy_document" "github_assume" {
  count = var.enable_github_oidc ? 1 : 0
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [for r in var.github_repositories : "repo:${r}:*"]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  count              = var.enable_github_oidc ? 1 : 0
  name               = "${local.name_prefix}-github-deploy"
  assume_role_policy = data.aws_iam_policy_document.github_assume[0].json
}

data "aws_iam_policy_document" "github_deploy" {
  count = var.enable_github_oidc ? 1 : 0

  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "EcrPush"
    actions = [
      "ecr:BatchCheckLayerAvailability", "ecr:CompleteLayerUpload",
      "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart",
      "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
    ]
    resources = [for r in aws_ecr_repository.this : r.arn]
  }
  statement {
    sid = "EcsDeploy"
    actions = [
      "ecs:DescribeServices", "ecs:UpdateService",
      "ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition",
      "ecs:RunTask", "ecs:DescribeTasks", "ecs:ListTasks",
    ]
    resources = ["*"]
  }
  statement {
    sid     = "PassTaskRoles"
    actions = ["iam:PassRole"]
    resources = [
      aws_iam_role.task_execution.arn,
      aws_iam_role.task["frontend"].arn,
      aws_iam_role.task["backend"].arn,
      aws_iam_role.task["ai_grading"].arn,
      aws_iam_role.task["ai_interview"].arn,
    ]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  count  = var.enable_github_oidc ? 1 : 0
  name   = "${local.name_prefix}-github-deploy"
  role   = aws_iam_role.github_deploy[0].id
  policy = data.aws_iam_policy_document.github_deploy[0].json
}

output "github_deploy_role_arn" {
  value       = var.enable_github_oidc ? aws_iam_role.github_deploy[0].arn : null
  description = "Set as the AWS_DEPLOY_ROLE_ARN variable in each app repo."
}

# ===========================================================================
# TERRAFORM-CI role (plan/apply) — broad, gated by GitHub Environment approval
# ===========================================================================
data "aws_iam_policy_document" "github_terraform_assume" {
  count = var.enable_terraform_oidc ? 1 : 0
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Any workflow in the infra repo (PR plan + environment apply). Real control
    # over apply is the GitHub Environment "prod" required-reviewers gate.
    # Tighten if desired, e.g.:
    #   "repo:${var.terraform_repository}:pull_request"
    #   "repo:${var.terraform_repository}:environment:prod"
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.terraform_repository}:*"]
    }
  }
}

resource "aws_iam_role" "github_terraform" {
  count              = var.enable_terraform_oidc ? 1 : 0
  name               = "${local.name_prefix}-github-terraform"
  assume_role_policy = data.aws_iam_policy_document.github_terraform_assume[0].json
}

# Terraform here provisions IAM, VPC, RDS, etc., so the CI role needs broad
# permissions. It is locked down by: (1) OIDC sub restricted to the infra repo,
# (2) GitHub Environment "prod" required-reviewers gate before any apply.
resource "aws_iam_role_policy_attachment" "github_terraform_admin" {
  count      = var.enable_terraform_oidc ? 1 : 0
  role       = aws_iam_role.github_terraform[0].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

output "github_terraform_role_arn" {
  value       = var.enable_terraform_oidc ? aws_iam_role.github_terraform[0].arn : null
  description = "Set as the AWS_TF_ROLE_ARN variable in the infra repo."
}
