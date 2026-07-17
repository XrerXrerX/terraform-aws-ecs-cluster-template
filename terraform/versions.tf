# ---------------------------------------------------------------------------
# Terraform & provider version constraints
# ---------------------------------------------------------------------------
terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # ---------------------------------------------------------------------------
  # Remote state (recommended for production).
  # Create the bucket + DynamoDB lock table ONCE (see README "Bootstrap"),
  # then uncomment and run `terraform init -migrate-state`.
  # ---------------------------------------------------------------------------
  # backend "s3" {
  #   bucket         = "remohires-tfstate-prod"
  #   key            = "prod/terraform.tfstate"
  #   region         = "ap-southeast-1"
  #   dynamodb_table = "remohires-tflock-prod"
  #   encrypt        = true
  # }
}
