# EKS control plane. Access uses EKS access entries (IAM -> Kubernetes RBAC
# managed through the EKS API), not the old aws-auth ConfigMap.

resource "aws_cloudwatch_log_group" "cluster" {
  # EKS writes to exactly this name; creating it first sets the retention.
  name              = "/aws/eks/${var.name}/cluster"
  retention_in_days = var.control_plane_log_retention_days
}

resource "aws_iam_role" "cluster" {
  name = "${var.name}-cluster"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  name     = var.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  # Who can sign in: whoever creates the cluster (Terraform's assumed admin
  # role) is made a cluster admin; everyone else needs an access entry.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  # Install VPC CNI, kube-proxy and CoreDNS as EKS managed add-ons below
  # instead of the unmanaged copies EKS would otherwise bootstrap.
  bootstrap_self_managed_addons = false

  vpc_config {
    subnet_ids              = module.network.app_subnet_ids
    endpoint_private_access = true # nodes reach the API inside the VPC
    endpoint_public_access  = true # kubectl from a laptop, IAM-authenticated
    public_access_cidrs     = var.api_allowed_cidrs
  }

  enabled_cluster_log_types = ["api", "audit", "authenticator"]

  upgrade_policy {
    # STANDARD: EKS upgrades the control plane instead of silently moving
    # it to extended support (6x the hourly price).
    support_type = "STANDARD"
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster,
    aws_cloudwatch_log_group.cluster,
  ]
}
