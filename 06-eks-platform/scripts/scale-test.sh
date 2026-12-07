#!/usr/bin/env bash
# Karpenter test: ask for more pods than the system nodes can hold and time
# how long Karpenter takes to launch a node and run them all; then remove
# them and time how long it takes to consolidate the empty node away.
# Usage: ./scripts/scale-test.sh [replicas]   (default 5, each asks for 1 vCPU)
set -euo pipefail
replicas=${1:-5}

cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata:
  name: inflate
spec:
  replicas: 0
  selector:
    matchLabels: { app: inflate }
  template:
    metadata:
      labels: { app: inflate }
    spec:
      # Only Karpenter-managed nodes, so the test can't be absorbed by the
      # system node group.
      nodeSelector:
        karpenter.sh/nodepool: default
      terminationGracePeriodSeconds: 0
      containers:
        - name: pause
          image: public.ecr.aws/eks-distro/kubernetes/pause:3.10
          resources:
            requests: { cpu: "1", memory: 256Mi }
YAML

echo "Scaling inflate to $replicas pods (1 vCPU each)..."
start=$(date +%s)
kubectl scale deployment inflate --replicas="$replicas" >/dev/null
kubectl rollout status deployment/inflate --timeout=10m
up=$(date +%s)
echo
kubectl get nodeclaims -o wide
echo "Scale-out: $replicas pods Running on new Karpenter capacity in $((up - start))s"

echo
echo "Scaling to 0 and waiting for Karpenter to remove the empty node(s)..."
kubectl scale deployment inflate --replicas=0 >/dev/null
start=$(date +%s)
kubectl wait --for=delete nodeclaims --all --timeout=10m
down=$(date +%s)
echo "Scale-in: Karpenter nodes removed $((down - start))s after the pods were (consolidateAfter = 1m)"
kubectl delete deployment inflate >/dev/null
