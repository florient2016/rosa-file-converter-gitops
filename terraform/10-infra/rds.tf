resource "aws_db_subnet_group" "this" {
  name       = "${local.name_prefix}-db"
  subnet_ids = aws_subnet.db[*].id

  tags = {
    Name = "${local.name_prefix}-db"
  }
}

resource "aws_security_group" "rds" {
  name        = "${local.name_prefix}-rds"
  description = "PostgreSQL access from ROSA worker subnets and the bastion"
  vpc_id      = local.vpc_id

  tags = {
    Name = "${local.name_prefix}-rds"
  }
}

# Pods leave the node with the node IP (OVN-Kubernetes SNAT), so the worker
# subnets CIDRs are the right source.
resource "aws_vpc_security_group_ingress_rule" "rds_from_workers" {
  for_each          = toset(local.cluster_subnet_cidrs)
  security_group_id = aws_security_group.rds.id
  description       = "PostgreSQL from ROSA workers ${each.value}"
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_bastion" {
  count                        = var.enable_bastion ? 1 : 0
  security_group_id            = aws_security_group.rds.id
  description                  = "PostgreSQL from bastion"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.bastion[0].id
}

resource "aws_db_parameter_group" "this" {
  name   = "${local.name_prefix}-pg${split(".", var.db_engine_version)[0]}"
  family = "postgres${split(".", var.db_engine_version)[0]}"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }

  tags = {
    Name = "${local.name_prefix}-pg"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_cloudwatch_log_group" "rds" {
  name              = "/aws/rds/instance/${local.name_prefix}-postgres/postgresql"
  retention_in_days = var.environment == "prod" ? 30 : 7
}

resource "aws_db_instance" "postgres" {
  identifier     = "${local.name_prefix}-postgres"
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  db_name  = var.db_name
  username = var.db_username
  # Password generated and rotated by RDS in Secrets Manager: never in the state.
  manage_master_user_password = true

  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false

  # High availability: a standby in a second AZ, same endpoint after a failover.
  multi_az = var.db_multi_az

  # Backups: daily snapshot + transaction logs = restore to any second of the window.
  backup_retention_period = var.db_backup_retention_days
  backup_window           = "02:00-03:00"         # UTC, before the maintenance window
  maintenance_window      = "sun:03:30-sun:04:30" # UTC
  copy_tags_to_snapshot   = true

  enabled_cloudwatch_logs_exports = ["postgresql"]
  auto_minor_version_upgrade      = true

  # dev / uat: destroyable in one command. prod: protected, final snapshot kept.
  deletion_protection       = var.db_deletion_protection
  skip_final_snapshot       = !var.db_final_snapshot
  final_snapshot_identifier = var.db_final_snapshot ? "${local.name_prefix}-postgres-${var.db_final_snapshot_suffix}" : null
  delete_automated_backups  = !var.db_final_snapshot
  apply_immediately         = var.environment != "prod" # prod: changes wait for the maintenance window

  tags = {
    Name = "${local.name_prefix}-postgres"
  }

  depends_on = [aws_cloudwatch_log_group.rds]
}
