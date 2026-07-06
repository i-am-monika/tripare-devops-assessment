# Dev environment sizing - optimized for low cost, fast iteration
aws_region              = "ap-south-1"
vpc_cidr                = "10.0.0.0/16"
enable_nat_gateway      = false
container_port          = 80
container_image         = "public.ecr.aws/nginx/nginx:latest"
task_cpu                = "256"
task_memory             = "512"
desired_count           = 1
db_instance_class       = "db.t3.micro"
backup_retention_period = 3
deletion_protection     = false

# db_password intentionally omitted - pass via:
#   TF_VAR_db_password=<value> terraform plan -var-file=dev.tfvars
