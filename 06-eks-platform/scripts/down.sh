#!/usr/bin/env bash
# Destroys the cluster after a session. EKS bills ~$0.10/hr for the control
# plane plus the NAT gateway and nodes, so nothing is left running.
# Usage: ./scripts/down.sh          (run from 06-eks-platform/)
set -euo pipefail
# Keep the Mac awake for the whole run: a sleeping laptop drops Wi-Fi and
# the AWS session mid-apply, which leaves a stale state lock behind.
if [ -z "${UNDER_CAFFEINATE:-}" ] && command -v caffeinate >/dev/null; then
  UNDER_CAFFEINATE=1 exec caffeinate -dims "$0" "$@"
fi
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

# Leftovers EKS and the VPC CNI normally clean up themselves, but that can
# be cut short (a network drop mid-teardown left both behind once). They
# aren't in Terraform state, and they block the subnet and VPC deletes.
cleanup_leftovers() {
  local vpc=$1 region=$2
  [ -n "$vpc" ] || return 0
  echo "Removing leftovers in $vpc that block the network teardown..."
  for eni in $(aws ec2 describe-network-interfaces --profile lz-dev --region "$region" \
      --filters Name=vpc-id,Values="$vpc" Name=status,Values=available \
      --query 'NetworkInterfaces[].NetworkInterfaceId' --output text); do
    echo "  detached network interface $eni"
    aws ec2 delete-network-interface --profile lz-dev --region "$region" --network-interface-id "$eni"
  done
  for sg in $(aws ec2 describe-security-groups --profile lz-dev --region "$region" \
      --filters Name=vpc-id,Values="$vpc" Name=group-name,Values='eks-cluster-sg-*' \
      --query 'SecurityGroups[].GroupId' --output text); do
    echo "  EKS cluster security group $sg"
    aws ec2 delete-security-group --profile lz-dev --region "$region" --group-id "$sg"
  done
}

vpc=$(terraform output -raw vpc_id 2>/dev/null || true)
region=$(terraform output -raw kubeconfig_command 2>/dev/null | sed -n 's/.*--region \([^ ]*\).*/\1/p')
region=${region:-us-east-1}

if ! terraform destroy; then
  echo "terraform destroy stopped; cleaning up and trying once more."
  cleanup_leftovers "$vpc" "$region"
  terraform destroy
fi
