output "instance_id" {
  description = "The RKE2 node; scripts reach it through SSM."
  value       = aws_instance.node.id
}

output "region" {
  description = "Region of the node."
  value       = var.region
}

output "shell_command" {
  description = "Open a root shell on the node (needs the Session Manager plugin)."
  value       = "aws ssm start-session --target ${aws_instance.node.id} --region ${var.region} --profile lz-dev"
}
