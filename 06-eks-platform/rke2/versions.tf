terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
  }

  # Partial config: pass the bucket at init time.
  #   terraform init -backend-config="bucket=bernard-tfstate-40b007"
  backend "s3" {
    key          = "06-eks-platform/rke2/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
  }
}

# Account IDs and the admin role name come from the landing zone.
data "terraform_remote_state" "org" {
  backend = "s3"

  config = {
    bucket = var.state_bucket_name
    key    = "04-landing-zone/organization/terraform.tfstate"
    region = "us-east-1"
  }
}

# Same account and role as the EKS cluster: the landing zone's dev account.
provider "aws" {
  region = var.region

  assume_role {
    role_arn     = "arn:aws:iam::${data.terraform_remote_state.org.outputs.account_ids["dev"]}:role/${data.terraform_remote_state.org.outputs.admin_role_name}"
    session_name = "terraform-rke2-platform"
  }

  default_tags {
    tags = {
      Project   = "rke2-platform"
      Owner     = "bernard"
      ManagedBy = "terraform"
    }
  }
}
