#!/usr/bin/env bash
# Deletes the RKE2 node and its network. Nothing in the cluster creates AWS
# resources (no load balancers, no volumes), so a plain destroy is complete.
# Usage: ./scripts/rke2-down.sh         (run from 06-eks-platform/)
set -euo pipefail
if [ -z "${UNDER_CAFFEINATE:-}" ] && command -v caffeinate >/dev/null; then
  UNDER_CAFFEINATE=1 exec caffeinate -dims "$0" "$@"
fi
cd "$(dirname "$0")/../rke2"
terraform destroy
