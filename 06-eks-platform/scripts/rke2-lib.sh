# Shared by the rke2-*.sh scripts: run a script on the RKE2 node through SSM
# Run Command and print its output. No SSH, no open ports, no plugin needed.
# shellcheck shell=bash

rke2_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../rke2" && pwd)"
profile=lz-dev

rke2_target() {
  instance=$(terraform -chdir="$rke2_dir" output -raw instance_id)
  region=$(terraform -chdir="$rke2_dir" output -raw region)
}

# on_node "what it does" timeout_seconds <<'SCRIPT' ... SCRIPT
# The script runs as root with kubectl pointed at the cluster. It travels
# base64-encoded, so no quoting survives or breaks on the way.
on_node() {
  local what=$1 timeout=$2 body b64 id status
  body="export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH=\$PATH:/usr/local/bin
$(cat)"
  b64=$(printf '%s' "$body" | base64 | tr -d '\n')
  id=$(aws ssm send-command --profile "$profile" --region "$region" --instance-ids "$instance" \
    --document-name AWS-RunShellScript --comment "$what" --timeout-seconds 600 \
    --parameters "{\"commands\":[\"echo $b64 | base64 -d | bash\"],\"executionTimeout\":[\"$timeout\"]}" \
    --query Command.CommandId --output text) || return 1
  while :; do
    status=$(aws ssm get-command-invocation --profile "$profile" --region "$region" \
      --command-id "$id" --instance-id "$instance" --query Status --output text 2>/dev/null || echo Pending)
    case $status in Pending | InProgress | Delayed) sleep 5 ;; *) break ;; esac
  done
  aws ssm get-command-invocation --profile "$profile" --region "$region" \
    --command-id "$id" --instance-id "$instance" --query StandardOutputContent --output text
  if [ "$status" != Success ]; then
    echo "--- on the node: $status. Error output:"
    aws ssm get-command-invocation --profile "$profile" --region "$region" \
      --command-id "$id" --instance-id "$instance" --query StandardErrorContent --output text | tail -20
    return 1
  fi
}
