#!/usr/bin/env bash
# Builds the cluster and times it from approval to "healthy": every node
# Ready, every managed add-on ACTIVE, CoreDNS answering from inside a pod.
# The timer starts after you approve the plan, so reading it isn't counted.
# Usage: ./scripts/up.sh            (run from 06-eks-platform/)
set -euo pipefail
# Keep the Mac awake for the whole run: a sleeping laptop drops Wi-Fi and
# the AWS session mid-apply, which leaves a stale state lock behind.
if [ -z "${UNDER_CAFFEINATE:-}" ] && command -v caffeinate >/dev/null; then
  UNDER_CAFFEINATE=1 exec caffeinate -dims "$0" "$@"
fi
cd "$(dirname "$0")/../infra"

terraform plan -out=up.tfplan
read -r -p "Apply this plan? Type 'yes': " answer
[ "$answer" = "yes" ] || { echo "Cancelled."; rm -f up.tfplan; exit 1; }

start=$(date +%s)
terraform apply up.tfplan
rm -f up.tfplan
applied=$(date +%s)

name=$(terraform output -raw cluster_name)
region=$(terraform output -raw kubeconfig_command | sed -n 's/.*--region \([^ ]*\).*/\1/p')
eval "$(terraform output -raw kubeconfig_command)"

echo "Waiting for nodes and add-ons..."
kubectl wait --for=condition=Ready nodes --all --timeout=10m
for a in $(aws eks list-addons --cluster-name "$name" --region "$region" --profile lz-dev --query 'addons[]' --output text); do
  aws eks wait addon-active --cluster-name "$name" --addon-name "$a" --region "$region" --profile lz-dev
done
kubectl -n kube-system rollout status deployment/coredns --timeout=5m
kubectl -n kube-system rollout status deployment/karpenter --timeout=5m
kubectl get nodepool default >/dev/null && echo "Karpenter: controller ready, NodePool present"
kubectl -n argocd rollout status deployment/argocd-server --timeout=5m
echo "Waiting for Argo CD to sync the apps from Git..."
for app in tenants policy tenant-operator storefront catalog monitoring; do
  until kubectl -n argocd get application "$app" >/dev/null 2>&1; do sleep 5; done
  kubectl -n argocd wait application/"$app" --for=jsonpath='{.status.health.status}'=Healthy --timeout=10m
  # Healthy alone isn't enough: a resource that failed to apply leaves the
  # app Healthy but OutOfSync (that's how a broken quota went unnoticed).
  kubectl -n argocd wait application/"$app" --for=jsonpath='{.status.sync.status}'=Synced --timeout=5m
done
echo "Argo CD: tenants, policy, tenant-operator, storefront (tenant-a), catalog (tenant-b) and monitoring Synced from main and Healthy"

# DNS from inside the cluster proves CNI + CoreDNS + kube-proxy all work.
# The pod exits 0 only if the lookup succeeds.
kubectl delete pod dns-check --ignore-not-found >/dev/null
kubectl run dns-check --image=busybox:1.36 --restart=Never \
  -- nslookup kubernetes.default.svc.cluster.local >/dev/null
kubectl wait pod/dns-check --for=jsonpath='{.status.phase}'=Succeeded --timeout=2m
kubectl delete pod dns-check >/dev/null
echo "In-cluster DNS: OK"

end=$(date +%s)
echo
echo "terraform apply:      $(( (applied - start) / 60 ))m $(( (applied - start) % 60 ))s"
echo "apply -> healthy:     $(( (end - start) / 60 ))m $(( (end - start) % 60 ))s"
kubectl get nodes -o wide
