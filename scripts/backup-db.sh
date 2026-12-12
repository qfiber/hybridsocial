#!/usr/bin/env bash
# Nightly database backup, run on the production host by cron:
#   17 3 * * * root /usr/local/sbin/hs-backup-db 2>&1 | logger -t hs-backup
# Install: install -m 700 scripts/backup-db.sh /usr/local/sbin/hs-backup-db
set -euo pipefail
umask 077

dir=/root/backups
keep_days=7
mkdir -p "$dir"
tmp="$dir/.nightly.partial"
trap 'rm -f "$tmp"' EXIT

docker exec hs_db pg_dump -U hybridsocial -d hybridsocial_prod -Fc > "$tmp"
docker exec -i hs_db pg_restore --list < "$tmp" > /dev/null
file="$dir/db-nightly-$(date +%Y%m%d-%H%M%S).dump"
mv "$tmp" "$file"
# A dump is not fully readable without the encryption keys in .env.
cp /root/hs-config/.env "$dir/env-latest"
find "$dir" -name 'db-nightly-*.dump' -mtime +"$keep_days" -delete
echo "backup ok: $file ($(du -h "$file" | cut -f1))"
