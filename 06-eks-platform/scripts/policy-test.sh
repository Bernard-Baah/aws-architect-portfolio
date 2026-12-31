#!/usr/bin/env bash
# Phase 5: tries to deploy workloads that break each Kyverno policy, as a
# tenant-a developer, and expects each one to be refused at admission. Also
# checks that a compliant workload is admitted and that the running tenant
# apps pass every policy in Kyverno's background scan.
# Every check prints PASS or FAIL; the script exits non-zero if any fail.
# Usage: ./scripts/policy-test.sh       (cluster up, policy app synced)
set -uo pipefail
ns=tenant-a
pass=0
fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }

# A Deployment that meets every policy (and Pod Security "restricted").
# Each test changes one thing about it.
deployment() { # name image read_only probe label
  local name=$1 image=$2 ro=$3 probe=$4 label=$5 labels="{}" pod_labels probe_yaml=""
  pod_labels="{ policy-test: $name }"
  if [ "$label" = yes ]; then
    labels="{ app.kubernetes.io/name: $name }"
    pod_labels="{ policy-test: $name, app.kubernetes.io/name: $name }"
  fi
  [ "$probe" = yes ] && probe_yaml="readinessProbe: { httpGet: { path: /, port: 8080 } }"
  cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $name
  labels: $labels
spec:
  replicas: 1
  selector: { matchLabels: { policy-test: $name } }
  template:
    metadata:
      labels: $pod_labels
    spec:
      securityContext: { runAsNonRoot: true, runAsUser: 101, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: web
          image: $image
          $probe_yaml
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: $ro
            capabilities: { drop: [ALL] }
EOF
}
# --dry-run=server runs the full admission chain, Kyverno included, without
# creating anything.
try() { kubectl -n "$ns" apply --dry-run=server --as=alice --as-group=tenant-a-devs -f - 2>&1; }
# Fed with < <(...), not a pipe: a function at the end of a pipe runs in a
# subshell, so its PASS/FAIL counts would be lost (the first run said
# "4 passed" after 10 PASS lines).
expect_refused() { # description policy manifest-on-stdin
  local out; out=$(try)
  if echo "$out" | grep -q "denied the request" && echo "$out" | grep -q "$2"; then
    ok "$1 (refused by $2)"
  else
    bad "$1: expected $2 to refuse it, got: $(echo "$out" | head -3)"
  fi
}

good=nginx/nginx-unprivileged:1.30.9-alpine

echo "0. Waiting for the policies to be ready..."
kubectl wait clusterpolicy --all --for=condition=Ready --timeout=3m >/dev/null \
  || { echo "  Kyverno's policies aren't Ready. Is the policy app Healthy?"; exit 1; }
kubectl get clusterpolicy

echo "1. A compliant workload is admitted"
out=$(deployment good-app "$good" true yes yes | try)
echo "$out" | grep -q "created (server dry run)" && ok "compliant Deployment admitted" \
  || bad "compliant Deployment admitted: $(echo "$out" | head -3)"

echo "2. Images"
expect_refused ":latest tag" disallow-latest-tag < <(deployment latest-tag nginx/nginx-unprivileged:latest true yes yes)
expect_refused "no tag at all" disallow-latest-tag < <(deployment no-tag nginx/nginx-unprivileged true yes yes)
expect_refused "image from an unapproved registry" restrict-image-registries < <(deployment other-registry ghcr.io/example/app:1.0 true yes yes)

echo "3. Workload standards"
expect_refused "no readiness probe" require-workload-standards < <(deployment no-probe "$good" true no yes)
expect_refused "writable root filesystem" require-workload-standards < <(deployment writable-root "$good" false yes yes)
expect_refused "no app.kubernetes.io/name label" require-workload-standards < <(deployment no-label "$good" true yes no)

echo "4. A bare pod is checked too, not only Deployments"
# Meets Pod Security "restricted", so only the registry is wrong.
out=$(kubectl -n "$ns" run sneaky --image=ghcr.io/example/app:1.0 --restart=Never --dry-run=server \
  --as=alice --as-group=tenant-a-devs --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"sneaky","image":"ghcr.io/example/app:1.0","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' 2>&1)
echo "$out" | grep -q "restrict-image-registries" && ok "pod from an unapproved registry refused" \
  || bad "pod from an unapproved registry refused: $(echo "$out" | head -3)"

echo "5. The running tenant apps pass every policy (Kyverno background scan)"
for t in tenant-a tenant-b; do
  result=""
  for _ in $(seq 1 18); do # reports can take a minute or two after a fresh install
    result=$(kubectl -n "$t" get policyreports -o jsonpath='{range .items[*]}{.summary.pass} {.summary.fail}{"\n"}{end}' 2>/dev/null \
      | awk '{p+=$1; f+=$2} END {if (p+f > 0) print p, f}')
    [ -n "$result" ] && break
    sleep 10
  done
  set -- $result
  if [ -n "$result" ] && [ "${2:-1}" -eq 0 ]; then ok "$t: $1 policy checks passed, 0 failed"
  else bad "$t: policy report says '${result:-no report after 3 min}' (pass fail)"; fi
done

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
