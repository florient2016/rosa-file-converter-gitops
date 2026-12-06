data "aws_caller_identity" "current" {}

data "aws_subnet" "cluster_private" {
  for_each = toset(var.cluster_private_subnet_ids)
  id       = each.value
}

locals {
  vpc_id               = one(distinct([for s in data.aws_subnet.cluster_private : s.vpc_id]))
  cluster_subnet_cidrs = [for s in data.aws_subnet.cluster_private : s.cidr_block]
  bastion_subnet_id    = sort(var.cluster_private_subnet_ids)[0]
}

data "aws_vpc" "cluster" {
  id = local.vpc_id
}

data "aws_availability_zones" "available" {
  state = "available"
}
