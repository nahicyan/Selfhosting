#!/bin/bash
set -euo pipefail
# =============================================================================
# Nginx Proxy Manager Docker Backup Script
# =============================================================================
# Snapshots an instance installed by nginx-proxy-manager-docker-install.sh:
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/database.sqlite.gz
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/data.tar.gz
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/letsencrypt.tar.gz
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/config/.env
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/config/docker-compose.yml
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/manifest.txt
#   <backup-root>/nginx-proxy-manager/<domain>/<date-n-time>/SHA256SUMS
#
# database.sqlite.gz  Every host, certificate record, access list, user and
#                     setting. Copied with SQLite's online backup API (the
#                     better-sqlite3 module in NPM's own image), so NPM - and
#                     every site behind it - stays up, and the copy is
#                     consistent even mid-write. It has to pass SQLite's
#                     integrity_check before it is kept.
# data.tar.gz         The rest of /data: keys.json (signs logins), the nginx
#                     config NPM generated, nginx/custom/ snippets, custom_ssl/
#                     (uploaded certificates) and access/ (access-list
#                     passwords). Leaves out logs/ and the ACME challenge dir.
# letsencrypt.tar.gz  /etc/letsencrypt: certificates, their keys, renewal
#                     settings and the ACME account. Without it every
#                     certificate has to be issued again, and Let's Encrypt
#                     rate-limits that.
# config/             .env and docker-compose.yml. Install mode 2 reads them.
# manifest.txt        Version and counts, shown by the restore's snapshot list.
# SHA256SUMS          Checked by the restore before it touches anything.
#
# Everything is read through a throwaway container started from the instance's
# own image (root, no network): no sudo, owners and modes kept, and it works
# with NPM stopped as well. The snapshot holds private keys and password
# hashes, so it is written mode 700 / 600.
#
# Unattended (cron) mode - set both to skip every prompt:
#   NPM_BACKUP_ROOT    backup root, e.g. /home/backup
#   NPM_INSTANCE_DIR   instance directory, e.g. /var/www/docker/nginx-proxy-manager/npm.example.com
#   NPM_BACKUP_KEEP    snapshots to keep (default 7; 0 = never prune)
# Example crontab line (nginx-proxy-manager-docker-install.sh offers to add it):
#   45 2 * * * NPM_BACKUP_ROOT=/home/backup NPM_INSTANCE_DIR=/var/www/docker/nginx-proxy-manager/npm.example.com /path/to/nginx-proxy-manager-docker-backup.sh >> $HOME/nginx-proxy-manager-backup.log 2>&1
#
# A lock file in the instance directory stops two backups, or a backup and a
# restore, from running at once.
# =============================================================================

DEFAULT_BACKUP_ROOT="/home/backup"
NPM_BASE="/var/www/docker/nginx-proxy-manager"
RETAIN_COUNT="${NPM_BACKUP_KEEP:-7}"
# Internal: nginx-proxy-manager-docker-restore.sh sets these for its
# pre-restore snapshot, which it takes while already holding the lock.
SNAPSHOT_TYPE="${NPM_BACKUP_TYPE:-backup}"
LOCK_HELD="${NPM_BACKUP_LOCK_HELD:-false}"

UNATTENDED=false
[[ -n "${NPM_BACKUP_ROOT:-}" && -n "${NPM_INSTANCE_DIR:-}" ]] && UNATTENDED=true

DEST=""
DONE=false
umask 077

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "Error: $*" >&2; exit 1; }

# A key from .env with one layer of quotes removed. Read, never sourced.
_env_get() {  # _env_get <file> <key>
  local v
  v="$(sed -n "s/^${2}=//p" "$1" | tail -n1)"
  if [[ "$v" == \'*\' || "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s' "$v"
}

# A failure after the snapshot directory exists removes it, so a partial
# snapshot is never mistaken for a good one during a restore.
_on_exit() {
  local rc=$?
  if [[ $rc -ne 0 && "$DONE" != true && -n "$DEST" && -d "$DEST" ]]; then
    echo "Backup failed (exit $rc) - removing incomplete $DEST" >&2
    rm -rf "$DEST"
  fi
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo ""
echo "=====> Nginx Proxy Manager Backup"
echo "========================================"
$UNATTENDED && echo "Unattended mode ($(date -Iseconds))"

for cmd in docker gzip tar sed awk find sort sha256sum flock; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
docker compose version >/dev/null 2>&1 || _die "the Docker Compose plugin ('docker compose') is required."
docker info >/dev/null 2>&1 || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"
[[ "$RETAIN_COUNT" =~ ^[0-9]+$ ]] || _die "NPM_BACKUP_KEEP must be a number (0 = never prune)."

# ── 1. Where to save the backup ───────────────────────────────────────────────
if [[ -n "${NPM_BACKUP_ROOT:-}" ]]; then
  BACKUP_ROOT="$NPM_BACKUP_ROOT"
else
  echo "Choose the directory where you want to save the backup:"
  echo "  1) Default: $DEFAULT_BACKUP_ROOT"
  echo "  2) Custom path"
  read -rp "Select [1/2]: " ans
  if [ "$ans" = "2" ]; then
    read -rep "Enter custom backup directory: " BACKUP_ROOT
    BACKUP_ROOT="${BACKUP_ROOT/#\~/$HOME}"
  else
    BACKUP_ROOT="$DEFAULT_BACKUP_ROOT"
  fi
fi
BACKUP_ROOT="${BACKUP_ROOT%/}"
[[ "$BACKUP_ROOT" = /* ]] || _die "the backup directory must be an absolute path."
mkdir -p "$BACKUP_ROOT" || _die "cannot create $BACKUP_ROOT."
[ -w "$BACKUP_ROOT" ] || _die "$BACKUP_ROOT is not writable by $(id -un)."

# ── 2. Which instance ─────────────────────────────────────────────────────────
if [[ -n "${NPM_INSTANCE_DIR:-}" ]]; then
  INSTALL_DIR="${NPM_INSTANCE_DIR%/}"
else
  mapfile -t INSTANCES < <(find "$NPM_BASE" -mindepth 2 -maxdepth 2 -name docker-compose.yml -printf '%h\n' 2>/dev/null | sort)
  [ ${#INSTANCES[@]} -gt 0 ] || _die "no instance found in $NPM_BASE."
  if [ ${#INSTANCES[@]} -eq 1 ]; then
    INSTALL_DIR="${INSTANCES[0]}"
  else
    echo ""
    for i in "${!INSTANCES[@]}"; do echo "  $((i+1))) $(basename "${INSTANCES[$i]}")"; done
    read -rp "Select instance number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#INSTANCES[@]} ] || _die "Invalid selection."
    INSTALL_DIR="${INSTANCES[$((n-1))]}"
  fi
fi
ENV_FILE="$INSTALL_DIR/.env"
[ -r "$ENV_FILE" ] || _die "cannot read $ENV_FILE."
DOMAIN="$(_env_get "$ENV_FILE" NPM_DOMAIN)"
[[ -n "$DOMAIN" ]] || _die "NPM_DOMAIN is not set in $ENV_FILE - not an instance from nginx-proxy-manager-docker-install.sh?"

dc() { docker compose --env-file "$ENV_FILE" -f "$INSTALL_DIR/docker-compose.yml" "$@"; }

# The helper runs the image the instance is running. With no container (after
# a `docker compose down`), the image .env names.
APP_CID="$(dc ps -aq app 2>/dev/null || true)"
if [[ -n "$APP_CID" ]]; then
  IMAGE_ID="$(docker inspect -f '{{.Image}}' "$APP_CID")"
  IMAGE="$(docker inspect -f '{{.Config.Image}}' "$APP_CID")"
  STATE="$(docker inspect -f '{{.State.Status}}' "$APP_CID")"
else
  IMAGE="$(_env_get "$ENV_FILE" NPM_IMAGE)"
  IMAGE_ID="$IMAGE"
  STATE="no container"
  docker image inspect "$IMAGE" >/dev/null 2>&1 \
    || _die "$DOMAIN has no container and its image $IMAGE is not on this host. Start it: cd $INSTALL_DIR && docker compose up -d"
fi
NPM_VERSION="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE_ID" \
  | sed -n 's/^NPM_BUILD_VERSION=//p' | head -n1 || true)"

if [[ "$LOCK_HELD" != true ]]; then
  exec 9>"$INSTALL_DIR/.lock"
  flock -w 600 9 || _die "another backup or restore of $DOMAIN is still running."
fi

STAMP="$(date +%Y-%m-%d-%H-%M-%S)"
DEST="$BACKUP_ROOT/nginx-proxy-manager/$DOMAIN/$STAMP"
[ -e "$DEST" ] && { DEST=""; _die "$BACKUP_ROOT/nginx-proxy-manager/$DOMAIN/$STAMP already exists."; }

if ! $UNATTENDED; then
  echo ""
  echo "Instance      : $DOMAIN ($INSTALL_DIR)"
  echo "NPM           : ${NPM_VERSION:-unknown} ($IMAGE, $STATE)"
  echo "Backup folder : $DEST"
  read -rp "Proceed with backup? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { DEST=""; echo "Aborted."; exit 0; }
fi

mkdir -p "$DEST/config"

# ── 3. Database, data and certificates ────────────────────────────────────────
# One helper container writes all three into the snapshot, then hands them to
# the user running this script. Its node prints the counts for the manifest.
# GNU tar exits 1 when a file changed while it was read (a host config being
# rewritten); that is expected on a live instance, 2 is a real error. The
# certificates get no such allowance: a renewal mid-read could pair a new
# certificate with an old key, so that fails the backup instead.
echo ""
echo "=== Database, data and certificates ==="
# shellcheck disable=SC2016  # runs in the helper container's shell
docker run --rm --network none -w /app \
  -v "$INSTALL_DIR/data:/data" -v "$INSTALL_DIR/letsencrypt:/etc/letsencrypt:ro" -v "$DEST:/out" \
  --entrypoint sh "$IMAGE_ID" -c '
    set -e
    umask 077
    [ -f /data/database.sqlite ] || { echo "/data/database.sqlite does not exist - has NPM ever started?" >&2; exit 1; }
    node -e "$1" > /out/counts.tsv
    gzip -n /out/database.sqlite
    rc=0
    tar --warning=no-file-changed --warning=no-file-removed --anchored \
        --exclude=./database.sqlite --exclude="./database.sqlite-*" \
        --exclude=./logs --exclude=./letsencrypt-acme-challenge \
        -czf /out/data.tar.gz -C /data . || rc=$?
    [ "$rc" -le 1 ]
    tar -czf /out/letsencrypt.tar.gz -C /etc/letsencrypt .
    chown "$2" /out/database.sqlite.gz /out/data.tar.gz /out/letsencrypt.tar.gz /out/counts.tsv
  ' sh '
    const Database = require("/app/node_modules/better-sqlite3");
    const src = new Database("/data/database.sqlite", { readonly: true, fileMustExist: true });
    src.backup("/out/database.sqlite").then(() => {
      src.close();
      const db = new Database("/out/database.sqlite", { readonly: true });
      const check = db.pragma("integrity_check", { simple: true });
      if (check !== "ok") throw new Error("SQLite integrity_check: " + check);
      const count = (t) => {
        try { return db.prepare("SELECT COUNT(*) FROM " + t + " WHERE is_deleted = 0").pluck().get(); }
        catch (e) { return "?"; }
      };
      for (const [label, table] of [["Proxy hosts", "proxy_host"], ["Redirection hosts", "redirection_host"],
          ["Streams", "stream"], ["404 hosts", "dead_host"], ["Certificates", "certificate"],
          ["Access lists", "access_list"], ["Users", "user"]]) {
        console.log(label + "\t" + count(table));
      }
      db.close();
    }).catch((e) => { console.error(e.message); process.exit(1); });
  ' "$(id -u):$(id -g)"
for f in database.sqlite.gz data.tar.gz letsencrypt.tar.gz; do
  gzip -t "$DEST/$f" || _die "$f is corrupt."
  echo "Saved: $f ($(du -h "$DEST/$f" | cut -f1))"
done

# ── 4. Config ─────────────────────────────────────────────────────────────────
cp "$ENV_FILE" "$DEST/config/.env"
cp "$INSTALL_DIR/docker-compose.yml" "$DEST/config/docker-compose.yml"
echo "Saved: config/.env, config/docker-compose.yml"

# ── 5. Manifest and checksums ─────────────────────────────────────────────────
{
  echo "Nginx Proxy Manager backup manifest"
  printf '%-18s: %s\n' "Created" "$(date -Iseconds)" "Type" "$SNAPSHOT_TYPE" "Domain" "$DOMAIN" \
    "Instance" "$INSTALL_DIR" "Image" "$IMAGE" "NPM version" "${NPM_VERSION:-unknown}" "Container" "$STATE"
  awk -F'\t' '{printf "%-18s: %s\n", $1, $2}' "$DEST/counts.tsv"
} > "$DEST/manifest.txt"
rm -f "$DEST/counts.tsv"
# shellcheck disable=SC2094  # find skips SHA256SUMS itself
(cd "$DEST" && find . -type f ! -name SHA256SUMS -printf '%P\n' | sort | xargs -d '\n' sha256sum > SHA256SUMS)

# ── 6. Prune ──────────────────────────────────────────────────────────────────
if [ "$RETAIN_COUNT" -gt 0 ]; then
  mapfile -t OLD < <(find "$BACKUP_ROOT/nginx-proxy-manager/$DOMAIN" -mindepth 1 -maxdepth 1 -type d \
    -name '????-??-??-??-??-??' | sort -r | tail -n +$((RETAIN_COUNT+1)))
  for o in "${OLD[@]}"; do
    echo "Pruning: $o"
    rm -rf "$o"
  done
fi

DONE=true
echo ""
echo "Backup complete: $DEST ($(du -sh "$DEST" | cut -f1))"
echo ""
cat "$DEST/manifest.txt"
