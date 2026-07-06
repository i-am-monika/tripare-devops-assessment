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
