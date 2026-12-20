variable "state_bucket_name" {
  description = "Terraform state bucket (read for the landing zone's account IDs)"
  type        = string
}

variable "region" {
  description = "Region for the cluster (must be in the landing zone's region allow-list)"
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Cluster name and prefix for every resource"
  type        = string
  default     = "eks-platform"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version. Keep it in standard support (extended support bills $0.60/hr instead of $0.10/hr); check with: aws eks describe-cluster-versions --query 'clusterVersions[].[clusterVersion,status]'"
  type        = string
  default     = "1.36"
}

variable "vpc_cidr" {
  description = "VPC CIDR. Pods take VPC IPs (VPC CNI), so leave room."
  type        = string
  default     = "10.60.0.0/16"
}

variable "api_allowed_cidrs" {
  description = "Who can reach the public Kubernetes API endpoint (it still needs IAM auth). Set to your own IP as x.x.x.x/32."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_instance_types" {
  description = "Instance types for the system node group. Several types make Spot capacity easier to get."
  type        = list(string)
  default     = ["t3.medium", "t3a.medium"]
}

variable "node_capacity_type" {
  description = "SPOT (about 70% cheaper, can be reclaimed) or ON_DEMAND"
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["SPOT", "ON_DEMAND"], var.node_capacity_type)
    error_message = "node_capacity_type must be SPOT or ON_DEMAND."
  }
}

variable "node_count" {
  description = "Desired and minimum node count (one per AZ, so losing a node or an AZ leaves the platform running)"
  type        = number
  default     = 2
}

variable "control_plane_log_retention_days" {
  description = "Retention for EKS control plane logs (api, audit, authenticator)"
  type        = number
  default     = 7
}

variable "karpenter_version" {
  description = "Karpenter chart version. Must support the cluster's Kubernetes version (1.36 needs >= 1.13; see karpenter.sh/docs/upgrading/compatibility)."
  type        = string
  default     = "1.15.3"
}

variable "karpenter_cpu_limit" {
  description = "Most vCPUs Karpenter may launch in total, a hard cap on what a runaway deployment can cost"
  type        = number
  default     = 8
}

variable "argocd_chart_version" {
  description = "argo-cd Helm chart version (10.20.x ships Argo CD v3.6)"
  type        = string
  default     = "10.20.9"
}

variable "gitops_repo_url" {
  description = "Git repository Argo CD deploys from (public, so no credentials)"
  type        = string
  default     = "https://github.com/Bernard-Baah/aws-architect-portfolio.git"
}

variable "gitops_revision" {
  description = "Branch Argo CD tracks. A merge to it is the deploy."
  type        = string
  default     = "main"
}
