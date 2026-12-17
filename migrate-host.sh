#!/usr/bin/env bash
#
# Move a Mastodon instance (database, media files, Redis) to another host.
#
#   ./migrate-host.sh [--no-start] <source-host> <destination-host>
#   e.g. ./migrate-host.sh 86.119.28.138 86.119.64.85
#
#   --no-start  Leave the app stopped on the destination after the copy.
#
# The source sends the data directly to the destination, with the SSH agent of
# this machine (ssh -A).
#
#   ┌─────────────┐ ssh -A ┌────────┐      ssh      ┌─────────────┐
#   │ workstation │ ─────▶ │ source │ ────────────▶ │ destination │
#   └─────────────┘        └────────┘               └─────────────┘
#                           pg_dump  ────────────▶  pg_restore
#                           tar media ───────────▶  untar
#                           redis dump.rdb ──────▶  redis data dir
#
# The media cache is not copied, and is kept on the destination: copy it
# before, with rsync, to shorten the downtime.
#
# Prerequisites:
# - Source can open SSH to the destination, and knows its host key.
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
readonly CACHE_NAME=cache # In MEDIA_DIR
readonly REDIS_DATA_DIR=/srv/mastodon/redis/data

usage() {
  echo "Usage: $0 [--no-start] <source-host> <destination-host>" >&2
  exit 1
}

start_mode=start
if [ "${1:-}" = "--no-start" ]; then
  start_mode=no-start
  shift
fi
readonly start_mode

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

# Pipe a command on the source into a command on the destination, directly
push() {
  local produce="$1" consume="$2"
  ssh -A -o BatchMode=yes "$SSH_USER@$SRC" "set -o pipefail; $produce |
    ssh -o BatchMode=yes $SSH_USER@$DST $(printf '%q' "$consume")"
}

log() {
  echo "==> $*" >&2
}

# Fail before the downtime if the source cannot reach the destination
check_link() {
  log "Check SSH $SRC → $DST"
  if ! push true true; then
    log "$SRC cannot open SSH to $DST: check ssh-add -l, and known_hosts on $SRC"
    exit 1
  fi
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
  push "docker exec $PG_CONTAINER pg_dump -Fc -U postgres $DB_NAME" \
    "docker exec -i $PG_CONTAINER pg_restore -U postgres \
      -d $DB_NAME --no-owner --role=$DB_OWNER --exit-on-error"
}

# Replace a directory, keeping numeric owners (e.g. 991, the mastodon user).
# Its media cache, if any, is neither sent nor deleted.
copy_dir() {
  local dir="$1"
  log "Copy $dir $SRC → $DST"
  on "$DST" "mkdir -p $dir && find $dir -mindepth 1 -maxdepth 1 \
    ! -name $CACHE_NAME -exec rm -rf {} +"
  push "tar -C $dir --anchored --exclude=./$CACHE_NAME --numeric-owner -cf - ." \
    "tar -C $dir --numeric-owner -xpf -"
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
  check_link
  stop_app "$SRC"
  stop_app "$DST"

  copy_db
  copy_dir "$MEDIA_DIR"
  copy_redis
  check

  if [ "$start_mode" = no-start ]; then
    log "Done. App stopped on both hosts: start it on $DST, then switch DNS."
    return
  fi

  start_app
  log "Done. $SRC app stays stopped. Point DNS to $DST."
}

main
