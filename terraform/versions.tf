terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
    }
  }

  # Partial backend: bucket, region and lock table come from
  # envs/<env>.backend.hcl so one root module serves both environments.
  #   terraform init -backend-config=envs/staging.backend.hcl
  backend "s3" {
    key     = "devops-task/app.tfstate"
    encrypt = true
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "devops-task"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
