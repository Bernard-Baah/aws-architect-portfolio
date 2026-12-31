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

  # Shared with the RKE2 cluster (Phase 6b), so both run the same Argo CD.
  values = [file("${path.module}/../charts/argocd-values.yaml")]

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
