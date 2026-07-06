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
