# Dedicated, isolated subnets for the data tier. They only get the VPC
# local route (main route table), so RDS is never reachable from outside
# the VPC, even by mistake.
resource "aws_subnet" "db" {
  count             = length(var.db_subnet_cidrs)
  vpc_id            = local.vpc_id
  cidr_block        = var.db_subnet_cidrs[count.index]
  availability_zone = data.aws_availability_zones.available.names[count.index]

  tags = {
    Name = "${local.name_prefix}-db-${data.aws_availability_zones.available.names[count.index]}"
    Tier = "data"
  }
}

resource "aws_route_table" "db" {
  vpc_id = local.vpc_id
  tags = {
    Name = "${local.name_prefix}-db-rt"
  }
}

resource "aws_route_table_association" "db" {
  count          = length(aws_subnet.db)
  subnet_id      = aws_subnet.db[count.index].id
  route_table_id = aws_route_table.db.id
}
