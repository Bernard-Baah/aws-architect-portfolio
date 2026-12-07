#!/usr/bin/env bash
# Destroys the cluster after a session. EKS bills ~$0.10/hr for the control
# plane plus the NAT gateway and nodes, so nothing is left running.
# Usage: ./scripts/down.sh          (run from 06-eks-platform/)
set -euo pipefail
cd "$(dirname "$0")/../infra"

# Load balancers created by Kubernetes (Service type LoadBalancer) are not in
# Terraform state and would block the VPC from deleting. Later phases add
# them, so remove them first.
if kubectl get svc -A >/dev/null 2>&1; then
  # kubectl's own jsonpath, so no jq is needed on the laptop.
  kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
    | while read -r ns svc; do [ -n "$svc" ] && kubectl -n "$ns" delete svc "$svc"; done
fi

# Nodes Karpenter launched aren't in Terraform state either; they'd keep the
# subnets and security group busy. Deleting the NodePool drains and
# terminates them before Terraform removes Karpenter itself.
# Then delete the EC2NodeClass while Karpenter still has the cluster, its
# network and its IAM: its finalizer deletes the instance profile Karpenter
# created. Left to `terraform destroy`, that cleanup ran in parallel with the
# rest of the teardown, timed out, and left the profile behind.
if kubectl get nodepools >/dev/null 2>&1; then
  kubectl delete nodepools --all --wait=true
  kubectl wait --for=delete nodeclaims --all --timeout=10m || true
  kubectl delete ec2nodeclasses --all --wait=true --timeout=5m
fi

terraform destroy
