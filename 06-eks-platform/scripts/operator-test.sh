#!/usr/bin/env bash
# Phase 6: onboard a tenant with one object, and check the operator builds,
# guards, repairs, updates and removes it.
#   1. Apply a Tenant (tenant-c) and time until it is Ready with every guardrail.
#   2. The new tenant is isolated like tenant-a and tenant-b (RBAC, Pod Security,
#      Kyverno), with no extra setup: the platform's rules find it by label.
#   3. Delete its quota by hand and time until the operator puts it back.
#   4. Raise its CPU quota in the Tenant and check the quota follows.
#   5. A Tenant aimed at an existing namespace (tenant-a) is refused.
#   6. Delete the Tenant and time until its namespace is gone.
# Every check prints PASS or FAIL; the script exits non-zero if any fail.
set -uo pipefail
T=tenant-c
pass=0
fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }
now() { date +%s; }
ready() { kubectl get tenant "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
reason() { kubectl get tenant "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null; }
wait_for() { # seconds command...  -> 0 when the command succeeds in time
  local limit=$1; shift
  local end=$(( $(now) + limit ))
  until "$@" >/dev/null 2>&1; do [ "$(now)" -ge "$end" ] && return 1; sleep 1; done
}

cleanup() {
  kubectl delete tenant "$T" tenant-a --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

echo "0. Is the operator running?"
kubectl -n tenant-operator rollout status deploy/tenant-operator --timeout=3m >/dev/null \
  || { echo "  The operator isn't ready:"; kubectl -n tenant-operator get pods; exit 1; }
kubectl delete tenant "$T" --ignore-not-found --wait=true >/dev/null 2>&1
wait_for 120 bash -c "! kubectl get namespace $T"

echo "1. Onboard $T with one object"
t0=$(now)
kubectl apply -f - >/dev/null <<EOF
apiVersion: platform.bernard.dev/v1alpha1
kind: Tenant
metadata:
  name: $T
spec:
  group: $T-devs
  quota: { cpu: "1", memory: 1Gi, memoryLimit: 2Gi, pods: "10" }
EOF
if wait_for 60 test "$(ready $T)" = True; then
  ok "$T Ready in $(( $(now) - t0 ))s"
else
  bad "$T not Ready after 60s (reason: $(reason $T))"
fi
missing=""
for obj in "namespace/$T" "-n $T resourcequota/tenant-quota" "-n $T limitrange/tenant-defaults" \
  "-n $T networkpolicy/default-deny" "-n $T networkpolicy/allow-same-tenant" "-n $T networkpolicy/allow-dns" \
  "-n $T networkpolicy/allow-monitoring" "-n $T role/tenant-developer" "-n $T rolebinding/tenant-developers" \
  "-n argocd appproject/$T"; do
  # shellcheck disable=SC2086
  kubectl get $obj >/dev/null 2>&1 || missing="$missing $obj"
done
[ -z "$missing" ] && ok "namespace + quota + limits + 4 network policies + role + binding + Argo CD project" \
  || bad "missing:$missing"
kubectl get tenant "$T"

echo "2. The new tenant is fenced in like the others"
can() { kubectl auth can-i "$@" --as=carol --as-group=$T-devs 2>/dev/null; }
[ "$(can create deployments -n $T)" = yes ] && ok "$T-devs can deploy in $T" || bad "$T-devs can deploy in $T"
[ "$(can create deployments -n tenant-a)" = no ] && ok "$T-devs cannot deploy in tenant-a" || bad "$T-devs cannot deploy in tenant-a"
out=$(kubectl -n "$T" run privileged --image=busybox:1.36 --restart=Never --dry-run=server \
  --overrides='{"spec":{"containers":[{"name":"p","image":"busybox:1.36","securityContext":{"privileged":true}}]}}' 2>&1)
echo "$out" | grep -q "violates PodSecurity" && ok "privileged pod refused by Pod Security" || bad "privileged pod refused: $out"
out=$(kubectl -n "$T" create deployment latest --image=nginx/nginx-unprivileged:latest --dry-run=server 2>&1)
echo "$out" | grep -q "disallow-latest-tag" && ok ":latest refused by Kyverno (found the namespace by its label)" \
  || bad ":latest refused by Kyverno: $(echo "$out" | head -2)"

echo "3. Drift: delete the quota by hand"
t0=$(now)
kubectl -n "$T" delete resourcequota tenant-quota >/dev/null
if wait_for 30 kubectl -n "$T" get resourcequota tenant-quota; then ok "quota put back in $(( $(now) - t0 ))s"
else bad "quota not put back within 30s"; fi

echo "4. Change: raise $T's CPU quota to 2"
kubectl patch tenant "$T" --type=merge -p '{"spec":{"quota":{"cpu":"2"}}}' >/dev/null
if wait_for 30 test "$(kubectl -n $T get resourcequota tenant-quota -o jsonpath='{.spec.hard.requests\.cpu}')" = 2; then
  ok "quota now requests.cpu=2"
else bad "quota still $(kubectl -n $T get resourcequota tenant-quota -o jsonpath='{.spec.hard.requests\.cpu}')"; fi

echo "5. A Tenant can't take over a namespace it didn't make"
kubectl apply -f - >/dev/null <<EOF
apiVersion: platform.bernard.dev/v1alpha1
kind: Tenant
metadata:
  name: tenant-a
spec:
  group: intruders
EOF
if wait_for 30 test "$(reason tenant-a)" = NamespaceTaken; then
  [ "$(kubectl -n tenant-a get rolebinding tenant-developers -o jsonpath='{.subjects[0].name}')" = tenant-a-devs ] \
    && ok "refused (NamespaceTaken); tenant-a's RBAC untouched" || bad "tenant-a's role binding was changed"
else bad "Tenant tenant-a reason is '$(reason tenant-a)', want NamespaceTaken"; fi
kubectl delete tenant tenant-a --wait=false >/dev/null
kubectl get namespace tenant-a >/dev/null 2>&1 && ok "tenant-a namespace still there after deleting that Tenant" \
  || bad "deleting the refused Tenant removed tenant-a's namespace"

echo "6. Offboard: delete the Tenant"
t0=$(now)
kubectl delete tenant "$T" --wait=false >/dev/null
if wait_for 180 bash -c "! kubectl get namespace $T && ! kubectl -n argocd get appproject $T"; then
  ok "namespace and Argo CD project gone in $(( $(now) - t0 ))s (garbage collection)"
else bad "namespace or project still there after 180s"; fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
