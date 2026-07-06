# Prod environment sizing - optimized for availability and recoverability
aws_region              = "ap-south-1"
vpc_cidr                = "10.1.0.0/16"
enable_nat_gateway      = true
container_port          = 80
container_image         = "public.ecr.aws/nginx/nginx:latest"
task_cpu                = "1024"
task_memory             = "2048"
desired_count           = 2
db_instance_class       = "db.t3.medium"
backup_retention_period = 14
deletion_protection     = true

# db_password intentionally omitted - pass via:
#   TF_VAR_db_password=<value> terraform plan -var-file=prod.tfvars
