# Same network module as Projects 01 and 03: public subnets for load
# balancers, private "app" subnets for the nodes behind one NAT gateway.
# One NAT keeps a lab cheap (single-AZ dependency for outbound traffic only).

module "network" {
  source = "../../modules/network"

  name               = var.name
  vpc_cidr           = var.vpc_cidr
  az_count           = local.az_count
  enable_nat_gateway = true
  single_nat_gateway = true
}

locals {
  az_count = 2
}

# Tags the AWS Load Balancer Controller (and, later, Karpenter) use to find
# subnets. Added here so the shared module stays EKS-agnostic. count (not
# for_each) because subnet IDs are unknown until apply.
resource "aws_ec2_tag" "public_elb" {
  count = local.az_count

  resource_id = module.network.public_subnet_ids[count.index]
  key         = "kubernetes.io/role/elb"
  value       = "1"
}

resource "aws_ec2_tag" "private_internal_elb" {
  count = local.az_count

  resource_id = module.network.app_subnet_ids[count.index]
  key         = "kubernetes.io/role/internal-elb"
  value       = "1"
}

resource "aws_ec2_tag" "private_discovery" {
  count = local.az_count

  resource_id = module.network.app_subnet_ids[count.index]
  key         = "karpenter.sh/discovery"
  value       = var.name
}
