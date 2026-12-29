#!/usr/bin/env bash
# Phase 4 failure test: take tenant-a's storefront down and time how long the
# monitoring takes to notice, alert, and clear once the app is back.
#
#   1. Checks Prometheus sees the storefront as up.
#   2. Pauses Argo CD for the storefront (otherwise self-heal undoes the
#      outage in seconds), then scales it to 0 replicas.
#   3. Times: fault -> TenantAppDown firing in Prometheus -> received by
#      Alertmanager -> fast error-budget burn alert firing.
#   4. Unpauses Argo CD, which puts the app back from Git, and times how long
#      until TenantAppDown resolves.
#
# Watch it live in Grafana in a second terminal:
#   kubectl -n monitoring port-forward svc/grafana 3000:80
#   then open http://127.0.0.1:3000/d/tenant-slo
set -euo pipefail
app=storefront
ns=tenant-a
pause=argocd.argoproj.io/skip-reconcile

prom()  { kubectl get --raw "/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=$(enc "$1")"; }
alerts_am() { kubectl get --raw "/api/v1/namespaces/monitoring/services/kps-alertmanager:9093/proxy/api/v2/alerts?filter=$(enc "alertname=\"$1\"")"; }
enc()   { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/{/%7B/g' -e 's/}/%7D/g' -e 's/"/%22/g' \
            -e 's/=/%3D/g' -e 's/,/%2C/g' -e 's/\[/%5B/g' -e 's/\]/%5D/g' -e 's/(/%28/g' -e 's/)/%29/g' -e 's/+/%2B/g'; }
# Each check reads the answer into a variable first, so a failed API call
# counts as "no", never as a false "yes".
firing() {
  local out; out=$(prom "ALERTS{alertname=\"$1\",app=\"$app\",alertstate=\"firing\"}") || return 1
  case $out in *'"status":"success"'*'"result":[]'*) return 1 ;; *'"status":"success"'*) return 0 ;; *) return 1 ;; esac
}
cleared() {
  local out; out=$(prom "ALERTS{alertname=\"$1\",app=\"$app\",alertstate=\"firing\"}") || return 1
  case $out in *'"status":"success"'*'"result":[]'*) return 0 ;; *) return 1 ;; esac
}
up_now() {
  local out; out=$(prom "probe_success{job=\"tenant-apps\",app=\"$app\"}") || return 1
  case $out in *',"1"]'*) return 0 ;; *) return 1 ;; esac
}
in_am() {
  local out; out=$(alerts_am "$1") || return 1
  case $out in *"\"app\":\"$app\""*) return 0 ;; *) return 1 ;; esac
}
now()   { date +%s; }
stamp() { date -u +%H:%M:%S; }

restore() {
  kubectl -n argocd annotate application "$app" "$pause-" >/dev/null 2>&1 || true
}
trap restore EXIT

echo "1. Is Prometheus probing the $app?"
for _ in $(seq 1 24); do up_now && break; sleep 5; done
up_now || { echo "  Prometheus doesn't see $app as up after 2 min. Is the monitoring app Healthy?"; exit 1; }
echo "  yes: probe_success = 1"

echo "2. Outage: pausing Argo CD for $app, scaling it to 0"
kubectl -n argocd annotate application "$app" "$pause=true" --overwrite >/dev/null
t0=$(now); echo "  fault at $(stamp) UTC"
kubectl -n "$ns" scale deploy "$app" --replicas=0 >/dev/null
sleep 20
if [ "$(kubectl -n "$ns" get deploy "$app" -o jsonpath='{.spec.replicas}')" != "0" ]; then
  echo "  Argo CD put the replicas back despite the pause, so there's no outage to detect. Stopping."
  exit 1
fi

echo "3. Waiting for the alerts (up to 10 min)..."
t_down=""; t_am=""; t_burn=""
deadline=$(( t0 + 600 ))
while [ "$(now)" -lt "$deadline" ] && { [ -z "$t_down" ] || [ -z "$t_am" ] || [ -z "$t_burn" ]; }; do
  if [ -z "$t_down" ] && firing TenantAppDown; then
    t_down=$(now); echo "  $(stamp)  TenantAppDown firing in Prometheus        (+$((t_down - t0))s)"
  fi
  if [ -z "$t_am" ] && in_am TenantAppDown; then
    t_am=$(now); echo "  $(stamp)  TenantAppDown received by Alertmanager     (+$((t_am - t0))s)"
  fi
  if [ -z "$t_burn" ] && firing TenantAppErrorBudgetBurnFast; then
    t_burn=$(now); echo "  $(stamp)  TenantAppErrorBudgetBurnFast firing       (+$((t_burn - t0))s)"
  fi
  sleep 5
done
[ -n "$t_down" ] || { echo "  TenantAppDown never fired. Not healing, so you can look: kubectl -n monitoring get prometheusrule,probe"; trap - EXIT; exit 1; }

echo "4. Healing: unpausing Argo CD, which restores $app from Git"
restore
t_heal=$(now)
kubectl -n "$ns" rollout status deploy/"$app" --timeout=5m >/dev/null
t_ready=$(now); echo "  $(stamp)  $app ready again                         (+$((t_ready - t_heal))s after unpause)"
until cleared TenantAppDown; do sleep 5; done
t_res=$(now); echo "  $(stamp)  TenantAppDown resolved                      (+$((t_res - t_heal))s after unpause)"

echo
echo "Result"
echo "  Outage detected and alerted in $((t_down - t0))s (rule: down for 1 min, probes every 15 s)"
[ -n "$t_am" ]   && echo "  Alertmanager had it at +$((t_am - t0))s"
[ -n "$t_burn" ] && echo "  Error-budget fast-burn page at +$((t_burn - t0))s" \
                 || echo "  Error-budget fast-burn page didn't fire within 10 min"
echo "  Back up and alert cleared $((t_res - t_heal))s after Argo CD was unpaused"
echo "  (The burn alert clears by itself once the bad minutes leave its 5-minute window.)"
