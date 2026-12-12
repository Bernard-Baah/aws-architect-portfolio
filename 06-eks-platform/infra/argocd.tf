# Argo CD: the only path from Git to the cluster. Terraform installs Argo CD
# and one "root" Application; from then on, everything under gitops/apps in
# this repo is deployed by Argo CD from main, and live edits are reverted.

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version
  wait             = true

  values = [yamlencode({
    global = {
      # A platform service: keep it on the fixed system nodes, not on
      # Karpenter capacity that consolidation can remove.
      nodeSelector = { "kubernetes.io/os" = "linux", "node-role" = "system" }
    }
    configs = {
      cm = {
        # Check Git every ~minute instead of every 2-3. No webhook: Argo CD
        # is only reachable through port-forward, not from GitHub.
        "timeout.reconciliation"        = "60s"
        "timeout.reconciliation.jitter" = "10s"
      }
      params = {
        # The UI is reached through kubectl port-forward, which already
        # runs inside the IAM-authenticated API connection.
        "server.insecure" = true
      }
    }
    # Not needed yet: SSO (dex) arrives with tenant access in phase 3.
    dex           = { enabled = false }
    notifications = { enabled = false }
  })]

  depends_on = [
    aws_eks_addon.before_nodes,
    aws_eks_addon.coredns,
    module.network,
  ]
}

resource "helm_release" "argocd_root" {
  name      = "argocd-root"
  namespace = "argocd"
  chart     = "${path.module}/../charts/argocd-root"

  values = [yamlencode({
    repoURL        = var.gitops_repo_url
    targetRevision = var.gitops_revision
    path           = "06-eks-platform/gitops/apps"
  })]

  depends_on = [helm_release.argocd]
}
