variable "state_bucket_name" {
  description = "S3 bucket holding Terraform state (from 00-bootstrap)."
  type        = string
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Name prefix for every resource."
  type        = string
  default     = "rke2-platform"
}

variable "vpc_cidr" {
  description = "CIDR for the RKE2 VPC (EKS uses 10.60.0.0/16)."
  type        = string
  default     = "10.61.0.0/16"
}

variable "instance_type" {
  description = "One node runs everything EKS spreads over several: 4 vCPU, 16 GiB."
  type        = string
  default     = "t3.xlarge"
}

variable "rke2_version" {
  description = "RKE2 release. v1.36.8 matches the EKS cluster's Kubernetes version."
  type        = string
  default     = "v1.36.8+rke2r1"
}

variable "helm_version" {
  description = "Helm release used on the node to install Argo CD."
  type        = string
  default     = "v3.22.2"
}

variable "argocd_chart_version" {
  description = "argo-cd chart version; the same one infra/variables.tf pins for EKS."
  type        = string
  default     = "10.20.9"
}

variable "gitops_repo_url" {
  description = "Git repo Argo CD deploys from: the same one EKS uses."
  type        = string
  default     = "https://github.com/Bernard-Baah/aws-architect-portfolio.git"
}

variable "gitops_revision" {
  description = "Branch Argo CD follows."
  type        = string
  default     = "main"
}
