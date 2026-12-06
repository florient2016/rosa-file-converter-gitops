variable "environment" {
  description = "Environment name, prefix of every resource: dev, uat or prod."
  type        = string

  validation {
    condition     = contains(["dev", "uat", "prod"], var.environment)
    error_message = "environment must be dev, uat or prod."
  }
}

variable "app_name" {
  type    = string
  default = "file-converter"
}

variable "owner" {
  description = "Owner tag value."
  type        = string
}

variable "aws_region" {
  description = "AWS region of the ROSA cluster."
  type        = string
}

# ---- Values discovered from the ROSA cluster by scripts/20-infra.sh ----

variable "cluster_name" {
  description = "Name of the existing ROSA HCP cluster that runs this environment."
  type        = string
}

variable "cluster_private_subnet_ids" {
  description = "Private subnets of the ROSA cluster (worker nodes live here)."
  type        = list(string)

  validation {
    condition     = length(var.cluster_private_subnet_ids) >= 1
    error_message = "At least one private subnet of the cluster is required."
  }
}

# ---- Data tier ----

variable "db_subnet_cidrs" {
  description = "Two free CIDRs inside the cluster VPC for the database subnets of this environment (one per AZ)."
  type        = list(string)

  validation {
    condition     = length(var.db_subnet_cidrs) >= 2
    error_message = "RDS subnet groups need at least two subnets in two AZs."
  }
}

variable "db_engine_version" {
  description = "PostgreSQL major or major.minor version."
  type        = string
  default     = "16"
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "db_allocated_storage" {
  type    = number
  default = 20
}

variable "db_max_allocated_storage" {
  type    = number
  default = 50
}

variable "db_multi_az" {
  description = "Multi-AZ: a synchronous standby in another AZ, automatic failover in 1 to 2 minutes."
  type        = bool
  default     = false
}

variable "db_backup_retention_days" {
  description = "Automated backups and point in time recovery window (1 to 35 days)."
  type        = number
  default     = 1
}

variable "db_deletion_protection" {
  description = "Blocks the deletion of the database (true in prod). scripts/99-destroy.sh lifts it first."
  type        = bool
  default     = false
}

variable "db_final_snapshot" {
  description = "Take a final snapshot when the database is deleted (true in prod)."
  type        = bool
  default     = false
}

variable "db_final_snapshot_suffix" {
  description = "Suffix of the final snapshot name, set by scripts/99-destroy.sh (a name can only be used once)."
  type        = string
  default     = "final"
}

variable "db_name" {
  type    = string
  default = "appdb"
}

variable "db_username" {
  type    = string
  default = "appadmin"
}

# ---- Files and queue ----

variable "s3_force_destroy" {
  description = "terraform destroy may delete the bucket with its files (false in prod; scripts/99-destroy.sh lifts it)."
  type        = bool
  default     = true
}

variable "files_retention_days" {
  description = "Uploaded and converted files are deleted from S3 after this many days."
  type        = number
  default     = 7
}

variable "queue_visibility_timeout" {
  description = "Seconds a message stays hidden while a worker converts it (the worker extends it for long conversions)."
  type        = number
  default     = 300
}

variable "queue_max_receives" {
  description = "Attempts before a message goes to the dead letter queue."
  type        = number
  default     = 3
}

# ---- Bastion ----

variable "bastion_instance_type" {
  type    = string
  default = "t3.micro"
}

variable "enable_bastion" {
  description = "Create the SSM-only EC2 bastion (needed by scripts/75-restore-test.sh to query the restored copy)."
  type        = bool
  default     = true
}
