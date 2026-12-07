# Karpenter: adds right-sized nodes when pods can't be scheduled and removes
# them when they're empty or underused. The managed "system" node group keeps
# running the add-ons and Karpenter itself; Karpenter only manages the nodes
# it launches. IAM follows the official v1.15 CloudFormation template, with
# the controller's AWS access through EKS Pod Identity (no IRSA, no keys).

locals {
  karpenter_namespace       = "kube-system"
  karpenter_service_account = "karpenter"
  partition                 = data.aws_partition.current.partition
  account_id                = data.aws_caller_identity.current.account_id
  cluster_arn               = aws_eks_cluster.this.arn
  ec2_arn                   = "arn:${local.partition}:ec2:${var.region}"
}

data "aws_partition" "current" {}
data "aws_caller_identity" "current" {}

# --- Interruption handling: Spot warnings, rebalance, health events --------

resource "aws_sqs_queue" "karpenter" {
  name                      = "${var.name}-karpenter"
  message_retention_seconds = 300
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue_policy" "karpenter" {
  queue_url = aws_sqs_queue.karpenter.url

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EventBridgeSend"
        Effect    = "Allow"
        Principal = { Service = ["events.amazonaws.com", "sqs.amazonaws.com"] }
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.karpenter.arn
      },
      {
        Sid       = "DenyHTTP"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:*"
        Resource  = aws_sqs_queue.karpenter.arn
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ]
  })
}

locals {
  karpenter_events = {
    health       = { source = ["aws.health"], "detail-type" = ["AWS Health Event"] }
    spot         = { source = ["aws.ec2"], "detail-type" = ["EC2 Spot Instance Interruption Warning"] }
    rebalance    = { source = ["aws.ec2"], "detail-type" = ["EC2 Instance Rebalance Recommendation"] }
    state-change = { source = ["aws.ec2"], "detail-type" = ["EC2 Instance State-change Notification"] }
    capacity-res = { source = ["aws.ec2"], "detail-type" = ["EC2 Capacity Reservation Instance Interruption Warning"] }
  }
}

resource "aws_cloudwatch_event_rule" "karpenter" {
  for_each = local.karpenter_events

  name          = "${var.name}-karpenter-${each.key}"
  event_pattern = jsonencode(each.value)
}

resource "aws_cloudwatch_event_target" "karpenter" {
  for_each = local.karpenter_events

  rule = aws_cloudwatch_event_rule.karpenter[each.key].name
  arn  = aws_sqs_queue.karpenter.arn
}

# --- Controller role (Pod Identity) -------------------------------------------

resource "aws_iam_role" "karpenter" {
  name = "${var.name}-karpenter-controller"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

locals {
  cluster_tag   = "kubernetes.io/cluster/${var.name}"
  owned_by_pool = { StringEquals = { "aws:ResourceTag/${local.cluster_tag}" = "owned" }, StringLike = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" } }
  request_tags = {
    StringEquals = {
      "aws:RequestTag/${local.cluster_tag}" = "owned"
      "aws:RequestTag/eks:eks-cluster-name" = var.name
    }
    StringLike = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
  }
  launched_resources = [for r in ["fleet", "instance", "volume", "network-interface", "launch-template", "spot-instances-request"] : "${local.ec2_arn}:*:${r}/*"]
  instance_profile   = "arn:${local.partition}:iam::${local.account_id}:instance-profile/*"

  karpenter_policies = {
    node-lifecycle = [
      {
        Sid      = "AllowScopedEC2InstanceAccessActions"
        Effect   = "Allow"
        Action   = ["ec2:RunInstances", "ec2:CreateFleet"]
        Resource = ["${local.ec2_arn}::image/*", "${local.ec2_arn}::snapshot/*", "${local.ec2_arn}:*:security-group/*", "${local.ec2_arn}:*:subnet/*", "${local.ec2_arn}:*:capacity-reservation/*", "${local.ec2_arn}:*:placement-group/*"]
      },
      {
        Sid       = "AllowScopedEC2LaunchTemplateAccessActions"
        Effect    = "Allow"
        Action    = ["ec2:RunInstances", "ec2:CreateFleet"]
        Resource  = "${local.ec2_arn}:*:launch-template/*"
        Condition = local.owned_by_pool
      },
      {
        Sid       = "AllowScopedEC2InstanceActionsWithTags"
        Effect    = "Allow"
        Action    = ["ec2:RunInstances", "ec2:CreateFleet", "ec2:CreateLaunchTemplate"]
        Resource  = local.launched_resources
        Condition = local.request_tags
      },
      {
        Sid      = "AllowScopedResourceCreationTagging"
        Effect   = "Allow"
        Action   = "ec2:CreateTags"
        Resource = local.launched_resources
        Condition = {
          StringEquals = merge(local.request_tags.StringEquals, { "ec2:CreateAction" = ["RunInstances", "CreateFleet", "CreateLaunchTemplate"] })
          StringLike   = local.request_tags.StringLike
        }
      },
      {
        Sid      = "AllowScopedResourceTagging"
        Effect   = "Allow"
        Action   = "ec2:CreateTags"
        Resource = "${local.ec2_arn}:*:instance/*"
        Condition = merge(local.owned_by_pool, {
          StringEqualsIfExists        = { "aws:RequestTag/eks:eks-cluster-name" = var.name }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["eks:eks-cluster-name", "karpenter.sh/nodeclaim", "Name"] }
        })
      },
      {
        Sid       = "AllowScopedDeletion"
        Effect    = "Allow"
        Action    = ["ec2:TerminateInstances", "ec2:RebootInstances", "ec2:DeleteLaunchTemplate"]
        Resource  = ["${local.ec2_arn}:*:instance/*", "${local.ec2_arn}:*:launch-template/*"]
        Condition = local.owned_by_pool
      },
    ]

    iam-integration = [
      {
        Sid       = "AllowPassingInstanceRole"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = aws_iam_role.node.arn
        Condition = { StringEquals = { "iam:PassedToService" = ["ec2.amazonaws.com", "ec2.amazonaws.com.cn"] } }
      },
      {
        Sid      = "AllowScopedInstanceProfileCreationActions"
        Effect   = "Allow"
        Action   = "iam:CreateInstanceProfile"
        Resource = local.instance_profile
        Condition = {
          StringEquals = {
            "aws:RequestTag/${local.cluster_tag}"          = "owned"
            "aws:RequestTag/eks:eks-cluster-name"          = var.name
            "aws:RequestTag/topology.kubernetes.io/region" = var.region
          }
          StringLike = { "aws:RequestTag/karpenter.k8s.aws/ec2nodeclass" = "*" }
        }
      },
      {
        Sid      = "AllowScopedInstanceProfileTagActions"
        Effect   = "Allow"
        Action   = "iam:TagInstanceProfile"
        Resource = local.instance_profile
        Condition = {
          StringEquals = {
            "aws:ResourceTag/${local.cluster_tag}"          = "owned"
            "aws:ResourceTag/topology.kubernetes.io/region" = var.region
            "aws:RequestTag/${local.cluster_tag}"           = "owned"
            "aws:RequestTag/eks:eks-cluster-name"           = var.name
            "aws:RequestTag/topology.kubernetes.io/region"  = var.region
          }
          StringLike = {
            "aws:ResourceTag/karpenter.k8s.aws/ec2nodeclass" = "*"
            "aws:RequestTag/karpenter.k8s.aws/ec2nodeclass"  = "*"
          }
        }
      },
      {
        Sid      = "AllowScopedInstanceProfileActions"
        Effect   = "Allow"
        Action   = ["iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile", "iam:DeleteInstanceProfile"]
        Resource = local.instance_profile
        Condition = {
          StringEquals = {
            "aws:ResourceTag/${local.cluster_tag}"          = "owned"
            "aws:ResourceTag/topology.kubernetes.io/region" = var.region
          }
          StringLike = { "aws:ResourceTag/karpenter.k8s.aws/ec2nodeclass" = "*" }
        }
      },
    ]

    eks-sqs-discovery = [
      {
        Sid      = "AllowAPIServerEndpointDiscovery"
        Effect   = "Allow"
        Action   = "eks:DescribeCluster"
        Resource = local.cluster_arn
      },
      {
        Sid      = "AllowInterruptionQueueActions"
        Effect   = "Allow"
        Action   = ["sqs:DeleteMessage", "sqs:GetQueueUrl", "sqs:ReceiveMessage"]
        Resource = aws_sqs_queue.karpenter.arn
      },
      {
        Sid       = "AllowZonalShiftStatusReadOnly"
        Effect    = "Allow"
        Action    = "arc-zonal-shift:GetManagedResource"
        Resource  = "*"
        Condition = { StringEquals = { "arc-zonal-shift:ResourceIdentifier" = local.cluster_arn } }
      },
      {
        Sid    = "AllowRegionalReadActions"
        Effect = "Allow"
        Action = [
          "ec2:DescribeCapacityReservations", "ec2:DescribeImages", "ec2:DescribeInstances",
          "ec2:DescribeInstanceStatus", "ec2:DescribeInstanceTypeOfferings", "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplates", "ec2:DescribePlacementGroups", "ec2:DescribeSecurityGroups",
          "ec2:DescribeSpotPriceHistory", "ec2:DescribeSubnets",
        ]
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
      },
      {
        Sid      = "AllowSSMReadActions"
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:${local.partition}:ssm:${var.region}::parameter/aws/service/*"
      },
      {
        Sid      = "AllowPricingReadActions"
        Effect   = "Allow"
        Action   = "pricing:GetProducts"
        Resource = "*"
      },
      {
        Sid      = "AllowUnscopedInstanceProfileListAction"
        Effect   = "Allow"
        Action   = "iam:ListInstanceProfiles"
        Resource = "*"
      },
      {
        Sid      = "AllowInstanceProfileReadActions"
        Effect   = "Allow"
        Action   = "iam:GetInstanceProfile"
        Resource = local.instance_profile
      },
    ]
  }
}

resource "aws_iam_policy" "karpenter" {
  # keys(): the statement lists differ in shape, so the object can't be a map.
  for_each = toset(keys(local.karpenter_policies))

  name   = "${var.name}-karpenter-${each.key}"
  policy = jsonencode({ Version = "2012-10-17", Statement = local.karpenter_policies[each.key] })
}

resource "aws_iam_role_policy_attachment" "karpenter" {
  for_each = aws_iam_policy.karpenter

  role       = aws_iam_role.karpenter.name
  policy_arn = each.value.arn
}

resource "aws_eks_pod_identity_association" "karpenter" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = local.karpenter_namespace
  service_account = local.karpenter_service_account
  role_arn        = aws_iam_role.karpenter.arn
}

# --- Install: controller chart, then the NodePool + EC2NodeClass ---------------

resource "helm_release" "karpenter" {
  name             = "karpenter"
  namespace        = local.karpenter_namespace
  repository       = "oci://public.ecr.aws/karpenter"
  chart            = "karpenter"
  version          = var.karpenter_version
  wait             = true
  create_namespace = false

  values = [yamlencode({
    settings = {
      clusterName       = aws_eks_cluster.this.name
      interruptionQueue = aws_sqs_queue.karpenter.name
    }
    serviceAccount = { name = local.karpenter_service_account }
    # Karpenter must never run on a node it manages, so it lives on the
    # managed system group. The chart's default affinity already keeps it
    # off Karpenter nodes; this pins it to the system pool explicitly.
    nodeSelector = { "node-role" = "system" }
    controller = {
      resources = {
        requests = { cpu = "250m", memory = "512Mi" }
        limits   = { memory = "512Mi" }
      }
    }
  })]

  # Explicit so `terraform destroy` removes Karpenter (and lets it clean up)
  # before any of the network, add-ons or IAM it needs to reach AWS.
  depends_on = [
    aws_eks_pod_identity_association.karpenter,
    aws_iam_role_policy_attachment.karpenter,
    aws_sqs_queue_policy.karpenter,
    aws_cloudwatch_event_target.karpenter,
    aws_eks_addon.before_nodes,
    aws_eks_addon.coredns,
    module.network,
  ]
}

resource "helm_release" "karpenter_nodepool" {
  name      = "karpenter-nodepool"
  namespace = local.karpenter_namespace
  chart     = "${path.module}/../charts/karpenter-nodepool"

  values = [yamlencode({
    clusterName     = aws_eks_cluster.this.name
    nodeRoleName    = aws_iam_role.node.name
    securityGroupId = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
    cpuLimit        = var.karpenter_cpu_limit
  })]

  depends_on = [helm_release.karpenter]
}
