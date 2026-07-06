terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # Separate state per environment. Update bucket/key/region for your account,
  # or run `terraform init` without a backend block for local state during review.
  backend "s3" {
    bucket         = "hotelapp-tfstate-dev"
    key            = "dev/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "hotelapp-tf-locks-dev"
    encrypt        = true
  }
}

provider "aws" {
  region                      = var.aws_region
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}

locals {
  name_prefix = "hotelapp-dev"
  tags = {
    Environment = "dev"
    Project     = "hotelapp"
    ManagedBy   = "terraform"
  }
}

module "network" {
  source = "../../modules/network"

  name_prefix          = local.name_prefix
  vpc_cidr             = var.vpc_cidr
  public_subnet_cidrs  = var.public_subnet_cidrs
  private_subnet_cidrs = var.private_subnet_cidrs
  enable_nat_gateway   = var.enable_nat_gateway # dev: false, saves NAT gateway cost
  container_port       = var.container_port
  db_port              = var.db_port
  tags                 = local.tags
}

module "rds" {
  source = "../../modules/rds"

  name_prefix             = local.name_prefix
  private_subnet_ids      = module.network.private_subnet_ids
  rds_security_group_id   = module.network.rds_security_group_id
  instance_class          = var.db_instance_class # dev: db.t3.micro
  db_password             = var.db_password
  multi_az                = false
  backup_retention_period = var.backup_retention_period # dev: short, e.g. 3 days
  deletion_protection     = var.deletion_protection     # dev: false
  tags                    = local.tags
}

module "ecs" {
  source = "../../modules/ecs"

  name_prefix           = local.name_prefix
  aws_region            = var.aws_region
  vpc_id                = module.network.vpc_id
  public_subnet_ids     = module.network.public_subnet_ids
  private_subnet_ids    = module.network.private_subnet_ids
  alb_security_group_id = module.network.alb_security_group_id
  ecs_security_group_id = module.network.ecs_security_group_id
  container_image       = var.container_image
  container_port        = var.container_port
  task_cpu              = var.task_cpu    # dev: 256
  task_memory           = var.task_memory # dev: 512
  desired_count         = var.desired_count
  db_endpoint           = module.rds.db_endpoint
  db_name               = module.rds.db_name
  tags                  = local.tags
}
