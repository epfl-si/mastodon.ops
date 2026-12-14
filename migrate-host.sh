#!/usr/bin/env bash
#
# Move a Mastodon instance (database, media files, Redis) to another host.
#
#   ./migrate-host.sh <source-host> <destination-host>
#   e.g. ./migrate-host.sh 86.119.28.138 86.119.64.85
#
# The hosts cannot reach each other: data streams through this machine.
#
#   ┌────────┐  ssh   ┌─────────────┐  ssh   ┌─────────────┐
#   │ source │ ─────▶ │ workstation │ ─────▶ │ destination │
#   └────────┘        └─────────────┘        └─────────────┘
#     pg_dump  ───────────────────────────▶  pg_restore
#     tar media ──────────────────────────▶  untar
#     redis dump.rdb ─────────────────────▶  redis data dir
#
# Prerequisites:
# - Destination set up by ./mastodonsible with the same inventory mode
#   (same secrets: SECRET_KEY_BASE, encryption keys...).
# - Same Mastodon version on both hosts.
#
# Destructive on the destination: its database, media and Redis are replaced.
# The source keeps its data, but its app containers stay stopped, so that
# only one instance is live. Then point DNS to the destination.

set -euo pipefail

readonly SSH_USER="${SSH_USER:-root}"

readonly PG_CONTAINER=mastodon-postgresql
readonly REDIS_CONTAINER=mastodon-redis
readonly APP_CONTAINERS=(
  mastodon-web
  mastodon-streaming
  mastodon-sidekiq
  mastodon-prometheus-exporter
)

readonly DB_NAME=mastodon
readonly DB_OWNER=mastodon

readonly MEDIA_DIR=/srv/mastodon/web/public/system
readonly REDIS_DATA_DIR=/srv/mastodon/redis/data

usage() {
  echo "Usage: $0 <source-host> <destination-host>" >&2
  exit 1
}

if [ "$#" -ne 2 ]; then
  usage
fi

readonly SRC="$1"
readonly DST="$2"

# Run a shell command on a host
on() {
  local host="$1"
  shift
  ssh -o BatchMode=yes "$SSH_USER@$host" "$@"
}

log() {
  echo "==> $*" >&2
}

# Stop the app on both hosts: no writes during the copy
stop_app() {
  local host="$1"
  log "Stop app containers on $host"
  on "$host" "docker stop ${APP_CONTAINERS[*]} 2>/dev/null || true"
}

# Replace the destination database with a dump of the source one.
# pg_restore of a newer major reads dumps of older ones (e.g. 14 → 19).
copy_db() {
  log "Recreate database $DB_NAME on $DST"
  on "$DST" "docker exec $PG_CONTAINER psql -U postgres -v ON_ERROR_STOP=1 \
    -c 'DROP DATABASE IF EXISTS $DB_NAME WITH (FORCE)' \
    -c 'CREATE DATABASE $DB_NAME OWNER $DB_OWNER'"

  log "Copy database $SRC → $DST"
  on "$SRC" "docker exec $PG_CONTAINER pg_dump -Fc -U postgres $DB_NAME" |
    on "$DST" "docker exec -i $PG_CONTAINER pg_restore -U postgres \
      -d $DB_NAME --no-owner --role=$DB_OWNER --exit-on-error"
}

# Copy a directory, keeping numeric owners (e.g. 991, the mastodon user)
copy_dir() {
  local dir="$1"
  log "Copy $dir $SRC → $DST"
  on "$DST" "mkdir -p $dir && find $dir -mindepth 1 -delete"
  on "$SRC" "tar -C $dir --numeric-owner -cf - ." |
    on "$DST" "tar -C $dir --numeric-owner -xpf -"
}

# Copy Redis (home feeds, queues): save on source, swap file on stopped dest
copy_redis() {
  log "Save Redis on $SRC"
  on "$SRC" "docker exec $REDIS_CONTAINER redis-cli SAVE"

  on "$DST" "docker stop $REDIS_CONTAINER"
  copy_dir "$REDIS_DATA_DIR"
  on "$DST" "docker start $REDIS_CONTAINER"
}

start_app() {
  log "Start app containers on $DST"
  on "$DST" "docker start ${APP_CONTAINERS[*]}"
}

# Compare row counts: a cheap sign that the restore is complete
count_rows() {
  local host="$1"
  on "$host" "docker exec $PG_CONTAINER psql -U postgres -d $DB_NAME -Atc \
    \"SELECT (SELECT count(*) FROM accounts) || ' accounts, ' ||
             (SELECT count(*) FROM statuses) || ' statuses, ' ||
             (SELECT count(*) FROM media_attachments) || ' media'\""
}

check() {
  local src_rows dst_rows
  src_rows="$(count_rows "$SRC")"
  dst_rows="$(count_rows "$DST")"
  log "Source:      $src_rows"
  log "Destination: $dst_rows"

  if [ "$src_rows" != "$dst_rows" ]; then
    log "MISMATCH: check the destination before switching DNS"
    exit 1
  fi
}

main() {
  stop_app "$SRC"
  stop_app "$DST"

  copy_db
  copy_dir "$MEDIA_DIR"
  copy_redis
  check

  start_app
  log "Done. $SRC app stays stopped. Point DNS to $DST."
}

main
