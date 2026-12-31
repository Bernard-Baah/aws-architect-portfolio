#!/usr/bin/env bash
# Phase 6b: is it the same platform? Runs on the RKE2 node, through SSM:
#   1. Same Git: Argo CD on RKE2 follows the same repo, path and commit as
#      EKS, with every app Synced and Healthy, and nothing changed locally.
#   2. The same tests as on EKS, unmodified: tenancy (Phase 3), policy
#      (Phase 5) and operator (Phase 6a).
# Usage: ./scripts/rke2-test.sh         (after rke2-up.sh)
set -uo pipefail
# shellcheck source=rke2-lib.sh
source "$(dirname "$0")/rke2-lib.sh"
rke2_target
results=$(mktemp)

run() { # title timeout <<script
  echo "===== $1"
  on_node "$1" "$2" | tee -a "$results"
}

run "1. Same Git, same apps, no changes" 300 <<'SCRIPT'
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }
cd /opt/platform && git pull -q
kubectl get nodes -o custom-columns=NODE:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,OS:.status.nodeInfo.osImage
kubectl -n argocd get applications \
  -o custom-columns=APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,PATH:.spec.source.path,COMMIT:.status.sync.revision
main=$(git ls-remote https://github.com/Bernard-Baah/aws-architect-portfolio.git refs/heads/main | cut -c1-40)
root=$(kubectl -n argocd get application root -o jsonpath='{.spec.source.path}' 2>/dev/null || true)
[ -z "$root" ] && root=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.spec.source.path}{"\n"}{end}' | grep -x '06-eks-platform/gitops/apps' | head -1)
[ "$root" = 06-eks-platform/gitops/apps ] && ok "root app follows 06-eks-platform/gitops/apps, as on EKS" || bad "root app path is '$root'"
not_ready=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{"\n"}{end}' | grep -v '=Synced/Healthy$' || true)
[ -z "$not_ready" ] && ok "every app Synced and Healthy" || bad "not Synced/Healthy: $not_ready"
stale=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.revision}{"\n"}{end}' | grep -v "=$main\$" | grep -v '=$' || true)
[ -z "$stale" ] && ok "every app at main's current commit ${main:0:7}" || bad "apps on another commit: $stale"
[ -z "$(git status --porcelain)" ] && ok "no local changes to the repo on the node" || bad "the node's copy of the repo was changed"
img=$(kubectl -n tenant-a get deploy storefront -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$img" = nginx/nginx-unprivileged:1.30.9-alpine ] && ok "storefront runs the same image as on EKS ($img)" || bad "storefront image is $img"
echo; echo "$pass passed, $fail failed"
SCRIPT

for t in tenancy-test policy-test operator-test; do
  run "2. $t.sh, unchanged" 900 <<SCRIPT
cd /opt/platform/06-eks-platform && git pull -q && ./scripts/$t.sh
SCRIPT
done

echo
echo "===== Summary"
total_pass=$(grep -Eo '^[0-9]+ passed' "$results" | awk '{s+=$1} END {print s+0}')
total_fail=$(grep -Eo '[0-9]+ failed' "$results" | awk '{s+=$1} END {print s+0}')
echo "On RKE2: $total_pass passed, $total_fail failed (4 runs)"
rm -f "$results"
[ "$total_fail" -eq 0 ]
