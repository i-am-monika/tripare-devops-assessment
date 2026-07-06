#!/usr/bin/env bash
set -e
echo "Rebuilding devops-assessment repo structure..."
mkdir -p .github/workflows db/migrations db/seed infra/envs/dev infra/envs/prod infra/modules/network infra/modules/ecs infra/modules/rds scripts

cat > '.github/workflows/terraform-plan.yml' << 'REBUILD_EOF'
name: Terraform Plan

on:
  pull_request:
    paths:
      - "infra/**"

jobs:
  terraform:
    name: Format, Validate, Plan (${{ matrix.env }})
    runs-on: ubuntu-latest
    strategy:
      matrix:
        env: [dev, prod]
    defaults:
      run:
        working-directory: infra/envs/${{ matrix.env }}

    steps:
      - name: Checkout
        uses: actions/checkout@v4

      - name: Setup Terraform
        uses: hashicorp/setup-terraform@v3
        with:
          terraform_version: "1.9.8"

      - name: Terraform Format Check
        run: terraform fmt -check -recursive ../../..

      - name: Terraform Init (no backend, plan-only review)
        run: terraform init -backend=false

      - name: Terraform Validate
        run: terraform validate

      - name: Terraform Plan
        id: plan
        env:
          TF_VAR_db_password: ${{ secrets.DB_PASSWORD_PLACEHOLDER || 'dummy-password-for-plan-only' }}
        run: |
          terraform plan -refresh=false -var-file=${{ matrix.env }}.tfvars -no-color \
            | tee plan_output.txt

      - name: Comment plan on PR
        uses: actions/github-script@v7
        with:
          script: |
            const fs = require('fs');
            const plan = fs.readFileSync('infra/envs/${{ matrix.env }}/plan_output.txt', 'utf8');
            const truncated = plan.length > 60000 ? plan.slice(0, 60000) + '\n... (truncated)' : plan;
            github.rest.issues.createComment({
              issue_number: context.issue.number,
              owner: context.repo.owner,
              repo: context.repo.repo,
              body: `#### Terraform Plan - \`${{ matrix.env }}\`\n<details><summary>Show plan</summary>\n\n\`\`\`\n${truncated}\n\`\`\`\n</details>`
            });

      - name: Upload plan as artifact
        uses: actions/upload-artifact@v4
        with:
          name: terraform-plan-${{ matrix.env }}
          path: infra/envs/${{ matrix.env }}/plan_output.txt
REBUILD_EOF

cat > '.gitignore' << 'REBUILD_EOF'
# Terraform
**/.terraform/*
*.tfstate
*.tfstate.*
crash.log
crash.*.log
override.tf
override.tf.json
*_override.tf
*_override.tf.json
.terraform.lock.hcl

# Local DB backups
backups/

# OS / editor
.DS_Store
*.swp
REBUILD_EOF

cat > 'README.md' << 'REBUILD_EOF'
# DevOps Assessment: Terraform + Database Reliability

AWS infrastructure design (Terraform) + local database reliability tooling
(Docker Compose, migrations, seed data, backup/restore) for a hotel booking
workload.

## Architecture

```
Internet → ALB (public subnets) → ECS/Fargate (private subnets) → RDS (private subnets)
```

- **VPC** with 2 public subnets (ALB, NAT) and 2 private subnets (ECS tasks, RDS), across 2 AZs.
- **RDS** has no public IP and its security group only allows inbound traffic from the ECS security group - it is not reachable from the ALB or the internet.
- **ECS security group** only allows inbound traffic from the ALB security group on the container port.
- **ALB security group** is the only one open to the internet (80/443).

## Repo Layout

```
infra/
  modules/
    network/   # VPC, subnets, NAT, security groups
    ecs/       # ALB, ECS cluster/service/task definition
    rds/       # Private RDS instance
  envs/
    dev/       # dev.tfvars - db.t3.micro, no NAT, 3-day backups, deletion_protection=false
    prod/      # prod.tfvars - db.t3.medium, NAT enabled, 14-day backups, deletion_protection=true
db/
  migrations/  # schema + index DDL
  seed/        # seed data script
scripts/
  backup.sh    # timestamped pg_dump
  restore.sh   # restores into a fresh DB for verification
.github/workflows/
  terraform-plan.yml   # fmt/init/validate/plan on PRs, plan posted as PR comment + artifact
```

## Part 1-3: Terraform

Terraform code is organized as reusable modules (`network`, `ecs`, `rds`)
consumed by two environments (`dev`, `prod`) that differ only in sizing and
reliability settings - the module code itself is identical across
environments, which is what keeps dev/prod parity honest.

### Environment differences

| Setting | dev | prod |
|---|---|---|
| NAT gateway | disabled (cost) | enabled |
| RDS instance class | db.t3.micro | db.t3.medium |
| Backup retention | 3 days | 14 days |
| Deletion protection | false | true |
| ECS task size | 256 CPU / 512 MB | 1024 CPU / 2048 MB |
| Desired task count | 1 | 2 |

### Validating locally (no AWS deployment required)

```bash
cd infra/envs/dev
terraform init -backend=false
terraform fmt -check -recursive ../../..
terraform validate
terraform plan -refresh=false -var-file=dev.tfvars -var="db_password=dummy"
```

Repeat with `cd infra/envs/prod` and `-var-file=prod.tfvars` for the prod plan.

Note: the `backend "s3"` block in each environment's `main.tf` points at
placeholder bucket/table names - update these to a real bucket in your AWS
account before an actual `apply`, or keep using `-backend=false` for
plan-only review as done here.

### CI (optional, included)

`.github/workflows/terraform-plan.yml` runs on every PR touching `infra/**`,
for both `dev` and `prod`: `fmt -check`, `init -backend=false`, `validate`,
and `plan`, posting the plan as a PR comment and uploading it as a workflow
artifact.

## Part 4-5: Local Database + Query Optimization

### Setup

```bash
docker compose up -d
docker compose logs -f db   # wait for "database system is ready to accept connections"
```

On first startup (empty volume), Postgres automatically runs, in order:
1. `db/migrations/001_create_tables.sql` - creates `hotel_bookings` and `booking_events`
2. `db/migrations/002_indexes.sql` - creates the optimization index
3. `db/seed/seed_data.sql` - inserts ~190 bookings across 5 cities, 5+ orgs, 4 statuses, plus a guaranteed slice of recent Delhi bookings, with events for ~40% of bookings

To verify seed data loaded:

```bash
docker exec -it hotelapp-db psql -U app_user -d hoteldb -c "SELECT COUNT(*) FROM hotel_bookings;"
docker exec -it hotelapp-db psql -U app_user -d hoteldb -c "SELECT city, COUNT(*) FROM hotel_bookings GROUP BY city;"
```

### Query Optimization

Target query:

```sql
SELECT org_id, status, COUNT(*), SUM(amount)
FROM hotel_bookings
WHERE city = 'delhi'
  AND created_at >= NOW() - INTERVAL '30 days'
GROUP BY org_id, status;
```

**Index added:**

```sql
CREATE INDEX idx_hotel_bookings_city_created_at
  ON hotel_bookings (city, created_at)
  INCLUDE (org_id, status, amount);
```

**Why this shape:**
- `city` is an equality filter and `created_at` is a range filter - putting
  the equality column first, then the range column, lets Postgres use a
  single efficient index range scan (`city = 'delhi' AND created_at >= X`)
  instead of scanning the whole table.
- `org_id`, `status`, and `amount` are added via `INCLUDE` rather than as
  key columns, since they're only needed for the `GROUP BY`/aggregation, not
  for filtering. This turns the query into an **index-only scan** - Postgres
  can compute the whole result from the index alone, without touching the
  heap (table) at all, as long as the visibility map is up to date (helped
  by periodic `VACUUM`, which autovacuum handles by default).
- A plain B-tree index on `city` alone would still require a heap fetch per
  matching row to check `created_at` and read the aggregated columns; this
  covering index avoids both.

**To verify the plan uses the index:**

```bash
docker exec -it hotelapp-db psql -U app_user -d hoteldb -c "
EXPLAIN ANALYZE
SELECT org_id, status, COUNT(*), SUM(amount)
FROM hotel_bookings
WHERE city = 'delhi'
  AND created_at >= NOW() - INTERVAL '30 days'
GROUP BY org_id, status;
"
```

Look for `Index Only Scan using idx_hotel_bookings_city_created_at` in the
plan output rather than `Seq Scan`.

## Part 6: Backup and Restore

```bash
./scripts/backup.sh          # creates backups/hoteldb_<timestamp>.dump
./scripts/restore.sh         # restores the most recent backup into a fresh DB: hoteldb_restore_verify
```

`restore.sh` never touches the live `hoteldb` database - it drops/recreates
a separate `hoteldb_restore_verify` database each run, restores into it, and
prints row counts for both tables so you can confirm the restore actually
worked (non-zero counts matching the source).

To verify against the live database's counts:

```bash
docker exec -it hotelapp-db psql -U app_user -d hoteldb -c \
  "SELECT 'hotel_bookings', COUNT(*) FROM hotel_bookings UNION ALL SELECT 'booking_events', COUNT(*) FROM booking_events;"
```

Compare this output to what `restore.sh` prints for `hoteldb_restore_verify`
- matching counts confirm the restore is a faithful copy.

## Assumptions

- Application container uses `nginx` as a placeholder image since no real
  backend service was specified in the assessment - swap `container_image`
  in tfvars for a real image when one exists.
- `db_password` is intentionally excluded from tfvars and must be supplied
  via `TF_VAR_db_password` (or a secrets manager in a real pipeline) so
  secrets never land in version control.
- Actual `terraform apply` / AWS deployment was not performed, per the
  assessment's instructions - all verification is via `fmt`/`validate`/`plan`
  and local Docker Compose.
REBUILD_EOF

cat > 'db/migrations/001_create_tables.sql' << 'REBUILD_EOF'
-- 001_create_tables.sql
-- Core schema for hotel bookings and their event log.

CREATE EXTENSION IF NOT EXISTS pgcrypto; -- needed for gen_random_uuid()

CREATE TABLE IF NOT EXISTS hotel_bookings (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id       UUID NOT NULL,
  hotel_id     VARCHAR(100) NOT NULL,
  city         VARCHAR(100) NOT NULL,
  checkin_date DATE NOT NULL,
  checkout_date DATE NOT NULL,
  amount       NUMERIC(12,2) NOT NULL,
  status       VARCHAR(50) NOT NULL,
  created_at   TIMESTAMP NOT NULL DEFAULT now(),
  CONSTRAINT chk_checkout_after_checkin CHECK (checkout_date > checkin_date)
);

CREATE TABLE IF NOT EXISTS booking_events (
  id         BIGSERIAL PRIMARY KEY,
  booking_id UUID NOT NULL REFERENCES hotel_bookings(id) ON DELETE CASCADE,
  event_type VARCHAR(100) NOT NULL,
  payload    JSONB,
  created_at TIMESTAMP NOT NULL DEFAULT now()
);
REBUILD_EOF

cat > 'db/migrations/002_indexes.sql' << 'REBUILD_EOF'
-- 002_indexes.sql
-- Index to optimize:
--   SELECT org_id, status, COUNT(*), SUM(amount)
--   FROM hotel_bookings
--   WHERE city = 'delhi'
--     AND created_at >= NOW() - INTERVAL '30 days'
--   GROUP BY org_id, status;
--
-- See README.md "Query Optimization" section for the reasoning.

CREATE INDEX IF NOT EXISTS idx_hotel_bookings_city_created_at
  ON hotel_bookings (city, created_at)
  INCLUDE (org_id, status, amount);
REBUILD_EOF

cat > 'db/seed/seed_data.sql' << 'REBUILD_EOF'
-- seed_data.sql
-- Generates 150 hotel_bookings spread across multiple cities, orgs, and
-- statuses, with created_at timestamps spread over the last 90 days so the
-- "last 30 days" filter in the target query has a realistic mix of rows
-- that match and rows that don't. Also seeds booking_events for a subset
-- of bookings.

DO $$
DECLARE
  v_org_ids UUID[] := ARRAY[
    gen_random_uuid(), gen_random_uuid(), gen_random_uuid(),
    gen_random_uuid(), gen_random_uuid()
  ];
  v_cities TEXT[] := ARRAY['delhi', 'mumbai', 'bangalore', 'hyderabad', 'pune'];
  v_statuses TEXT[] := ARRAY['confirmed', 'cancelled', 'completed', 'pending'];
  v_booking_id UUID;
  i INT;
BEGIN
  FOR i IN 1..150 LOOP
    v_booking_id := gen_random_uuid();

    INSERT INTO hotel_bookings (
      id, org_id, hotel_id, city, checkin_date, checkout_date,
      amount, status, created_at
    )
    VALUES (
      v_booking_id,
      v_org_ids[1 + floor(random() * array_length(v_org_ids, 1))::int],
      'hotel_' || (1 + floor(random() * 40))::int,
      v_cities[1 + floor(random() * array_length(v_cities, 1))::int],
      CURRENT_DATE - (floor(random() * 60))::int,
      CURRENT_DATE - (floor(random() * 60))::int + (1 + floor(random() * 5))::int,
      round((cast(random() as numeric) * 45000 + 2000)::numeric, 2),
      v_statuses[1 + floor(random() * array_length(v_statuses, 1))::int],
      now() - (random() * interval '90 days')
    );

    -- ~40% of bookings get 1-3 lifecycle events
    IF random() < 0.4 THEN
      INSERT INTO booking_events (booking_id, event_type, payload, created_at)
      SELECT
        v_booking_id,
        (ARRAY['created', 'payment_captured', 'confirmed_by_hotel', 'cancelled'])[1 + floor(random() * 4)::int],
        jsonb_build_object('source', 'seed_script', 'note', 'auto-generated event'),
        now() - (random() * interval '90 days')
      FROM generate_series(1, 1 + floor(random() * 2)::int);
    END IF;
  END LOOP;
END $$;

-- Guarantee a healthy slice of recent Delhi bookings so the target query
-- returns meaningful, non-trivial results when tested.
INSERT INTO hotel_bookings (org_id, hotel_id, city, checkin_date, checkout_date, amount, status, created_at)
SELECT
  (ARRAY[gen_random_uuid(), gen_random_uuid(), gen_random_uuid()])[1 + floor(random() * 3)::int],
  'hotel_' || (1 + floor(random() * 40))::int,
  'delhi',
  CURRENT_DATE - (floor(random() * 10))::int,
  CURRENT_DATE - (floor(random() * 10))::int + (1 + floor(random() * 3))::int,
  round((cast(random() as numeric) * 30000 + 3000)::numeric, 2),
  (ARRAY['confirmed', 'completed', 'pending'])[1 + floor(random() * 3)::int],
  now() - (random() * interval '25 days')
FROM generate_series(1, 40);
REBUILD_EOF

cat > 'docker-compose.yml' << 'REBUILD_EOF'
version: "3.9"

services:
  db:
    image: postgres:16
    container_name: hotelapp-db
    restart: unless-stopped
    environment:
      POSTGRES_USER: app_user
      POSTGRES_PASSWORD: app_password
      POSTGRES_DB: hoteldb
    ports:
      - "5432:5432"
    volumes:
      - pgdata:/var/lib/postgresql/data
      # postgres runs /docker-entrypoint-initdb.d/*.sql in lexical order on first
      # container start only (i.e. when the pgdata volume is empty). Files must
      # be mounted directly here, not as subdirectories - postgres does not
      # descend into subdirectories under docker-entrypoint-initdb.d.
      - ./db/migrations/001_create_tables.sql:/docker-entrypoint-initdb.d/001_create_tables.sql:ro
      - ./db/migrations/002_indexes.sql:/docker-entrypoint-initdb.d/002_indexes.sql:ro
      - ./db/seed/seed_data.sql:/docker-entrypoint-initdb.d/003_seed_data.sql:ro
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U app_user -d hoteldb"]
      interval: 5s
      timeout: 5s
      retries: 10

volumes:
  pgdata:
REBUILD_EOF

cat > 'infra/envs/dev/dev.tfvars' << 'REBUILD_EOF'
# Dev environment sizing - optimized for low cost, fast iteration
aws_region          = "ap-south-1"
vpc_cidr            = "10.0.0.0/16"
enable_nat_gateway  = false
container_port      = 80
container_image     = "public.ecr.aws/nginx/nginx:latest"
task_cpu            = "256"
task_memory         = "512"
desired_count       = 1
db_instance_class   = "db.t3.micro"
backup_retention_period = 3
deletion_protection     = false

# db_password intentionally omitted - pass via:
#   TF_VAR_db_password=<value> terraform plan -var-file=dev.tfvars
REBUILD_EOF

cat > 'infra/envs/dev/main.tf' << 'REBUILD_EOF'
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
  region = var.aws_region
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
  instance_class          = var.db_instance_class     # dev: db.t3.micro
  db_password             = var.db_password
  multi_az                = false
  backup_retention_period = var.backup_retention_period # dev: short, e.g. 3 days
  deletion_protection     = var.deletion_protection      # dev: false
  tags                    = local.tags
}

module "ecs" {
  source = "../../modules/ecs"

  name_prefix            = local.name_prefix
  aws_region             = var.aws_region
  vpc_id                 = module.network.vpc_id
  public_subnet_ids      = module.network.public_subnet_ids
  private_subnet_ids     = module.network.private_subnet_ids
  alb_security_group_id  = module.network.alb_security_group_id
  ecs_security_group_id  = module.network.ecs_security_group_id
  container_image        = var.container_image
  container_port         = var.container_port
  task_cpu               = var.task_cpu     # dev: 256
  task_memory            = var.task_memory  # dev: 512
  desired_count          = var.desired_count
  db_endpoint            = module.rds.db_endpoint
  db_name                = module.rds.db_name
  tags                   = local.tags
}
REBUILD_EOF

cat > 'infra/envs/dev/variables.tf' << 'REBUILD_EOF'
variable "aws_region" {
  type    = string
  default = "ap-south-1"
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "public_subnet_cidrs" {
  type    = list(string)
  default = ["10.0.0.0/24", "10.0.1.0/24"]
}

variable "private_subnet_cidrs" {
  type    = list(string)
  default = ["10.0.10.0/24", "10.0.11.0/24"]
}

variable "enable_nat_gateway" {
  type    = bool
  default = false # dev: skip NAT gateway to save cost, ECS tasks won't need outbound internet
}

variable "container_port" {
  type    = number
  default = 80
}

variable "container_image" {
  type    = string
  default = "public.ecr.aws/nginx/nginx:latest"
}

variable "task_cpu" {
  type    = string
  default = "256"
}

variable "task_memory" {
  type    = string
  default = "512"
}

variable "desired_count" {
  type    = number
  default = 1
}

variable "db_port" {
  type    = number
  default = 5432
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.micro"
}

variable "db_password" {
  description = "Set via TF_VAR_db_password env var, never hardcode in tfvars"
  type        = string
  sensitive   = true
}

variable "backup_retention_period" {
  type    = number
  default = 3
}

variable "deletion_protection" {
  type    = bool
  default = false
}
REBUILD_EOF

cat > 'infra/envs/prod/main.tf' << 'REBUILD_EOF'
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
    bucket         = "hotelapp-tfstate-prod"
    key            = "prod/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "hotelapp-tf-locks-prod"
    encrypt        = true
  }
}

provider "aws" {
  region = var.aws_region
}

locals {
  name_prefix = "hotelapp-prod"
  tags = {
    Environment = "prod"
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
  enable_nat_gateway   = var.enable_nat_gateway # prod: true, private subnets need reliable outbound access
  container_port       = var.container_port
  db_port              = var.db_port
  tags                 = local.tags
}

module "rds" {
  source = "../../modules/rds"

  name_prefix             = local.name_prefix
  private_subnet_ids      = module.network.private_subnet_ids
  rds_security_group_id   = module.network.rds_security_group_id
  instance_class          = var.db_instance_class     # prod: sized up, e.g. db.t3.medium or larger
  db_password             = var.db_password
  multi_az                = false
  backup_retention_period = var.backup_retention_period # prod: longer retention for recoverability, e.g. 14+ days
  deletion_protection     = var.deletion_protection      # prod: true, protect against accidental destroy
  tags                    = local.tags
}

module "ecs" {
  source = "../../modules/ecs"

  name_prefix            = local.name_prefix
  aws_region             = var.aws_region
  vpc_id                 = module.network.vpc_id
  public_subnet_ids      = module.network.public_subnet_ids
  private_subnet_ids     = module.network.private_subnet_ids
  alb_security_group_id  = module.network.alb_security_group_id
  ecs_security_group_id  = module.network.ecs_security_group_id
  container_image        = var.container_image
  container_port         = var.container_port
  task_cpu               = var.task_cpu     # prod: sized up, e.g. 1024
  task_memory            = var.task_memory  # prod: sized up, e.g. 2048
  desired_count          = var.desired_count
  db_endpoint            = module.rds.db_endpoint
  db_name                = module.rds.db_name
  tags                   = local.tags
}
REBUILD_EOF

cat > 'infra/envs/prod/prod.tfvars' << 'REBUILD_EOF'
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
REBUILD_EOF

cat > 'infra/envs/prod/variables.tf' << 'REBUILD_EOF'
variable "aws_region" {
  type    = string
  default = "ap-south-1"
}

variable "vpc_cidr" {
  type    = string
  default = "10.1.0.0/16"
}

variable "public_subnet_cidrs" {
  type    = list(string)
  default = ["10.1.0.0/24", "10.1.1.0/24"]
}

variable "private_subnet_cidrs" {
  type    = list(string)
  default = ["10.1.10.0/24", "10.1.11.0/24"]
}

variable "enable_nat_gateway" {
  type    = bool
  default = true # prod: private subnets need reliable outbound access (patches, pulls, etc.)
}

variable "container_port" {
  type    = number
  default = 80
}

variable "container_image" {
  type    = string
  default = "public.ecr.aws/nginx/nginx:latest"
}

variable "task_cpu" {
  type    = string
  default = "1024"
}

variable "task_memory" {
  type    = string
  default = "2048"
}

variable "desired_count" {
  type    = number
  default = 2 # prod: run at least 2 tasks for availability
}

variable "db_port" {
  type    = number
  default = 5432
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.medium"
}

variable "db_password" {
  description = "Set via TF_VAR_db_password env var, never hardcode in tfvars"
  type        = string
  sensitive   = true
}

variable "backup_retention_period" {
  type    = number
  default = 14
}

variable "deletion_protection" {
  type    = bool
  default = true
}
REBUILD_EOF

cat > 'infra/modules/ecs/main.tf' << 'REBUILD_EOF'
############################################
# ECS module: Fargate cluster + service behind
# an internet-facing ALB
############################################

resource "aws_ecs_cluster" "this" {
  name = "${var.name_prefix}-cluster"

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = var.tags
}

resource "aws_lb" "this" {
  name               = "${var.name_prefix}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [var.alb_security_group_id]
  subnets            = var.public_subnet_ids

  tags = merge(var.tags, { Name = "${var.name_prefix}-alb" })
}

resource "aws_lb_target_group" "this" {
  name        = "${var.name_prefix}-tg"
  port        = var.container_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  health_check {
    path                = "/"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 30
    timeout             = 5
  }

  tags = var.tags
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

resource "aws_iam_role" "ecs_task_execution" {
  name = "${var.name_prefix}-ecs-exec-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "ecs_task_execution" {
  role       = aws_iam_role.ecs_task_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name_prefix}"
  retention_in_days = var.log_retention_days

  tags = var.tags
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name_prefix}-task"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.ecs_task_execution.arn

  container_definitions = jsonencode([
    {
      name      = "${var.name_prefix}-app"
      image     = var.container_image
      essential = true
      portMappings = [{
        containerPort = var.container_port
        protocol      = "tcp"
      }]
      environment = [
        { name = "DB_HOST", value = var.db_endpoint },
        { name = "DB_NAME", value = var.db_name },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])

  tags = var.tags
}

resource "aws_ecs_service" "this" {
  name            = "${var.name_prefix}-service"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [var.ecs_security_group_id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "${var.name_prefix}-app"
    container_port   = var.container_port
  }

  depends_on = [aws_lb_listener.http]

  tags = var.tags
}
REBUILD_EOF

cat > 'infra/modules/ecs/outputs.tf' << 'REBUILD_EOF'
output "alb_dns_name" {
  value = aws_lb.this.dns_name
}

output "cluster_id" {
  value = aws_ecs_cluster.this.id
}

output "service_name" {
  value = aws_ecs_service.this.name
}
REBUILD_EOF

cat > 'infra/modules/ecs/variables.tf' << 'REBUILD_EOF'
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
REBUILD_EOF

cat > 'infra/modules/network/main.tf' << 'REBUILD_EOF'
############################################
# Network module: VPC, public/private subnets,
# NAT, and security groups for ALB/ECS/RDS
############################################

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(var.tags, { Name = "${var.name_prefix}-vpc" })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = merge(var.tags, { Name = "${var.name_prefix}-igw" })
}

# Public subnets (for ALB, NAT gateway)
resource "aws_subnet" "public" {
  count                   = length(var.public_subnet_cidrs)
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.public_subnet_cidrs[count.index]
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = true

  tags = merge(var.tags, { Name = "${var.name_prefix}-public-${count.index}" })
}

# Private subnets (for ECS tasks and RDS)
resource "aws_subnet" "private" {
  count             = length(var.private_subnet_cidrs)
  vpc_id            = aws_vpc.this.id
  cidr_block        = var.private_subnet_cidrs[count.index]
  availability_zone = data.aws_availability_zones.available.names[count.index]

  tags = merge(var.tags, { Name = "${var.name_prefix}-private-${count.index}" })
}

resource "aws_eip" "nat" {
  count  = var.enable_nat_gateway ? 1 : 0
  domain = "vpc"
  tags   = merge(var.tags, { Name = "${var.name_prefix}-nat-eip" })
}

resource "aws_nat_gateway" "this" {
  count         = var.enable_nat_gateway ? 1 : 0
  allocation_id = aws_eip.nat[0].id
  subnet_id     = aws_subnet.public[0].id
  tags          = merge(var.tags, { Name = "${var.name_prefix}-nat" })

  depends_on = [aws_internet_gateway.this]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-public-rt" })
}

resource "aws_route_table_association" "public" {
  count          = length(aws_subnet.public)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id

  dynamic "route" {
    for_each = var.enable_nat_gateway ? [1] : []
    content {
      cidr_block     = "0.0.0.0/0"
      nat_gateway_id = aws_nat_gateway.this[0].id
    }
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-private-rt" })
}

resource "aws_route_table_association" "private" {
  count          = length(aws_subnet.private)
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

############################################
# Security Groups
############################################

resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb-sg"
  description = "Allow inbound HTTP/HTTPS from internet"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "HTTP from internet"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS from internet"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-alb-sg" })
}

resource "aws_security_group" "ecs" {
  name        = "${var.name_prefix}-ecs-sg"
  description = "Allow inbound only from ALB"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "App traffic from ALB only"
    from_port       = var.container_port
    to_port         = var.container_port
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-ecs-sg" })
}

resource "aws_security_group" "rds" {
  name        = "${var.name_prefix}-rds-sg"
  description = "Allow inbound only from ECS tasks"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "DB traffic from ECS only"
    from_port       = var.db_port
    to_port         = var.db_port
    protocol        = "tcp"
    security_groups = [aws_security_group.ecs.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-rds-sg" })
}
REBUILD_EOF

cat > 'infra/modules/network/outputs.tf' << 'REBUILD_EOF'
output "vpc_id" {
  value = aws_vpc.this.id
}

output "public_subnet_ids" {
  value = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "alb_security_group_id" {
  value = aws_security_group.alb.id
}

output "ecs_security_group_id" {
  value = aws_security_group.ecs.id
}

output "rds_security_group_id" {
  value = aws_security_group.rds.id
}
REBUILD_EOF

cat > 'infra/modules/network/variables.tf' << 'REBUILD_EOF'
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
REBUILD_EOF

cat > 'infra/modules/rds/main.tf' << 'REBUILD_EOF'
############################################
# RDS module: private PostgreSQL instance,
# only reachable from ECS security group
############################################

resource "aws_db_subnet_group" "this" {
  name       = "${var.name_prefix}-db-subnet-group"
  subnet_ids = var.private_subnet_ids

  tags = merge(var.tags, { Name = "${var.name_prefix}-db-subnet-group" })
}

resource "aws_db_instance" "this" {
  identifier     = "${var.name_prefix}-db"
  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.db_username
  password = var.db_password
  port     = var.db_port

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [var.rds_security_group_id]

  # RDS is deployed only into private subnets and is never publicly accessible.
  publicly_accessible = false
  multi_az            = var.multi_az

  backup_retention_period = var.backup_retention_period
  backup_window           = "03:00-04:00"
  maintenance_window      = "mon:04:30-mon:05:30"

  deletion_protection      = var.deletion_protection
  skip_final_snapshot      = !var.deletion_protection
  final_snapshot_identifier = var.deletion_protection ? "${var.name_prefix}-db-final-snapshot" : null

  tags = merge(var.tags, { Name = "${var.name_prefix}-db" })
}
REBUILD_EOF

cat > 'infra/modules/rds/outputs.tf' << 'REBUILD_EOF'
output "db_endpoint" {
  value = aws_db_instance.this.endpoint
}

output "db_identifier" {
  value = aws_db_instance.this.identifier
}

output "db_name" {
  value = aws_db_instance.this.db_name
}
REBUILD_EOF

cat > 'infra/modules/rds/variables.tf' << 'REBUILD_EOF'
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
REBUILD_EOF

cat > 'scripts/backup.sh' << 'REBUILD_EOF'
#!/usr/bin/env bash
# Creates a timestamped pg_dump backup of the local hoteldb database.
# Usage: ./scripts/backup.sh

set -euo pipefail

DB_CONTAINER="hotelapp-db"
DB_USER="app_user"
DB_NAME="hoteldb"
BACKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/backups"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_FILE="${BACKUP_DIR}/hoteldb_${TIMESTAMP}.dump"

mkdir -p "${BACKUP_DIR}"

echo "Checking that ${DB_CONTAINER} is running..."
if ! docker ps --format '{{.Names}}' | grep -q "^${DB_CONTAINER}$"; then
  echo "Error: container '${DB_CONTAINER}' is not running. Start it with: docker compose up -d" >&2
  exit 1
fi

echo "Backing up database '${DB_NAME}' to ${BACKUP_FILE} ..."
docker exec -e PGPASSWORD="${DB_PASSWORD:-app_password}" "${DB_CONTAINER}" \
  pg_dump -U "${DB_USER}" -d "${DB_NAME}" -F c -f "/tmp/backup_${TIMESTAMP}.dump"

docker cp "${DB_CONTAINER}:/tmp/backup_${TIMESTAMP}.dump" "${BACKUP_FILE}"
docker exec "${DB_CONTAINER}" rm -f "/tmp/backup_${TIMESTAMP}.dump"

echo "Backup complete: ${BACKUP_FILE}"
echo "Size: $(du -h "${BACKUP_FILE}" | cut -f1)"
REBUILD_EOF

cat > 'scripts/restore.sh' << 'REBUILD_EOF'
#!/usr/bin/env bash
# Restores a pg_dump backup into a FRESH database (not the live one), so
# restore can be verified without touching current data.
# Usage:
#   ./scripts/restore.sh                     # restores the most recent backup
#   ./scripts/restore.sh backups/hoteldb_XXXX.dump   # restores a specific file

set -euo pipefail

DB_CONTAINER="hotelapp-db"
DB_USER="app_user"
RESTORE_DB_NAME="hoteldb_restore_verify"
BACKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/backups"

BACKUP_FILE="${1:-}"
if [[ -z "${BACKUP_FILE}" ]]; then
  BACKUP_FILE="$(ls -t "${BACKUP_DIR}"/hoteldb_*.dump 2>/dev/null | head -n1 || true)"
  if [[ -z "${BACKUP_FILE}" ]]; then
    echo "Error: no backup files found in ${BACKUP_DIR}. Run ./scripts/backup.sh first." >&2
    exit 1
  fi
fi

if [[ ! -f "${BACKUP_FILE}" ]]; then
  echo "Error: backup file not found: ${BACKUP_FILE}" >&2
  exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -q "^${DB_CONTAINER}$"; then
  echo "Error: container '${DB_CONTAINER}' is not running. Start it with: docker compose up -d" >&2
  exit 1
fi

echo "Restoring ${BACKUP_FILE} into a fresh database '${RESTORE_DB_NAME}' ..."

# Drop and recreate the target database so restore always starts clean.
docker exec -e PGPASSWORD="${DB_PASSWORD:-app_password}" "${DB_CONTAINER}" \
  psql -U "${DB_USER}" -d postgres -c "DROP DATABASE IF EXISTS ${RESTORE_DB_NAME};"
docker exec -e PGPASSWORD="${DB_PASSWORD:-app_password}" "${DB_CONTAINER}" \
  psql -U "${DB_USER}" -d postgres -c "CREATE DATABASE ${RESTORE_DB_NAME};"

# Copy the dump file into the container, then restore it.
docker cp "${BACKUP_FILE}" "${DB_CONTAINER}:/tmp/restore_input.dump"
docker exec -e PGPASSWORD="${DB_PASSWORD:-app_password}" "${DB_CONTAINER}" \
  pg_restore -U "${DB_USER}" -d "${RESTORE_DB_NAME}" --no-owner --no-privileges /tmp/restore_input.dump
docker exec "${DB_CONTAINER}" rm -f /tmp/restore_input.dump

echo ""
echo "Restore complete. Verifying row counts in '${RESTORE_DB_NAME}':"
docker exec -e PGPASSWORD="${DB_PASSWORD:-app_password}" "${DB_CONTAINER}" \
  psql -U "${DB_USER}" -d "${RESTORE_DB_NAME}" -c \
  "SELECT 'hotel_bookings' AS table_name, COUNT(*) FROM hotel_bookings
   UNION ALL
   SELECT 'booking_events', COUNT(*) FROM booking_events;"

echo ""
echo "If both counts are non-zero and roughly match the source database, restore verification passed."
REBUILD_EOF

chmod +x scripts/backup.sh scripts/restore.sh
echo "Done. Verifying:"
find . -type f | sort
