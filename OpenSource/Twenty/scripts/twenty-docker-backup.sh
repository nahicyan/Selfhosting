#!/bin/bash
# shellcheck disable=SC2016  # $POSTGRES_* in single quotes expand inside the db container
set -euo pipefail
# =============================================================================
# Twenty Docker Backup Script
# =============================================================================
# Snapshots an instance installed by twenty-docker-install.sh:
#   <backup-root>/twenty/<domain>/<date-n-time>/postgres/twenty.sql.gz
#   <backup-root>/twenty/<domain>/<date-n-time>/files/local-storage.tar.gz
#   <backup-root>/twenty/<domain>/<date-n-time>/config/.env
#   <backup-root>/twenty/<domain>/<date-n-time>/config/docker-compose.yml
#   <backup-root>/twenty/<domain>/<date-n-time>/manifest.txt
#   <backup-root>/twenty/<domain>/<date-n-time>/SHA256SUMS
#
# postgres/   pg_dump of the database, as in Twenty's own backup docs
#             (pg_dump -U postgres default), run inside the db container so
#             pg_dump always matches the server. Every workspace, record,
#             user, setting and admin-panel config value is in here. pg_dump
#             reads one consistent snapshot, so Twenty stays up.
# files/      The server-local-data volume: uploaded files, avatars and
#             attachments (STORAGE_TYPE=local). Taken AFTER the dump, so a file
#             uploaded in between is an unused extra, never a record pointing
#             at a missing file. With S3 storage the files are in the bucket:
#             back that up with your provider.
# config/     .env holds ENCRYPTION_KEY. Twenty encrypts OAuth tokens, app
#             variables and 2FA secrets in the database with it, so the dump is
#             only fully usable with this .env. docker-compose.yml is a
#             reference copy; the restore does not put it back.
# SHA256SUMS  Checked by the restore before it changes anything.
#
# Not archived: Redis (cache and job queues only; the server rebuilds both)
# and Nginx/TLS (the installer writes the vhost, certbot re-issues the
# certificate).
#
# Unattended (cron) mode - set both to skip every prompt:
#   TWENTY_BACKUP_ROOT    backup root, e.g. /home/backup
#   TWENTY_INSTANCE_DIR   instance directory, e.g. /var/www/docker/twenty/crm.example.com
#   TWENTY_BACKUP_KEEP    snapshots to keep per domain (default 7; 0 = never prune)
# Example crontab line (as the user that owns the instance, in the docker group):
#   15 3 * * * TWENTY_BACKUP_ROOT=/home/backup TWENTY_INSTANCE_DIR=/var/www/docker/twenty/crm.example.com /path/to/twenty-docker-backup.sh >> $HOME/twenty-backup.log 2>&1
#
# A lock file in the instance directory stops two backups, or a backup and a
# restore, from running against the same instance at once.
# =============================================================================

DEFAULT_BACKUP_ROOT="/home/backup"
DEFAULT_TWENTY_PATH="/var/www/docker/twenty"
RETAIN_COUNT="${TWENTY_BACKUP_KEEP:-7}"
# Internal: twenty-docker-restore.sh sets these for its pre-restore snapshot,
# which it takes while already holding the instance lock.
SNAPSHOT_TYPE="${TWENTY_BACKUP_TYPE:-backup}"
LOCK_HELD="${TWENTY_BACKUP_LOCK_HELD:-false}"

UNATTENDED=false
[[ -n "${TWENTY_BACKUP_ROOT:-}" && -n "${TWENTY_INSTANCE_DIR:-}" ]] && UNATTENDED=true

BACKUP_DEST=""
BACKUP_DONE=false

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "Error: $*" >&2; exit 1; }

_human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"; }

# A key from .env, with one layer of matching quotes removed. Read, never
# sourced: nothing from .env should leak into this shell.
_env_get() {  # _env_get <file> <key>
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

# Every failure after the snapshot directory exists removes it, so a partial
# snapshot is never mistaken for a good one during a restore.
_on_exit() {
  local rc=$?
  if [[ $rc -ne 0 && "$BACKUP_DONE" != "true" && -n "$BACKUP_DEST" && -d "$BACKUP_DEST" ]]; then
    echo "" >&2
    echo "Backup failed (exit $rc) - removing incomplete $BACKUP_DEST" >&2
    rm -rf "$BACKUP_DEST"
  fi
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo ""
echo "=====> Twenty Backup"
echo "========================================"
$UNATTENDED && echo "Unattended mode ($(date -Iseconds))"

for cmd in docker gzip tar sed awk find sort df numfmt flock sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
docker compose version >/dev/null 2>&1 || _die "the Docker Compose plugin ('docker compose') is required."
docker info >/dev/null 2>&1 || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"
[[ "$RETAIN_COUNT" =~ ^[0-9]+$ ]] || _die "TWENTY_BACKUP_KEEP must be a number (0 = never prune)."

# ── 1. Where to save the backup ───────────────────────────────────────────────
if [[ -n "${TWENTY_BACKUP_ROOT:-}" ]]; then
  BACKUP_ROOT="$TWENTY_BACKUP_ROOT"
else
  echo "Choose the directory where you want to save the backup:"
  echo "  1) Default: $DEFAULT_BACKUP_ROOT"
  echo "  2) Custom path"
  read -rp "Select [1/2]: " BACKUP_CHOICE
  if [ "$BACKUP_CHOICE" = "2" ]; then
    read -rep "Enter custom backup directory: " BACKUP_ROOT
    BACKUP_ROOT="${BACKUP_ROOT/#\~/$HOME}"
  else
    BACKUP_ROOT="$DEFAULT_BACKUP_ROOT"
  fi
fi
BACKUP_ROOT="${BACKUP_ROOT%/}"
[[ "$BACKUP_ROOT" = /* ]] || _die "the backup directory must be an absolute path."

if [ ! -d "$BACKUP_ROOT" ]; then
  if $UNATTENDED; then
    mkdir -p "$BACKUP_ROOT" || _die "cannot create $BACKUP_ROOT."
  else
    read -rp "Directory '$BACKUP_ROOT' does not exist. Create it? [y/N]: " CREATE_DIR
    [[ "$CREATE_DIR" =~ ^[Yy]$ ]] || { echo "Aborting."; exit 1; }
    mkdir -p "$BACKUP_ROOT" 2>/dev/null || sudo mkdir -p "$BACKUP_ROOT"
    [ -w "$BACKUP_ROOT" ] || sudo chown "$(id -u):$(id -g)" "$BACKUP_ROOT"
    echo "Created directory: $BACKUP_ROOT"
  fi
fi
[ -w "$BACKUP_ROOT" ] || _die "$BACKUP_ROOT is not writable by $(id -un)."

# ── 2. Pick the instance ──────────────────────────────────────────────────────
if [[ -n "${TWENTY_INSTANCE_DIR:-}" ]]; then
  INSTANCE_DIR="${TWENTY_INSTANCE_DIR%/}"
else
  echo ""
  echo "Where are your Twenty instances located?"
  echo "  1) Default: $DEFAULT_TWENTY_PATH"
  echo "  2) Custom path"
  read -rp "Select [1/2]: " LOCATION_CHOICE
  if [ "$LOCATION_CHOICE" = "2" ]; then
    read -rep "Enter custom Twenty base path: " TWENTY_BASE_PATH
    TWENTY_BASE_PATH="${TWENTY_BASE_PATH/#\~/$HOME}"
  else
    TWENTY_BASE_PATH="$DEFAULT_TWENTY_PATH"
  fi
  TWENTY_BASE_PATH="${TWENTY_BASE_PATH%/}"
  [ -d "$TWENTY_BASE_PATH" ] || _die "Directory '$TWENTY_BASE_PATH' not found."

  # An instance is a directory with Twenty's docker-compose.yml next to a .env.
  INSTANCES=()
  for f in "$TWENTY_BASE_PATH"/*/docker-compose.yml; do
    if [ -r "${f%/*}/.env" ] && grep -q 'twentycrm/twenty' "$f"; then
      INSTANCES+=("${f%/*}")
    fi
  done
  [ ${#INSTANCES[@]} -gt 0 ] || _die "No Twenty instances found in '$TWENTY_BASE_PATH' (or their .env is not readable by $(id -un))."

  echo ""
  if [ ${#INSTANCES[@]} -eq 1 ]; then
    INSTANCE_DIR="${INSTANCES[0]}"
    echo "Using instance: $(basename "$INSTANCE_DIR")  ($INSTANCE_DIR)"
  else
    echo "Found instances:"
    for i in "${!INSTANCES[@]}"; do
      echo "  $((i+1))) $(basename "${INSTANCES[$i]}")  (${INSTANCES[$i]})"
    done
    echo ""
    read -rp "Select instance number: " INST_NUM
    if ! [[ "$INST_NUM" =~ ^[0-9]+$ ]] || [ "$INST_NUM" -lt 1 ] || [ "$INST_NUM" -gt "${#INSTANCES[@]}" ]; then
      _die "Invalid selection."
    fi
    INSTANCE_DIR="${INSTANCES[$((INST_NUM-1))]}"
  fi
fi

ENV_FILE="$INSTANCE_DIR/.env"
[ -f "$INSTANCE_DIR/docker-compose.yml" ] || _die "$INSTANCE_DIR/docker-compose.yml not found."
[ -r "$ENV_FILE" ] || _die "cannot read $ENV_FILE."
SERVER_URL="$(_env_get "$ENV_FILE" SERVER_URL)"
DOMAIN="${SERVER_URL#*://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN%%:*}"
PROJECT="$(_env_get "$ENV_FILE" COMPOSE_PROJECT_NAME)"
[ -n "$DOMAIN" ] && [ -n "$PROJECT" ] \
  || _die "no SERVER_URL or COMPOSE_PROJECT_NAME in $ENV_FILE - not an instance from twenty-docker-install.sh?"

# Run from the instance directory, like the commands the installer prints.
cd "$INSTANCE_DIR"

# Upstream's compose file forwards optional variables .env leaves unset, and
# Compose warns about each one on every call. Blank is what it passes anyway,
# so set exactly those to blank for this script's own calls.
for v in $(docker compose config 2>&1 >/dev/null | sed -nE 's/.*The \\?"([A-Za-z_][A-Za-z0-9_]*)\\?" variable is not set.*/\1/p' | sort -u); do
  export "$v="
done

# A shell command inside the db container. -h 127.0.0.1: the official postgres
# image trusts loopback, so no password is needed. exec would otherwise attach
# this script's stdin, hence </dev/null.
pg() { docker compose exec -T db sh -c "$1" </dev/null; }
# One query, sent on stdin so its quotes need no escaping. Prints bare values.
sql() { docker compose exec -T db sh -c 'psql -X -q -tA -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<< "$1"; }

# The real Docker volume behind a Compose volume, found by Compose's labels.
vol_of() {
  docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.volume=$1" | sed -n '1p'
}

# ── 3. Lock ───────────────────────────────────────────────────────────────────
if [ "$LOCK_HELD" != "true" ]; then
  exec 9>>"$INSTANCE_DIR/.maintenance.lock" || _die "cannot open $INSTANCE_DIR/.maintenance.lock."
  flock -n 9 || _die "another backup or restore of $DOMAIN is running (lock: $INSTANCE_DIR/.maintenance.lock)."
fi

# ── 4. What there is to back up ───────────────────────────────────────────────
[ -n "$(docker compose ps -q db 2>/dev/null || true)" ] \
  || _die "the db service is not running for $DOMAIN. Start it: cd $INSTANCE_DIR && docker compose up -d"

FILES_VOL="$(vol_of server-local-data)"
[ -n "$FILES_VOL" ] || _die "the server-local-data volume of project $PROJECT was not found."

# The instance's own image reads the files volume (as root, no network): it is
# already on this host, so the backup needs nothing from Docker Hub.
SERVER_CID="$(docker compose ps -aq server 2>/dev/null | head -n1 || true)"
[ -n "$SERVER_CID" ] || _die "no server container for $DOMAIN - run: cd $INSTANCE_DIR && docker compose up -d"
HELPER_IMAGE="$(_container_image "$SERVER_CID")"
TWENTY_IMAGE="$(docker inspect -f '{{.Config.Image}}' "$SERVER_CID")"
TWENTY_VERSION="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$HELPER_IMAGE" 2>/dev/null \
  | sed -n 's/^APP_VERSION=//p' | head -n1 || true)"
[[ "$TWENTY_VERSION" =~ ^v[0-9] ]] || TWENTY_VERSION="$(_env_get "$ENV_FILE" TAG)"

files_sh() { docker run --rm --network none --user 0 --entrypoint sh -v "$FILES_VOL":/data:ro "$HELPER_IMAGE" -c "$1"; }

# Twenty can be switched to S3 in the admin panel without touching .env; the
# value then lives in the database. Either way the files are not in the volume.
STORAGE_TYPE="$(sql "SELECT value #>> '{}' FROM core.\"keyValuePair\" WHERE key = 'STORAGE_TYPE' AND type = 'CONFIG_VARIABLE' LIMIT 1" 2>/dev/null | tr -d '\r[:space:]' || true)"
[ -n "$STORAGE_TYPE" ] || STORAGE_TYPE="$(_env_get "$ENV_FILE" STORAGE_TYPE)"
STORAGE_TYPE="${STORAGE_TYPE:-local}"

# ── 5. Sizes and free space ───────────────────────────────────────────────────
DB_BYTES="$(sql "SELECT pg_database_size(current_database())" 2>/dev/null | tr -d '[:space:]' || true)"
[[ "$DB_BYTES" =~ ^[0-9]+$ ]] || _die "could not read the database size from the db container."
FILES_KB="$(files_sh 'du -sk /data' | awk '{print $1}')"
[[ "$FILES_KB" =~ ^[0-9]+$ ]] || _die "could not read the size of the $FILES_VOL volume."

# Upper bound: compression only makes it smaller.
NEED_KB=$(( DB_BYTES / 1024 + FILES_KB + 10240 ))
AVAIL_KB="$(df -Pk "$BACKUP_ROOT" | awk 'NR==2 {print $4}')"

TIMESTAMP="$(date +"%Y-%m-%d-%H-%M-%S")"
DOMAIN_BACKUP_DIR="$BACKUP_ROOT/twenty/$DOMAIN"
DEST="$DOMAIN_BACKUP_DIR/$TIMESTAMP"
[ ! -e "$DEST" ] || _die "$DEST already exists."

echo ""
echo "Instance        : $DOMAIN"
echo "Install dir     : $INSTANCE_DIR"
echo "Twenty          : ${TWENTY_VERSION:-version unknown}  ($TWENTY_IMAGE)"
echo "Database        : $(_human "$DB_BYTES") on disk"
echo "Files           : $(_human $(( FILES_KB * 1024 ))) in volume $FILES_VOL"
[[ "${STORAGE_TYPE^^}" == S_3 || "${STORAGE_TYPE^^}" == S3 ]] \
  && echo "                  NOTE: storage is S3 - uploaded files are in the bucket, not in this backup"
echo "Backup folder   : $DEST"
echo "Keep            : $([ "$RETAIN_COUNT" -eq 0 ] && echo "all snapshots" || echo "last $RETAIN_COUNT snapshots of $DOMAIN")"

if [ "$NEED_KB" -gt "$AVAIL_KB" ]; then
  echo ""
  echo "WARNING: this backup needs up to $(_human $(( NEED_KB * 1024 ))), but only"
  echo "         $(_human $(( AVAIL_KB * 1024 ))) is free on $BACKUP_ROOT."
  $UNATTENDED && _die "not enough free space on $BACKUP_ROOT."
  read -rp "Continue anyway? [y/N]: " ANS_SPACE
  [[ "$ANS_SPACE" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }
fi

if ! $UNATTENDED; then
  echo ""
  read -rp "Proceed with backup? [y/N]: " CONFIRM
  [[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
fi

# ── 6. Snapshot directory ─────────────────────────────────────────────────────
# Everything from here on is created 700/600: the dump and ENCRYPTION_KEY.
umask 077
BACKUP_DEST="$DEST"
mkdir -p "$DEST/postgres" "$DEST/files" "$DEST/config"

# ── 7. Database ───────────────────────────────────────────────────────────────
# --no-owner and --no-privileges keep the dump loadable whatever the role is
# called. Twenty creates no roles or grants of its own.
echo ""
echo "=== Backing up the database ==="
DUMP="$DEST/postgres/twenty.sql.gz"
pg 'pg_dump -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-privileges' | gzip > "$DUMP"
gzip -t "$DUMP"
# pg_dump ends every complete dump with this line, so it also catches truncation.
gunzip -c "$DUMP" | tail -n 20 | grep 'PostgreSQL database dump complete' >/dev/null \
  || _die "the database dump is incomplete (no 'dump complete' trailer)."
echo "Saved: $DUMP ($(du -h "$DUMP" | cut -f1))"

# ── 8. Files ──────────────────────────────────────────────────────────────────
echo ""
echo "=== Backing up files ($FILES_VOL) ==="
FILES_TAR="$DEST/files/local-storage.tar.gz"
# Read-only mount: Twenty keeps running and nothing here can change its files.
files_sh 'tar -czf - -C /data .' > "$FILES_TAR"
tar -tzf "$FILES_TAR" >/dev/null || _die "the files archive is corrupt."
echo "Saved: $FILES_TAR ($(du -h "$FILES_TAR" | cut -f1))"

# ── 9. Configuration ──────────────────────────────────────────────────────────
echo ""
echo "=== Backing up .env and docker-compose.yml ==="
cp "$ENV_FILE" "$DEST/config/.env"
cp docker-compose.yml "$DEST/config/"
echo "Saved: $DEST/config/"

# ── 10. Manifest and checksums ────────────────────────────────────────────────
# Best-effort details; none of them can fail the backup.
PG_VERSION="$(pg 'postgres --version' 2>/dev/null | tr -d '\r' || true)"
MIGRATED_BY="$(sql 'SELECT "executedByVersion" FROM core."upgradeMigration" WHERE "workspaceId" IS NULL ORDER BY "createdAt" DESC LIMIT 1' 2>/dev/null | tr -d '\r' || true)"
WORKSPACES="$(sql 'SELECT count(*) FROM core.workspace' 2>/dev/null | tr -d '\r[:space:]' || true)"
USERS="$(sql 'SELECT count(*) FROM core."user"' 2>/dev/null | tr -d '\r[:space:]' || true)"
{
  echo "Twenty backup manifest"
  echo "Created         : $(date -Iseconds)"
  echo "Type            : $SNAPSHOT_TYPE"
  echo "Domain          : $DOMAIN"
  echo "Install dir     : $INSTANCE_DIR"
  echo "Compose project : $PROJECT"
  echo "Twenty version  : ${TWENTY_VERSION:-unknown}"
  echo "Twenty image    : $TWENTY_IMAGE"
  echo "Migrated by     : ${MIGRATED_BY:-unknown}"
  echo "PostgreSQL      : ${PG_VERSION:-unknown}"
  echo "Workspaces      : ${WORKSPACES:-?}"
  echo "Users           : ${USERS:-?}"
  echo "Storage         : $STORAGE_TYPE"
  echo "postgres/       : twenty.sql.gz (pg_dump of the database, verified complete)"
  echo "files/          : local-storage.tar.gz (the server-local-data volume)"
  echo "config/         : .env (ENCRYPTION_KEY - keep it with the dump), reference docker-compose.yml"
} > "$DEST/manifest.txt"
# shellcheck disable=SC2094  # find skips SHA256SUMS itself
(cd "$DEST" && find . -type f ! -name SHA256SUMS -printf '%P\n' | sort | xargs -d '\n' sha256sum > SHA256SUMS)
BACKUP_DONE=true

# ── 11. Prune old snapshots for this domain ───────────────────────────────────
# Only directories named like a timestamp are considered, oldest first out.
if [ "$RETAIN_COUNT" -gt 0 ]; then
  mapfile -t OLD_SNAPSHOTS < <(find "$DOMAIN_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
    -regextype posix-extended -regex '.*/[0-9]{4}(-[0-9]{2}){5}' | sort -r | tail -n +$((RETAIN_COUNT + 1)))
  if [ ${#OLD_SNAPSHOTS[@]} -gt 0 ]; then
    echo ""
    echo "Pruning old snapshots (keeping last $RETAIN_COUNT)..."
    for OLD in "${OLD_SNAPSHOTS[@]}"; do
      echo "  Removing: $OLD"
      rm -rf "$OLD"
    done
  fi
fi

echo ""
echo "Backup complete: $DEST"
echo ""
cat "$DEST/manifest.txt"
