#!/bin/bash
# shellcheck disable=SC2016  # $POSTGRES_* in single quotes expand inside the db container
set -euo pipefail
# =============================================================================
# Twenty Docker Restore Script
# =============================================================================
# Restores a snapshot made by twenty-docker-backup.sh into an instance
# installed by twenty-docker-install.sh:
#   <backup-root>/twenty/<domain>/<date-n-time>/postgres/twenty.sql.gz
#   <backup-root>/twenty/<domain>/<date-n-time>/files/local-storage.tar.gz
#   <backup-root>/twenty/<domain>/<date-n-time>/config/.env
#
# The database and the files are always restored together: file records in
# the database point at stored files, and either half alone leaves broken
# avatars and attachments. Two modes:
#
#   1) Full recovery - .env + database + files. A new server, or rolling the
#                      whole instance back. The target must have the
#                      snapshot's domain.
#   2) Data only     - database + files; the target's .env stays. Undoing a
#                      deletion or a bad upgrade on the same install. Refused
#                      when the target's ENCRYPTION_KEY is not the snapshot's:
#                      secrets in the database are encrypted with it.
#
# The Twenty version never changes here: TAG stays the target's, so the image
# keeps matching the target's docker-compose.yml. It must be the snapshot's
# version or newer (Twenty migrates forward only, on start). To undo an
# upgrade, set TAG in .env back to the snapshot's version first.
#
# To recover onto a NEW server: run twenty-docker-install.sh with the SAME
# domain, then choose Full recovery here.
#
# What happens, in order:
#   1. The snapshot is verified (SHA256SUMS, the dump's trailer, the archive)
#      and the versions are compared - before anything changes.
#   2. A safety snapshot of the target is taken with twenty-docker-backup.sh,
#      so the restore can itself be undone with this script.
#   3. Twenty (server + worker) is stopped. Full recovery puts back .env; when
#      its database credentials differ from the target's (a fresh install),
#      the db-data volume is re-created, because Postgres only reads them when
#      its volume is first initialised.
#   4. The database is dropped, re-created and loaded in one transaction.
#   5. The server-local-data volume is emptied and unpacked from the archive.
#   6. Twenty starts, runs pending migrations, and must report healthy.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$SCRIPT_DIR/twenty-docker-backup.sh"

DEFAULT_BACKUP_ROOT="/home/backup"
DEFAULT_TWENTY_PATH="/var/www/docker/twenty"
RELEASE_TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'

CHANGED=false   # true once the target is touched (Twenty stopped)
SAFETY_DEST=""
INSTANCE_DIR=""
BLANKED=()

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "Error: $*" >&2; exit 1; }

_nice_date() {
  local stamp="$1" yr mo dy hr mn sc
  IFS='-' read -r yr mo dy hr mn sc <<< "$stamp"
  date -d "${yr}-${mo}-${dy} ${hr}:${mn}:${sc}" "+%B %-d, %Y, %I:%M %p" 2>/dev/null || echo "$stamp"
}

_manifest_get() {  # _manifest_get <snapshot-dir> <key>
  sed -n "s/^${2}[[:space:]]*:[[:space:]]*//p" "$1/manifest.txt" 2>/dev/null | head -n1 || true
}

_version_ge() {  # _version_ge <a> <b>  ->  true when a >= b (leading v ignored)
  local a="${1#v}" b="${2#v}"
  [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -n1)" = "$b" ]
}

_env_get() {  # _env_get <file> <key> - read, not sourced (see the backup script)
  local v
  v="$(sed -n "s/^${2}=//p" "$1" | tail -n1)"
  if [[ "$v" == \'*\' || "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s' "$v"
}

# The image a container runs, as something `docker run` accepts. Under Docker's
# containerd image store, a container started from a locally built image (such
# as the custom web app's) records an image ID Docker cannot resolve later, so
# fall back to the name it was started from.
_container_image() {  # _container_image <container-id>
  local ref
  ref="$(docker inspect -f '{{.Image}}' "$1")"
  if ! docker image inspect "$ref" >/dev/null 2>&1; then
    ref="$(docker inspect -f '{{.Config.Image}}' "$1")"
  fi
  printf '%s' "$ref"
}

# Upstream's compose file forwards optional variables .env leaves unset, and
# Compose warns about each one on every call. Blank is what it passes anyway,
# so set exactly those to blank for this script's own calls. Re-run whenever
# .env changes: a stale blank would override a value the new .env sets.
_quiet_compose() {
  local v
  for v in "${BLANKED[@]}"; do unset "$v"; done
  BLANKED=()
  for v in $(docker compose config 2>&1 >/dev/null | sed -nE 's/.*The \\?"([A-Za-z_][A-Za-z0-9_]*)\\?" variable is not set.*/\1/p' | sort -u); do
    export "$v="
    BLANKED+=("$v")
  done
}

_on_exit() {
  local rc=$?
  [[ $rc -eq 0 ]] && return
  echo "" >&2
  echo "Restore FAILED (exit $rc)." >&2
  if ! $CHANGED; then
    echo "Nothing was changed on the target." >&2
    return
  fi
  echo "Twenty may be stopped. Logs: cd $INSTANCE_DIR && docker compose logs" >&2
  if [[ -n "$SAFETY_DEST" ]]; then
    echo "The target's previous state is in: $SAFETY_DEST" >&2
    echo "Restore it with this script to undo." >&2
  fi
  echo "The snapshot itself is untouched: fix the cause and run this script again." >&2
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo ""
echo "=====> Twenty Restore"
echo "========================================"

for cmd in docker gzip tar sed awk find sort curl flock sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
docker compose version >/dev/null 2>&1 || _die "the Docker Compose plugin ('docker compose') is required."
docker info >/dev/null 2>&1 || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"
[ -x "$BACKUP_SCRIPT" ] || _die "twenty-docker-backup.sh not found next to this script (needed for the safety snapshot)."

# ── 1. Backup base directory ──────────────────────────────────────────────────
echo "Choose the directory where your backups are located:"
echo "  1) Default: $DEFAULT_BACKUP_ROOT"
echo "  2) Custom path"
read -rp "Select [1/2]: " BACKUP_BASE_CHOICE
if [ "$BACKUP_BASE_CHOICE" = "2" ]; then
  read -rep "Enter custom backup base path: " BACKUP_ROOT
  BACKUP_ROOT="${BACKUP_ROOT/#\~/$HOME}"
else
  BACKUP_ROOT="$DEFAULT_BACKUP_ROOT"
fi
BACKUP_ROOT="${BACKUP_ROOT%/}"

TWENTY_BACKUPS_DIR="$BACKUP_ROOT/twenty"
[ -d "$TWENTY_BACKUPS_DIR" ] || _die "'$TWENTY_BACKUPS_DIR' not found."

# ── 2. Domain the backup came from ────────────────────────────────────────────
echo ""
mapfile -t DOMAIN_DIRS < <(find "$TWENTY_BACKUPS_DIR" -mindepth 1 -maxdepth 1 -type d | sort)
[ ${#DOMAIN_DIRS[@]} -gt 0 ] || _die "No domain backup folders found in '$TWENTY_BACKUPS_DIR'."

if [ ${#DOMAIN_DIRS[@]} -eq 1 ]; then
  DOMAIN_DIR="${DOMAIN_DIRS[0]}"
  echo "Using backup folder: $(basename "$DOMAIN_DIR")"
else
  echo "Found backup folders:"
  for i in "${!DOMAIN_DIRS[@]}"; do
    echo "  $((i+1))) $(basename "${DOMAIN_DIRS[$i]}")"
  done
  echo ""
  read -rp "Select domain number: " DOM_NUM
  if ! [[ "$DOM_NUM" =~ ^[0-9]+$ ]] || [ "$DOM_NUM" -lt 1 ] || [ "$DOM_NUM" -gt "${#DOMAIN_DIRS[@]}" ]; then
    _die "Invalid selection."
  fi
  DOMAIN_DIR="${DOMAIN_DIRS[$((DOM_NUM-1))]}"
fi

# ── 3. Snapshot ───────────────────────────────────────────────────────────────
mapfile -t SNAPSHOTS < <(find "$DOMAIN_DIR" -mindepth 1 -maxdepth 1 -type d \
  -regextype posix-extended -regex '.*/[0-9]{4}(-[0-9]{2}){5}' | sort -r)
[ ${#SNAPSHOTS[@]} -gt 0 ] || _die "No backup snapshots found in '$(basename "$DOMAIN_DIR")'."

echo ""
printf "  %-4s %-28s %-9s %-10s %-9s %-9s %s\n" "#" "Date" "Version" "Workspaces" "Database" "Files" "Note"
printf "  %-4s %-28s %-9s %-10s %-9s %-9s %s\n" "----" "----------------------------" "---------" "----------" "---------" "---------" "----"
for i in "${!SNAPSHOTS[@]}"; do
  S="${SNAPSHOTS[$i]}"
  DB_S="--";    [ -f "$S/postgres/twenty.sql.gz" ]        && DB_S="$(du -h "$S/postgres/twenty.sql.gz" | cut -f1)"
  FILES_S="--"; [ -f "$S/files/local-storage.tar.gz" ]    && FILES_S="$(du -h "$S/files/local-storage.tar.gz" | cut -f1)"
  NOTE=""
  [ "$(_manifest_get "$S" "Type")" = "pre-restore safety snapshot" ] && NOTE="pre-restore"
  [ -f "$S/SHA256SUMS" ] || NOTE="incomplete?"
  printf "  %-4s %-28s %-9s %-10s %-9s %-9s %s\n" "$((i+1)))" "$(_nice_date "$(basename "$S")")" \
    "$(_manifest_get "$S" "Twenty version")" "$(_manifest_get "$S" "Workspaces")" "$DB_S" "$FILES_S" "$NOTE"
done

echo ""
read -rp "Select backup number to restore: " TS_NUM
if ! [[ "$TS_NUM" =~ ^[0-9]+$ ]] || [ "$TS_NUM" -lt 1 ] || [ "$TS_NUM" -gt "${#SNAPSHOTS[@]}" ]; then
  _die "Invalid selection."
fi

SNAPSHOT_DIR="${SNAPSHOTS[$((TS_NUM-1))]}"
SNAP_DUMP="$SNAPSHOT_DIR/postgres/twenty.sql.gz"
SNAP_FILES="$SNAPSHOT_DIR/files/local-storage.tar.gz"
SNAP_ENV="$SNAPSHOT_DIR/config/.env"
SNAP_DOMAIN="$(_manifest_get "$SNAPSHOT_DIR" "Domain")"
SNAP_VERSION="$(_manifest_get "$SNAPSHOT_DIR" "Twenty version")"
[[ "$SNAP_VERSION" =~ $RELEASE_TAG_PATTERN ]] || SNAP_VERSION=""
for f in "$SNAP_DUMP" "$SNAP_FILES" "$SNAP_ENV" "$SNAPSHOT_DIR/SHA256SUMS"; do
  [ -f "$f" ] || _die "this snapshot has no ${f#"$SNAPSHOT_DIR"/} - pick another one."
done

# ── 4. Verify the snapshot before anything changes ────────────────────────────
echo ""
echo "Verifying the snapshot..."
(cd "$SNAPSHOT_DIR" && sha256sum --quiet -c SHA256SUMS) || _die "$SNAPSHOT_DIR failed its checksum test - pick another snapshot."
gunzip -c "$SNAP_DUMP" | tail -n 20 | grep 'PostgreSQL database dump complete' >/dev/null \
  || _die "$SNAP_DUMP is incomplete (no 'dump complete' trailer)."
tar -tzf "$SNAP_FILES" >/dev/null || _die "$SNAP_FILES is corrupt."
echo "  OK"

# ── 5. Target instance ────────────────────────────────────────────────────────
echo ""
read -rep "Twenty instances base path [$DEFAULT_TWENTY_PATH]: " TWENTY_BASE_PATH
TWENTY_BASE_PATH="${TWENTY_BASE_PATH:-$DEFAULT_TWENTY_PATH}"
TWENTY_BASE_PATH="${TWENTY_BASE_PATH/#\~/$HOME}"
TWENTY_BASE_PATH="${TWENTY_BASE_PATH%/}"
[ -d "$TWENTY_BASE_PATH" ] || _die "'$TWENTY_BASE_PATH' not found."

TARGETS=()
for f in "$TWENTY_BASE_PATH"/*/docker-compose.yml; do
  if [ -r "${f%/*}/.env" ] && grep -q 'twentycrm/twenty' "$f"; then
    TARGETS+=("${f%/*}")
  fi
done
[ ${#TARGETS[@]} -gt 0 ] || _die "No Twenty instances found in '$TWENTY_BASE_PATH' - install one first with twenty-docker-install.sh."

echo ""
if [ ${#TARGETS[@]} -eq 1 ]; then
  INSTANCE_DIR="${TARGETS[0]}"
  echo "Target instance: $(basename "$INSTANCE_DIR")  ($INSTANCE_DIR)"
else
  echo "Found instances:"
  for i in "${!TARGETS[@]}"; do
    echo "  $((i+1))) $(basename "${TARGETS[$i]}")  (${TARGETS[$i]})"
  done
  echo ""
  read -rp "Select instance number to restore INTO: " TGT_NUM
  if ! [[ "$TGT_NUM" =~ ^[0-9]+$ ]] || [ "$TGT_NUM" -lt 1 ] || [ "$TGT_NUM" -gt "${#TARGETS[@]}" ]; then
    _die "Invalid selection."
  fi
  INSTANCE_DIR="${TARGETS[$((TGT_NUM-1))]}"
fi

ENV_FILE="$INSTANCE_DIR/.env"
SERVER_URL="$(_env_get "$ENV_FILE" SERVER_URL)"
DOMAIN="${SERVER_URL#*://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN%%:*}"
PROJECT="$(_env_get "$ENV_FILE" COMPOSE_PROJECT_NAME)"
[ -n "$DOMAIN" ] && [ -n "$PROJECT" ] \
  || _die "no SERVER_URL or COMPOSE_PROJECT_NAME in $ENV_FILE - not an instance from twenty-docker-install.sh?"

# Run from the instance directory, like the commands the installer prints:
# Compose re-reads .env on every call, so a restored one applies to the very
# next command.
cd "$INSTANCE_DIR"
_quiet_compose

# -T: no TTY, so stdin can carry the dump. -h 127.0.0.1 in every client call:
# the official image trusts loopback, and while it initialises a new volume it
# runs a temporary socket-only server, so a TCP probe only succeeds once the
# final server is up.
db_sh() { docker compose exec -T db sh -c "$1"; }
db_ready() { db_sh 'pg_isready -q -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' </dev/null >/dev/null 2>&1; }

wait_db() {
  echo -n "Waiting for PostgreSQL"
  for _ in $(seq 1 60); do
    if db_ready; then
      echo ""
      return 0
    fi
    echo -n "."
    sleep 2
  done
  echo ""
  _die "PostgreSQL did not become ready (cd $INSTANCE_DIR && docker compose logs db)."
}

# The real Docker volume behind a Compose volume, found by Compose's labels.
vol_of() {
  docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.volume=$1" | sed -n '1p'
}

# The version that runs after the restore is TAG in the target's .env: the
# restore ends with `docker compose up -d`, which starts exactly that image.
TARGET_VERSION="$(_env_get "$ENV_FILE" TAG)"
if ! [[ "$TARGET_VERSION" =~ $RELEASE_TAG_PATTERN ]]; then
  SERVER_CID="$(docker compose ps -aq server 2>/dev/null | head -n1 || true)"
  TARGET_VERSION=""
  if [ -n "$SERVER_CID" ]; then
    TARGET_VERSION="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' \
      "$(_container_image "$SERVER_CID")" 2>/dev/null | sed -n 's/^APP_VERSION=//p' | head -n1 || true)"
  fi
fi

# ── 6. What to restore ────────────────────────────────────────────────────────
echo ""
echo "------------------------------------------------------------"
echo "  Full recovery puts back the snapshot's .env (ENCRYPTION_KEY, database"
echo "  password), the database and the files. Use it on a new server or to"
echo "  roll the whole instance back. TAG stays this instance's. If the"
echo "  database password differs from this instance's (a fresh install), the"
echo "  database volume is re-created so that the snapshot's password applies."
echo ""
echo "  Data only puts back the database and the files and keeps this"
echo "  instance's .env. Use it to undo a deletion or a bad upgrade on the same"
echo "  install. It needs this instance to have the snapshot's ENCRYPTION_KEY."
echo "------------------------------------------------------------"
echo ""
echo "What do you want to restore?"
echo "  1) Full recovery (.env + database + files)"
echo "  2) Data only (database + files)"
read -rp "Select [1/2]: " ACTION
case "$ACTION" in
  1) FULL=true ;;
  2) FULL=false ;;
  *) _die "Invalid selection." ;;
esac

if $FULL; then
  # The .env carries the Compose project name and SERVER_URL. Another domain's
  # would start a second stack beside this one, serving the wrong URL.
  SNAP_PROJECT="$(_env_get "$SNAP_ENV" COMPOSE_PROJECT_NAME)"
  [ "$SNAP_PROJECT" = "$PROJECT" ] \
    || _die "this snapshot belongs to '${SNAP_DOMAIN:-$SNAP_PROJECT}' but the target is '$DOMAIN'. Install with the snapshot's domain, or choose 'Data only' on an instance with its ENCRYPTION_KEY."
else
  # APP_SECRET is the legacy key Twenty falls back to without ENCRYPTION_KEY.
  for k in ENCRYPTION_KEY APP_SECRET; do
    [ "$(_env_get "$SNAP_ENV" "$k")" = "$(_env_get "$ENV_FILE" "$k")" ] \
      || _die "this instance's $k is not the snapshot's, so secrets in the restored database would be unreadable. Use 'Full recovery'."
  done
fi

# Postgres only reads its credentials when its volume is first initialised.
_db_creds() { echo "$(_env_get "$1" PG_DATABASE_USER):$(_env_get "$1" PG_DATABASE_PASSWORD):$(_env_get "$1" PG_DATABASE_NAME)"; }
RESET_DB_VOLUME=false
if $FULL && [ "$(_db_creds "$SNAP_ENV")" != "$(_db_creds "$ENV_FILE")" ]; then
  RESET_DB_VOLUME=true
fi

# ── 7. Version check ──────────────────────────────────────────────────────────
if [ -z "$SNAP_VERSION" ] || [ -z "$TARGET_VERSION" ]; then
  echo ""
  echo "WARNING: could not compare versions (snapshot: ${SNAP_VERSION:-unknown}, target: ${TARGET_VERSION:-unknown})."
  read -rp "Restore anyway? [y/N]: " ANS_VER
  [[ "$ANS_VER" =~ ^[Yy]$ ]] || { echo "Restore cancelled."; exit 0; }
elif ! _version_ge "$TARGET_VERSION" "$SNAP_VERSION"; then
  _die "the snapshot is from Twenty $SNAP_VERSION but the target runs $TARGET_VERSION. Twenty migrates forward only - set TAG=$SNAP_VERSION (or newer) in $ENV_FILE, run 'docker compose up -d' there, then restore."
elif [ "$SNAP_VERSION" != "$TARGET_VERSION" ]; then
  echo ""
  echo "NOTE: the snapshot is from Twenty $SNAP_VERSION and the target runs $TARGET_VERSION."
  echo "      Twenty migrates the restored database when it starts, the same as an upgrade."
  echo "      To go back to $SNAP_VERSION instead, cancel, set TAG=$SNAP_VERSION in .env, and run this again."
fi

# ── 8. Summary and confirmation ───────────────────────────────────────────────
echo ""
echo "A safety snapshot saves the target's CURRENT database, files and .env"
echo "to $BACKUP_ROOT/twenty/$DOMAIN/ before anything is replaced, so the restore"
echo "can be undone."
read -rp "Take a safety snapshot first? [Y/n]: " ANS_SAFETY
if [[ "$ANS_SAFETY" =~ ^[Nn]$ ]]; then DO_SAFETY=false; else DO_SAFETY=true; fi

echo ""
echo "==================== RESTORE SUMMARY ===================="
echo "Backup snapshot : $SNAPSHOT_DIR"
echo "  from          : ${SNAP_DOMAIN:-?}, Twenty ${SNAP_VERSION:-?}, $(_manifest_get "$SNAPSHOT_DIR" "Workspaces") workspace(s)"
echo "Target instance : $DOMAIN (Twenty ${TARGET_VERSION:-?})"
echo "Install dir     : $INSTANCE_DIR"
echo "Restoring       : $($FULL && echo ".env (TAG kept at ${TARGET_VERSION:-?}) + ")database + files"
echo "Safety snapshot : $($DO_SAFETY && echo "yes, into $BACKUP_ROOT/twenty/$DOMAIN/" || echo "NO")"
echo "========================================================="
echo ""
echo "WARNING: Twenty is unavailable while this runs. Everything created after the"
echo "         snapshot is lost."
$RESET_DB_VOLUME && echo "WARNING: the database volume is removed and re-created (the .env has other database credentials)."
$DO_SAFETY || echo "WARNING: no safety snapshot - the target's current data cannot be recovered afterwards."
echo ""
read -rp "Type 'restore' to continue: " CONFIRM
[ "$CONFIRM" = "restore" ] || { echo "Restore cancelled."; exit 0; }

# ── 9. Lock ───────────────────────────────────────────────────────────────────
# Shared with the backup script. Waits for a running backup to finish; a
# scheduled backup that starts during the restore fails instead of dumping a
# half-restored database.
exec 9>>"$INSTANCE_DIR/.maintenance.lock" || _die "cannot open $INSTANCE_DIR/.maintenance.lock."
echo ""
echo "Waiting for the instance lock..."
flock -w 600 9 || _die "another backup or restore of $DOMAIN is still running."

# ── 10. Safety snapshot ───────────────────────────────────────────────────────
# Made by the backup script in unattended mode while this script holds the
# lock, with pruning off: pruning could delete the very snapshot being restored.
if $DO_SAFETY; then
  echo ""
  echo "=== Safety snapshot of the target ==="
  docker compose up -d --wait db >/dev/null 2>&1 || true
  SAFETY_LOG="$(mktemp)"
  if TWENTY_BACKUP_ROOT="$BACKUP_ROOT" TWENTY_INSTANCE_DIR="$INSTANCE_DIR" TWENTY_BACKUP_KEEP=0 \
     TWENTY_BACKUP_TYPE="pre-restore safety snapshot" TWENTY_BACKUP_LOCK_HELD=true \
     "$BACKUP_SCRIPT" 2>&1 | tee "$SAFETY_LOG"; then
    SAFETY_DEST="$(sed -n 's/^Backup complete: //p' "$SAFETY_LOG" | tail -n1)"
    rm -f "$SAFETY_LOG"
  else
    rm -f "$SAFETY_LOG"
    echo ""
    echo "The safety snapshot FAILED (see above)."
    read -rp "Continue WITHOUT a safety snapshot? [y/N]: " ANS_NOSAFE
    [[ "$ANS_NOSAFE" =~ ^[Yy]$ ]] || { echo "Restore cancelled."; exit 1; }
  fi
fi

# ── 11. Stop Twenty ───────────────────────────────────────────────────────────
echo ""
echo "=== Stopping Twenty ==="
CHANGED=true
if $RESET_DB_VOLUME; then
  # down keeps the volumes; the database volume, which carries the old
  # credentials, is then removed by hand. server-local-data is not touched here.
  docker compose down
  DB_VOL="$(vol_of db-data)"
  if [ -n "$DB_VOL" ]; then
    docker volume rm "$DB_VOL" >/dev/null
    echo "Removed volume $DB_VOL"
  fi
else
  # As in Twenty's own restore steps: stop server and worker, keep db.
  docker compose stop server worker
  # Redis holds only cache and queued jobs, all about the data being replaced.
  # The server rebuilds the cache and re-registers its cron jobs on start.
  docker compose exec -T redis redis-cli FLUSHALL </dev/null >/dev/null 2>&1 || true
fi

# ── 12. .env ──────────────────────────────────────────────────────────────────
if $FULL; then
  echo ""
  echo "=== Restoring .env ==="
  cp "$SNAP_ENV" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  if [ -n "$TARGET_VERSION" ]; then
    sed -i "s|^TAG=.*|TAG=$TARGET_VERSION|" "$ENV_FILE"
  fi
  _quiet_compose
  echo "Restored: $ENV_FILE (TAG=$(_env_get "$ENV_FILE" TAG))"
fi

# ── 13. Database ──────────────────────────────────────────────────────────────
echo ""
echo "=== Restoring the database ==="
docker compose up -d db
wait_db

# DROP DATABASE cannot run inside a transaction or target the database it is
# connected to, so work from the maintenance database. WITH (FORCE) ends any
# lingering connection.
echo "Re-creating the database..."
db_sh 'psql -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$POSTGRES_USER" -d postgres -v db="$POSTGRES_DB"' <<'SQL'
DROP DATABASE IF EXISTS :"db" WITH (FORCE);
CREATE DATABASE :"db";
SQL

# One transaction: a failure part-way leaves the empty database, not a
# half-loaded one.
echo "Loading the dump..."
gunzip -c "$SNAP_DUMP" \
  | db_sh 'psql -q -v ON_ERROR_STOP=1 --single-transaction -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' >/dev/null
echo "Database restored."

# ── 14. Files ─────────────────────────────────────────────────────────────────
echo ""
echo "=== Restoring files ==="
FILES_VOL="$(vol_of server-local-data)"
if [ -z "$FILES_VOL" ]; then
  # No volume yet: let Compose create it (with its labels) without starting Twenty.
  docker compose up --no-start server >/dev/null
  FILES_VOL="$(vol_of server-local-data)"
fi
[ -n "$FILES_VOL" ] || _die "the server-local-data volume of project $PROJECT could not be found or created."
SERVER_CID="$(docker compose ps -aq server 2>/dev/null | head -n1 || true)"
if [ -z "$SERVER_CID" ]; then
  docker compose up --no-start server >/dev/null
  SERVER_CID="$(docker compose ps -aq server | head -n1)"
fi
HELPER_IMAGE="$(_container_image "$SERVER_CID")"
# Emptied in place (dotfiles included) and unpacked as root, which keeps the
# stored owners: the server runs as uid 1000 and has to write there.
docker run --rm -i --network none --user 0 --entrypoint sh -v "$FILES_VOL":/data "$HELPER_IMAGE" \
  -euc 'find /data -mindepth 1 -delete; tar -xzf - -C /data' < "$SNAP_FILES"
echo "Files restored into $FILES_VOL."

# ── 15. Start Twenty ──────────────────────────────────────────────────────────
# On start the server runs pending migrations, flushes the cache and registers
# its cron jobs before it reports healthy. The worker waits for that, and
# upstream's healthcheck gives up after ~100s, so `up` may fail first: wait for
# the server, then start the worker.
echo ""
echo "=== Starting Twenty ==="
docker compose up -d || echo "    The worker is not started yet - it waits for the server (see below)."

SERVER_CID="$(docker compose ps -aq server | head -n1)"
echo -n "Waiting for Twenty to become healthy"
status="" restarts=0
for _ in $(seq 1 200); do   # 10 minutes
  status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$SERVER_CID" 2>/dev/null || true)"
  restarts="$(docker inspect -f '{{.RestartCount}}' "$SERVER_CID" 2>/dev/null || echo 0)"
  [[ "$status" == healthy || "$restarts" -ge 2 ]] && break
  echo -n "."
  sleep 3
done
echo ""

if [[ "$status" != healthy ]]; then
  echo ""
  echo "---- last 40 lines of the server log ----"
  docker compose logs --no-color --tail 40 server 2>&1 || true
  echo "-----------------------------------------"
  _die "Twenty did not become healthy after the restore$([[ "$restarts" -ge 2 ]] && echo " (the server keeps restarting)")."
fi
docker compose up -d >/dev/null 2>&1 || true
exec 9>&-   # release the lock

WORKER_UP=true
[ -n "$(docker compose ps -q --status running worker 2>/dev/null)" ] || WORKER_UP=false

echo ""
echo "Restore complete. Twenty is healthy."
echo "Instance: https://$DOMAIN"
$WORKER_UP || echo "WARNING: the worker is not running (emails, sync). Check: cd $INSTANCE_DIR && docker compose logs worker"
[ -n "$SAFETY_DEST" ] && echo "The target's previous state is in: $SAFETY_DEST"
echo "Verify by signing in and opening a record with an attachment."
echo ""
