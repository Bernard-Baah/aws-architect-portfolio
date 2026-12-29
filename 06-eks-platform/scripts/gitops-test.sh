#!/usr/bin/env bash
# Phase 2 tests for the storefront app (tenant-a), deployed by Argo CD from Git.
#
#   ./scripts/gitops-test.sh drift    Change the app by hand (scale to 0,
#                                     edit its page) and time how long Argo CD
#                                     takes to put it back the way Git says.
#   ./scripts/gitops-test.sh deploy   Run right after merging a change to
#                                     apps/storefront: times how long until the
#                                     merged commit is live, then shows the page.
set -euo pipefail
app=storefront
ns=tenant-a

argo() { kubectl -n argocd get application "$app" -o jsonpath="$1"; }
page() { kubectl -n "$ns" exec deploy/"$app" -- wget -qO- http://127.0.0.1:8080/ | sed -n 's:.*<h1>\(.*\)</h1>.*:\1:p;s:.*<p>\(version .*\)</p>.*:\1:p'; }

case "${1:-}" in
  drift)
    want=$(kubectl -n "$ns" get deploy "$app" -o jsonpath='{.spec.replicas}')
    echo "Before: $want replicas, page:"; page
    echo
    echo "Drifting by hand: scaling to 0 and rewriting the page..."
    start=$(date +%s)
    kubectl -n "$ns" scale deploy "$app" --replicas=0 >/dev/null
    kubectl -n "$ns" patch configmap "$app-page" --type=merge \
      -p '{"data":{"index.html":"<h1>edited by hand</h1>"}}' >/dev/null
    until [ "$(kubectl -n "$ns" get deploy "$app" -o jsonpath='{.status.readyReplicas}')" = "$want" ] \
      && kubectl -n "$ns" get configmap "$app-page" -o jsonpath='{.data.index\.html}' | grep -qv "edited by hand"; do
      sleep 1
    done
    end=$(date +%s)
    echo "After:  $want replicas ready again, page:"; page
    echo
    echo "Drift reverted by Argo CD self-heal in $((end - start))s"
    ;;

  deploy)
    target=$(git ls-remote https://github.com/Bernard-Baah/aws-architect-portfolio.git refs/heads/main | cut -f1)
    echo "Waiting for main @ ${target:0:7} to be live..."
    start=$(date +%s)
    until [ "$(argo '{.status.sync.revision}')" = "$target" ] \
      && [ "$(argo '{.status.sync.status}')" = "Synced" ] \
      && [ "$(argo '{.status.health.status}')" = "Healthy" ]; do
      sleep 2
    done
    kubectl -n "$ns" rollout status deploy/"$app" --timeout=5m >/dev/null
    end=$(date +%s)
    echo "Live in $((end - start))s after this script started (Argo CD polls Git about every 60-70s)."
    echo "Page now serves:"; page
    ;;

  *)
    sed -n '2,10p' "$0"; exit 1 ;;
esac
