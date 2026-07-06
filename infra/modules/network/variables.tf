variable "name_prefix" {
  description = "Prefix used for naming resources (e.g. hotelapp-dev)"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_cidrs" {
  description = "CIDRs for public subnets (ALB, NAT)"
  type        = list(string)
  default     = ["10.0.0.0/24", "10.0.1.0/24"]
}

variable "private_subnet_cidrs" {
  description = "CIDRs for private subnets (ECS tasks, RDS)"
  type        = list(string)
  default     = ["10.0.10.0/24", "10.0.11.0/24"]
}

variable "enable_nat_gateway" {
  description = "Whether to provision a NAT gateway for private subnet egress. Disable in dev to save cost."
  type        = bool
  default     = true
}

variable "container_port" {
  description = "Port the ECS application container listens on"
  type        = number
  default     = 80
}

variable "db_port" {
  description = "Port the RDS instance listens on"
  type        = number
  default     = 5432
}

variable "tags" {
  description = "Common resource tags"
  type        = map(string)
  default     = {}
}

variable "availability_zones" {
  description = "AZs to spread subnets across"
  type        = list(string)
  default     = ["ap-south-1a", "ap-south-1b"]
}
