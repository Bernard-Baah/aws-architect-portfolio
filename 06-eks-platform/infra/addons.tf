# EKS managed add-ons. Without a pinned version EKS installs the default one
# for the cluster's Kubernetes version, and upgrades are a version bump here.

locals {
  # DaemonSets that every node needs before it can become Ready.
  addons_before_nodes = ["vpc-cni", "kube-proxy", "eks-pod-identity-agent"]
}

resource "aws_eks_addon" "before_nodes" {
  for_each = toset(local.addons_before_nodes)

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.value
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  # The VPC CNI enforces Kubernetes NetworkPolicies itself (eBPF on each
  # pod's interface), so tenant isolation needs no extra network add-on.
  configuration_values = each.value == "vpc-cni" ? jsonencode({ enableNetworkPolicy = "true" }) : null
}

# CoreDNS is a Deployment, so it can only go ACTIVE once nodes exist.
resource "aws_eks_addon" "coredns" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "coredns"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.system]
}
