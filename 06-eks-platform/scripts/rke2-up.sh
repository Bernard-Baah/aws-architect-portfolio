#!/usr/bin/env bash
# Builds the RKE2 node and times it from approval until Argo CD has every app
# from Git Synced and Healthy on it: the same apps, from the same Git path,
# as the EKS cluster.
# Usage: ./scripts/rke2-up.sh           (run from 06-eks-platform/)
set -euo pipefail
if [ -z "${UNDER_CAFFEINATE:-}" ] && command -v caffeinate >/dev/null; then
  UNDER_CAFFEINATE=1 exec caffeinate -dims "$0" "$@"
fi
# shellcheck source=rke2-lib.sh
source "$(dirname "$0")/rke2-lib.sh"
cd "$rke2_dir"

[ -f terraform.tfvars ] || cp example.tfvars terraform.tfvars
[ -d .terraform ] || terraform init -backend-config="bucket=bernard-tfstate-40b007"

terraform plan -out=up.tfplan
read -r -p "Apply this plan? Type 'yes': " answer
[ "$answer" = "yes" ] || { echo "Cancelled."; rm -f up.tfplan; exit 1; }

start=$(date +%s)
terraform apply up.tfplan
rm -f up.tfplan
applied=$(date +%s)
rke2_target

echo "Waiting for the node to check in with SSM..."
until [ "$(aws ssm describe-instance-information --profile "$profile" --region "$region" \
  --filters "Key=InstanceIds,Values=$instance" --query 'InstanceInformationList[0].PingStatus' --output text)" = Online ]; do
  sleep 10
done

echo "Waiting for RKE2, Argo CD, and every app from Git (about 10-15 min)..."
on_node "wait for bootstrap and apps" 2400 <<'SCRIPT'
set -e
until [ -f /var/lib/platform-bootstrapped ]; do
  if cloud-init status 2>/dev/null | grep -q error; then
    echo "Bootstrap failed. End of /var/log/platform-bootstrap.log:"; tail -40 /var/log/platform-bootstrap.log; exit 1
  fi
  sleep 10
done
echo "RKE2 and Argo CD installed."
kubectl get nodes -o wide
for app in tenants policy tenant-operator storefront catalog monitoring; do
  until kubectl -n argocd get application "$app" >/dev/null 2>&1; do sleep 5; done
  kubectl -n argocd wait application/"$app" --for=jsonpath='{.status.health.status}'=Healthy --timeout=15m
  kubectl -n argocd wait application/"$app" --for=jsonpath='{.status.sync.status}'=Synced --timeout=5m
done
kubectl -n argocd get applications
SCRIPT

healthy=$(date +%s)
echo
printf 'terraform apply:      %dm %02ds\n' $(((applied - start) / 60)) $(((applied - start) % 60))
printf 'apply -> all apps:    %dm %02ds\n' $(((healthy - start) / 60)) $(((healthy - start) % 60))
echo "Next: ./scripts/rke2-test.sh, then ./scripts/rke2-down.sh"
