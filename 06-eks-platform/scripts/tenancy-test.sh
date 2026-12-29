#!/usr/bin/env bash
# Phase 3: tries to break each tenant guardrail and expects to be stopped.
# Every check prints PASS or FAIL; the script exits non-zero if any fail.
# Usage: ./scripts/tenancy-test.sh       (cluster up, tenants synced)
set -uo pipefail
A=tenant-a
B=tenant-b
pass=0
fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }

# A pod that meets the "restricted" Pod Security level, for the network tests.
probe_overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"probe","image":"busybox:1.36","command":["sleep","600"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}}}]}}'

cleanup() {
  kubectl -n "$A" delete pod probe hog privileged --ignore-not-found --now >/dev/null 2>&1
  kubectl -n argocd delete application escape-attempt --ignore-not-found >/dev/null 2>&1
}
trap cleanup EXIT
cleanup

echo "1. RBAC: what a tenant-a developer may do"
can() { kubectl auth can-i "$@" --as=alice --as-group=tenant-a-devs 2>/dev/null; }
[ "$(can create deployments -n $A)" = yes ] && ok "can deploy in $A" || bad "can deploy in $A"
[ "$(can create deployments -n $B)" = no ] && ok "cannot deploy in $B" || bad "cannot deploy in $B"
[ "$(can get secrets -n $B)" = no ] && ok "cannot read $B's secrets" || bad "cannot read $B's secrets"
[ "$(can delete networkpolicies -n $A)" = no ] && ok "cannot delete its own network policy" || bad "cannot delete its own network policy"
[ "$(can patch resourcequotas -n $A)" = no ] && ok "cannot raise its own quota" || bad "cannot raise its own quota"
[ "$(can create namespaces)" = no ] && ok "cannot create namespaces" || bad "cannot create namespaces"

echo "2. Network: default deny between tenants"
kubectl -n "$A" run probe --image=busybox:1.36 --restart=Never --overrides="$probe_overrides" >/dev/null
kubectl -n "$A" wait pod/probe --for=condition=Ready --timeout=2m >/dev/null
if kubectl -n "$A" exec probe -- wget -qO- -T 5 http://storefront.$A.svc.cluster.local/ >/dev/null 2>&1; then
  ok "$A pod reaches $A's storefront"
else
  bad "$A pod reaches $A's storefront"
fi
start=$(date +%s)
if kubectl -n "$A" exec probe -- wget -qO- -T 5 http://catalog.$B.svc.cluster.local/ >/dev/null 2>&1; then
  bad "$A pod blocked from $B's catalog (it got through)"
else
  ok "$A pod blocked from $B's catalog (timed out after $(( $(date +%s) - start ))s)"
fi
if kubectl -n "$A" exec probe -- wget -qO- -T 5 http://checkip.amazonaws.com/ >/dev/null 2>&1; then
  bad "$A pod blocked from the internet (it got through)"
else
  ok "$A pod blocked from the internet"
fi

echo "3. Quota: a pod that would take tenant-a past its 1 vCPU share"
out=$(kubectl -n "$A" run hog --image=busybox:1.36 --restart=Never --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"hog","image":"busybox:1.36","command":["sleep","60"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"resources":{"requests":{"cpu":"950m","memory":"64Mi"},"limits":{"cpu":"950m","memory":"64Mi"}}}]}}' 2>&1)
# The storefront already requests 100m, so 950m more is over the 1 vCPU quota
# while still under the LimitRange's per-container max: this tests the quota.
echo "$out" | grep -qi "exceeded quota" \
  && ok "950m-CPU pod refused: $(echo "$out" | grep -oiE 'exceeded quota.*' | head -c 110)" \
  || bad "950m-CPU pod refused by the quota (got: $out)"

echo "4. Pod Security: a privileged pod"
out=$(kubectl -n "$A" run privileged --image=busybox:1.36 --restart=Never --overrides='{"spec":{"containers":[{"name":"privileged","image":"busybox:1.36","command":["sleep","60"],"securityContext":{"privileged":true}}]}}' 2>&1)
echo "$out" | grep -q "violates PodSecurity" \
  && ok "privileged pod refused by Pod Security (restricted)" \
  || bad "privileged pod refused (got: $out)"

echo "5. Argo CD: a tenant-a app aimed at tenant-b"
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: escape-attempt
  namespace: argocd
spec:
  project: tenant-a
  source:
    repoURL: https://github.com/Bernard-Baah/aws-architect-portfolio.git
    targetRevision: main
    path: 06-eks-platform/apps/storefront
  destination:
    server: https://kubernetes.default.svc
    namespace: $B
YAML
msg=""
for _ in $(seq 1 20); do
  msg=$(kubectl -n argocd get application escape-attempt -o jsonpath='{.status.conditions[*].message}' 2>/dev/null)
  [ -n "$msg" ] && break
  sleep 3
done
echo "$msg" | grep -qiE "not permitted|do not match any of the allowed destinations" \
  && ok "Argo CD refused it: $(echo "$msg" | head -c 120)" \
  || bad "Argo CD refused it (got: ${msg:-no condition})"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
