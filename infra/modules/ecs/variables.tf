variable "name_prefix" {
  type = string
}

variable "aws_region" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "public_subnet_ids" {
  type = list(string)
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "alb_security_group_id" {
  type = string
}

variable "ecs_security_group_id" {
  type = string
}

variable "container_image" {
  description = "Any simple image, e.g. nginx:latest or a placeholder backend"
  type        = string
  default     = "public.ecr.aws/nginx/nginx:latest"
}

variable "container_port" {
  type    = number
  default = 80
}

variable "task_cpu" {
  description = "e.g. 256 for dev, 1024 for prod"
  type        = string
  default     = "256"
}

variable "task_memory" {
  description = "e.g. 512 for dev, 2048 for prod"
  type        = string
  default     = "512"
}

variable "desired_count" {
  type    = number
  default = 1
}

variable "log_retention_days" {
  type    = number
  default = 7
}

variable "db_endpoint" {
  type    = string
  default = ""
}

variable "db_name" {
  type    = string
  default = ""
}

variable "tags" {
  type    = map(string)
  default = {}
}
