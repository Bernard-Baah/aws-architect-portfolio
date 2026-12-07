# Same network module as Projects 01 and 03: public subnets for load
# balancers, private "app" subnets for the nodes behind one NAT gateway.
# One NAT keeps a lab cheap (single-AZ dependency for outbound traffic only).
#
# The subnet tags the AWS Load Balancer Controller and Karpenter look for are
# passed into the module, so the subnet resources own their full tag set.
# (Phase 1 first added them as separate aws_ec2_tag resources; the module's
# subnets then stripped them on every apply and the tag resources put them
# back, a permanent two-way diff.)

module "network" {
  source = "../../modules/network"

  name               = var.name
  vpc_cidr           = var.vpc_cidr
  az_count           = 2
  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  app_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    "karpenter.sh/discovery"          = var.name
  }
}

# Forget the old tag resources without deleting the tags: the subnets above
# now set the same keys.
removed {
  from = aws_ec2_tag.public_elb

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_ec2_tag.private_internal_elb

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_ec2_tag.private_discovery

  lifecycle {
    destroy = false
  }
}
