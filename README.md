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
