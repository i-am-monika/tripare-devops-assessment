variable "name_prefix" {
  type = string
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "rds_security_group_id" {
  type = string
}

variable "engine_version" {
  type    = string
  default = "16.4"
}

variable "instance_class" {
  description = "e.g. db.t3.micro for dev, db.t3.medium+ for prod"
  type        = string
  default     = "db.t3.micro"
}

variable "allocated_storage" {
  type    = number
  default = 20
}

variable "max_allocated_storage" {
  description = "Enables storage autoscaling up to this size (GB)"
  type        = number
  default     = 100
}

variable "db_name" {
  type    = string
  default = "hoteldb"
}

variable "db_username" {
  type    = string
  default = "app_user"
}

variable "db_password" {
  description = "DB master password. Pass via TF_VAR_db_password env var or a secrets manager, never commit it in tfvars."
  type        = string
  sensitive   = true
}

variable "db_port" {
  type    = number
  default = 5432
}

variable "multi_az" {
  type    = bool
  default = false
}

variable "backup_retention_period" {
  description = "Days to retain automated backups. Short in dev, longer in prod."
  type        = number
  default     = 3
}

variable "deletion_protection" {
  description = "false in dev, true in prod"
  type        = bool
  default     = false
}

variable "tags" {
  type    = map(string)
  default = {}
}
