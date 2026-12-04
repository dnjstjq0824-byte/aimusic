#!/bin/bash
# Cron wrapper: sources /opt/avibe/.env for R2_* then runs the backup.
set -euo pipefail
set -a
. /opt/avibe/.env
set +a
exec /opt/avibe/backup-db.sh
