terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }

  # Partial config: pass the bucket at init time.
  #   terraform init -backend-config="bucket=bernard-tfstate-40b007"
  backend "s3" {
    key          = "06-eks-platform/infra/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
  }
}

# Account IDs and the admin role name come from the landing zone, so nothing
# account-specific is hard-coded here.
data "terraform_remote_state" "org" {
  backend = "s3"

  config = {
    bucket = var.state_bucket_name
    key    = "04-landing-zone/organization/terraform.tfstate"
    region = "us-east-1"
  }
}

# The cluster is a workload, so it lives in the landing zone's dev account
# (never the management account), reached through the org admin role.
provider "aws" {
  region = var.region

  assume_role {
    role_arn     = "arn:aws:iam::${data.terraform_remote_state.org.outputs.account_ids["dev"]}:role/${data.terraform_remote_state.org.outputs.admin_role_name}"
    session_name = "terraform-eks-platform"
  }

  default_tags {
    tags = {
      Project   = "eks-platform"
      Owner     = "bernard"
      ManagedBy = "terraform"
    }
  }
}

# Helm talks to the cluster with a short-lived token for the same assumed
# admin role Terraform uses (the cluster creator), so no kubeconfig is needed.
data "aws_eks_cluster_auth" "this" {
  name = aws_eks_cluster.this.name
}

provider "helm" {
  kubernetes = {
    host                   = aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(aws_eks_cluster.this.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.this.token
  }
}
