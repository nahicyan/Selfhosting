#!/bin/bash
set -euo pipefail
# =============================================================================
# Nginx Proxy Manager Docker Restore Script
# =============================================================================
# Restores a nginx-proxy-manager-docker-backup.sh snapshot into an instance
# installed by nginx-proxy-manager-docker-install.sh: the database, the rest of
# /data and /etc/letsencrypt, always together. Hosts, users, access lists and
# certificates go back to how they were at backup time.
#
# The target is the instance the snapshot came from (rollback), or another one,
# e.g. on a new server. For a server with nothing on it, install mode 2 does the
# same in one step. The target's .env is kept: its image, ports and network
# stay as they are.
#
# What happens, in order:
#   1. The snapshot is checked: SHA256SUMS, and its NPM version against the
#      target's (NPM migrates its database forward only).
#   2. A pre-restore snapshot of the target is taken with
#      nginx-proxy-manager-docker-backup.sh, so this restore can itself be
#      undone from this menu.
#   3. The snapshot is unpacked next to the live data (.restore/) and its
#      database passes SQLite's integrity_check - all while NPM keeps serving.
#   4. NPM is stopped. Every site behind it is down from here...
#   5. ...the old data/ and letsencrypt/ are moved aside (.pre-restore/) and the
#      unpacked ones moved in. Current access logs are carried over.
#   6. NPM starts (migrating the data, if the snapshot is from an older NPM)
#      and the script waits for it to report healthy. ...and up again here.
#   7. Healthy: the old data is deleted. Not healthy within 10 minutes: the old
#      data is moved back and NPM started on it, so the sites come back as
#      they were before the restore.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$SCRIPT_DIR/nginx-proxy-manager-docker-backup.sh"
DEFAULT_BACKUP_ROOT="/home/backup"
NPM_BASE="/var/www/docker/nginx-proxy-manager"

STOPPED=false SWAPPED=false
SAFETY=""
INSTALL_DIR=""
PICK=0

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "Error: $*" >&2; exit 1; }

_env_get() {  # _env_get <file> <key> - read, not sourced
  local v
  v="$(sed -n "s/^${2}=//p" "$1" | tail -n1)"
  if [[ "$v" == \'*\' || "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s' "$v"
}

_manifest_get() {  # _manifest_get <snapshot-dir> <key>
  sed -n "s/^${2}[[:space:]]*:[[:space:]]*//p" "$1/manifest.txt" 2>/dev/null | head -n1 || true
}

_nice_date() {
  local yr mo dy hr mn sc
  IFS='-' read -r yr mo dy hr mn sc <<< "$1"
  date -d "${yr}-${mo}-${dy} ${hr}:${mn}:${sc}" "+%B %-d, %Y, %I:%M %p" 2>/dev/null || echo "$1"
}

_version_ge() {  # _version_ge <a> <b>  ->  true when a >= b
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

_pick() {  # _pick <prompt> <count> - sets PICK to the chosen 0-based index
  local n
  read -rp "$1" n
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "$2" ] || _die "Invalid selection."
  PICK=$((n-1))
}

# A shell script run as root in a throwaway container from the target's image,
# with the instance directory at /inst. data/ and letsencrypt/ are root-owned,
# so every file operation on them goes through here - no sudo needed.
_helper() {  # _helper <script> [extra docker run options...]
  local script="$1"; shift
  docker run --rm --network none -v "$INSTALL_DIR:/inst" "$@" \
    --entrypoint sh "$IMAGE_ID" -c "set -e; cd /inst; $script"
}

# Waits up to 10 minutes for the app to report healthy. Gives up early when it
# keeps restarting.
_wait_healthy() {
  local cid status="" base restarts
  cid="$(dc ps -q app)"
  [[ -n "$cid" ]] || return 1
  base="$(docker inspect -f '{{.RestartCount}}' "$cid" 2>/dev/null || echo 0)"
  echo -n "Waiting for Nginx Proxy Manager to become healthy"
  for _ in $(seq 1 200); do
    status="$(docker inspect -f '{{.State.Health.Status}}' "$cid" 2>/dev/null || true)"
    restarts="$(docker inspect -f '{{.RestartCount}}' "$cid" 2>/dev/null || echo "$base")"
    [[ "$status" == healthy ]] && break
    (( restarts - base >= 2 )) && break
    echo -n "."
    sleep 3
  done
  echo ""
  [[ "$status" == healthy ]]
}

# Puts the data from before the restore back, and starts NPM on it.
_roll_back() {
  echo "" >&2
  echo "Rolling back to the data from before the restore..." >&2
  dc stop app >/dev/null 2>&1 || true
  # Also undoes a swap that stopped halfway.
  _helper '
    if [ -d .pre-restore/data ]; then
      if [ -d data/logs ] && [ ! -e .pre-restore/data/logs ]; then mv data/logs .pre-restore/data/logs; fi
      rm -rf data
      mv .pre-restore/data data
    fi
    if [ -d .pre-restore/letsencrypt ]; then
      rm -rf letsencrypt
      mv .pre-restore/letsencrypt letsencrypt
    fi
    rmdir .pre-restore
  ' || return 1
  SWAPPED=false
  dc up -d app >/dev/null 2>&1 || return 1
  _wait_healthy >&2
}

_on_exit() {
  local rc=$?
  [[ $rc -eq 0 ]] && return
  echo "" >&2
  echo "Restore FAILED (exit $rc)." >&2
  if $SWAPPED; then
    if _roll_back; then
      echo "NPM is running on the data it had before the restore - nothing changed." >&2
    else
      echo "The roll-back did not finish either. The data from before the restore is in" >&2
      echo "  $INSTALL_DIR/.pre-restore/" >&2
      [[ -n "$SAFETY" ]] && echo "and in the pre-restore snapshot $SAFETY (restore that with this script)." >&2
    fi
  elif $STOPPED; then
    echo "NPM was stopped but its data was not touched. Start it again:" >&2
    echo "  cd $INSTALL_DIR && docker compose up -d" >&2
  else
    echo "Nothing was changed on the target." >&2
  fi
  if [[ -n "$INSTALL_DIR" && -n "${IMAGE_ID:-}" ]]; then
    _helper 'rm -rf .restore' >/dev/null 2>&1 || true
  fi
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo ""
echo "=====> Nginx Proxy Manager Restore"
echo "========================================"

for cmd in docker gzip sed find sort sha256sum flock; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
docker compose version >/dev/null 2>&1 || _die "the Docker Compose plugin ('docker compose') is required."
docker info >/dev/null 2>&1 || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"
[ -x "$BACKUP_SCRIPT" ] || _die "nginx-proxy-manager-docker-backup.sh not found next to this script (needed for the pre-restore snapshot)."

# ── 1. Snapshot ───────────────────────────────────────────────────────────────
echo "Choose the directory where your backups are located:"
echo "  1) Default: $DEFAULT_BACKUP_ROOT"
echo "  2) Custom path"
read -rp "Select [1/2]: " ans
if [ "$ans" = "2" ]; then
  read -rep "Enter custom backup base path: " BACKUP_ROOT
  BACKUP_ROOT="${BACKUP_ROOT/#\~/$HOME}"
else
  BACKUP_ROOT="$DEFAULT_BACKUP_ROOT"
fi
BACKUP_ROOT="${BACKUP_ROOT%/}"
[ -d "$BACKUP_ROOT/nginx-proxy-manager" ] || _die "'$BACKUP_ROOT/nginx-proxy-manager' not found."

mapfile -t DOMAIN_DIRS < <(find "$BACKUP_ROOT/nginx-proxy-manager" -mindepth 1 -maxdepth 1 -type d | sort)
[ ${#DOMAIN_DIRS[@]} -gt 0 ] || _die "no backups found in '$BACKUP_ROOT/nginx-proxy-manager'."
if [ ${#DOMAIN_DIRS[@]} -eq 1 ]; then
  DOMAIN_DIR="${DOMAIN_DIRS[0]}"
else
  echo ""
  for i in "${!DOMAIN_DIRS[@]}"; do echo "  $((i+1))) $(basename "${DOMAIN_DIRS[$i]}")"; done
  _pick "Select domain number: " ${#DOMAIN_DIRS[@]}
  DOMAIN_DIR="${DOMAIN_DIRS[$PICK]}"
fi

mapfile -t SNAPS < <(find "$DOMAIN_DIR" -mindepth 2 -maxdepth 2 -name SHA256SUMS -printf '%h\n' | sort -r)
[ ${#SNAPS[@]} -gt 0 ] || _die "no snapshots in '$DOMAIN_DIR'."
echo ""
echo "Snapshots for $(basename "$DOMAIN_DIR"):"
printf "  %-4s %-30s %-9s %-7s %-7s %s\n" "#" "Date" "Version" "Hosts" "Certs" "Note"
for i in "${!SNAPS[@]}"; do
  S="${SNAPS[$i]}"
  note="$([[ "$(_manifest_get "$S" Type)" == pre-restore* ]] && echo pre-restore || true)"
  printf "  %-4s %-30s %-9s %-7s %-7s %s\n" "$((i+1)))" "$(_nice_date "$(basename "$S")")" \
    "$(_manifest_get "$S" "NPM version")" "$(_manifest_get "$S" "Proxy hosts")" \
    "$(_manifest_get "$S" "Certificates")" "$note"
done
_pick "Select snapshot number: " ${#SNAPS[@]}
SNAP="${SNAPS[$PICK]}"
SNAP_VERSION="$(_manifest_get "$SNAP" "NPM version")"
SNAP_DOMAIN="$(_manifest_get "$SNAP" "Domain")"

echo "Verifying checksums..."
(cd "$SNAP" && sha256sum --quiet -c SHA256SUMS) || _die "$SNAP failed its checksum test - pick another snapshot."
for f in database.sqlite.gz data.tar.gz letsencrypt.tar.gz; do
  [ -f "$SNAP/$f" ] || _die "$SNAP has no $f."
done

# ── 2. Target instance ────────────────────────────────────────────────────────
mapfile -t INSTANCES < <(find "$NPM_BASE" -mindepth 2 -maxdepth 2 -name docker-compose.yml -printf '%h\n' 2>/dev/null | sort)
[ ${#INSTANCES[@]} -gt 0 ] || _die "no instance found in $NPM_BASE - install one first (nginx-proxy-manager-docker-install.sh, mode 2 restores in the same run)."
if [ ${#INSTANCES[@]} -eq 1 ]; then
  INSTALL_DIR="${INSTANCES[0]}"
else
  echo ""
  for i in "${!INSTANCES[@]}"; do echo "  $((i+1))) $(basename "${INSTANCES[$i]}")"; done
  _pick "Select instance number to restore INTO: " ${#INSTANCES[@]}
  INSTALL_DIR="${INSTANCES[$PICK]}"
fi
ENV_FILE="$INSTALL_DIR/.env"
[ -r "$ENV_FILE" ] || _die "cannot read $ENV_FILE."
TARGET="$(_env_get "$ENV_FILE" NPM_DOMAIN)"
[[ -n "$TARGET" ]] || _die "NPM_DOMAIN is not set in $ENV_FILE."

dc() { docker compose --env-file "$ENV_FILE" -f "$INSTALL_DIR/docker-compose.yml" "$@"; }

# The container only has to exist, in any state: a broken instance is a common
# reason to restore.
APP_CID="$(dc ps -aq app 2>/dev/null || true)"
[[ -n "$APP_CID" ]] || _die "$TARGET has no container. Start it once: cd $INSTALL_DIR && docker compose up -d"
IMAGE_ID="$(docker inspect -f '{{.Image}}' "$APP_CID")"
IMAGE="$(docker inspect -f '{{.Config.Image}}' "$APP_CID")"
TARGET_VERSION="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE_ID" \
  | sed -n 's/^NPM_BUILD_VERSION=//p' | head -n1 || true)"
[[ "$TARGET_VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]] || TARGET_VERSION=""
[[ "$SNAP_VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]] || SNAP_VERSION=""

# ── 3. Version check ──────────────────────────────────────────────────────────
if [[ -z "$SNAP_VERSION" || -z "$TARGET_VERSION" ]]; then
  echo ""
  echo "WARNING: could not compare versions (snapshot: ${SNAP_VERSION:-unknown}, target: ${TARGET_VERSION:-unknown})."
  echo "         NPM cannot start on a database from a newer NPM."
  read -rp "Restore anyway? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { echo "Restore cancelled."; exit 0; }
elif ! _version_ge "$TARGET_VERSION" "$SNAP_VERSION"; then
  _die "the snapshot is from NPM $SNAP_VERSION, but the target runs $TARGET_VERSION. NPM migrates forward only: set NPM_IMAGE to $SNAP_VERSION or newer in $ENV_FILE, run 'docker compose pull && docker compose up -d' in $INSTALL_DIR, then restore."
elif [[ "$SNAP_VERSION" != "$TARGET_VERSION" ]]; then
  echo ""
  echo "NOTE: the snapshot is from NPM $SNAP_VERSION and the target runs $TARGET_VERSION."
  echo "      NPM migrates the restored database when it starts, the same as an upgrade."
fi

# ── 4. Confirm ────────────────────────────────────────────────────────────────
echo ""
echo "==================== RESTORE SUMMARY ===================="
echo "Snapshot        : $SNAP"
echo "  from          : ${SNAP_DOMAIN:-?}, NPM ${SNAP_VERSION:-?}"
echo "  holds         : $(_manifest_get "$SNAP" "Proxy hosts") proxy hosts, $(_manifest_get "$SNAP" "Redirection hosts") redirections, $(_manifest_get "$SNAP" "Streams") streams, $(_manifest_get "$SNAP" "Certificates") certificates, $(_manifest_get "$SNAP" "Users") users"
echo "Target instance : $TARGET (NPM ${TARGET_VERSION:-?}, $IMAGE)"
echo "Install dir     : $INSTALL_DIR"
echo "Restoring       : database, data (config, custom certificates, access lists) and /etc/letsencrypt"
echo "========================================================="
echo ""
echo "WARNING: every host, user and certificate on the target is REPLACED by the"
echo "         snapshot's. Every site behind NPM is down while it restarts"
echo "         (usually under a minute)."
echo ""
read -rp "Type 'yes' to confirm and proceed: " CONFIRM
[ "$CONFIRM" = "yes" ] || { echo "Restore cancelled."; exit 0; }

exec 9>"$INSTALL_DIR/.lock"
flock -w 600 9 || _die "another backup or restore of $TARGET is still running."

# ── 5. Pre-restore snapshot ───────────────────────────────────────────────────
# KEEP=0: pruning here could delete the very snapshot being restored.
echo ""
echo "=== Pre-restore snapshot of $TARGET ==="
if NPM_BACKUP_ROOT="$BACKUP_ROOT" NPM_INSTANCE_DIR="$INSTALL_DIR" NPM_BACKUP_KEEP=0 \
   NPM_BACKUP_TYPE="pre-restore safety snapshot" NPM_BACKUP_LOCK_HELD=true \
   "$BACKUP_SCRIPT" </dev/null >/dev/null; then
  SAFETY="$(find "$BACKUP_ROOT/nginx-proxy-manager/$TARGET" -mindepth 1 -maxdepth 1 -type d -name '????-??-??-??-??-??' | sort | tail -n1)"
  echo "Saved: $SAFETY"
else
  echo ""
  echo "The pre-restore snapshot FAILED (see above). A target whose database cannot"
  echo "be read - a broken or never-started instance - cannot be snapshotted."
  read -rp "Continue WITHOUT a pre-restore snapshot? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { echo "Restore cancelled. Nothing was changed."; exit 0; }
fi

# ── 6. Unpack next to the live data ───────────────────────────────────────────
# NPM keeps serving while this runs. A corrupt archive or database fails here,
# before anything is stopped.
echo ""
echo "=== Unpacking the snapshot (NPM keeps running) ==="
# shellcheck disable=SC2016  # runs in the helper container's shell
_helper '
  rm -rf .restore
  mkdir -p .restore/data .restore/letsencrypt
  tar -xzf /snap/data.tar.gz -C .restore/data
  gzip -dc /snap/database.sqlite.gz > .restore/data/database.sqlite
  tar -xzf /snap/letsencrypt.tar.gz -C .restore/letsencrypt
  node -e "
    const db = new (require(\"/app/node_modules/better-sqlite3\"))(\"/inst/.restore/data/database.sqlite\", { readonly: true, fileMustExist: true });
    const r = db.pragma(\"integrity_check\", { simple: true });
    if (r !== \"ok\") { console.error(\"SQLite integrity_check: \" + r); process.exit(1); }
  "
' -v "$SNAP:/snap:ro" || _die "the snapshot could not be unpacked (see above)."
echo "OK"

# ── 7. Swap ───────────────────────────────────────────────────────────────────
# Renames only, so the sites are down for a stop and a start. Bind mounts are
# resolved by path when the container starts, so it picks up the new
# directories.
echo ""
echo "=== Stopping NPM and swapping the data ==="
STOPPED=true
dc stop app
SWAPPED=true
_helper '
  rm -rf .pre-restore
  mkdir .pre-restore
  mv data .pre-restore/data
  mv letsencrypt .pre-restore/letsencrypt
  mv .restore/data data
  mv .restore/letsencrypt letsencrypt
  rmdir .restore
  if [ -d .pre-restore/data/logs ]; then mv .pre-restore/data/logs data/logs; fi
'

# ── 8. Start ──────────────────────────────────────────────────────────────────
echo ""
echo "=== Starting NPM ==="
dc up -d app
if ! _wait_healthy; then
  echo ""
  echo "---- last 40 lines of the NPM log ----"
  dc logs --no-color --tail 40 app 2>&1 || true
  echo "--------------------------------------"
  _die "NPM did not become healthy on the restored data."
fi
SWAPPED=false STOPPED=false
_helper 'rm -rf .pre-restore'

echo ""
echo "Restore complete. NPM is healthy on the data from $(_nice_date "$(basename "$SNAP")")."
echo ""
echo "  - Users and passwords are the snapshot's."
echo "  - If this is another server, point the DNS record of every proxied domain"
echo "    at it. The certificates came back with the snapshot and renew from here."
echo "  - Hosts that forward to <container>:<port> need those containers on this"
echo "    host's '$(_env_get "$ENV_FILE" NPM_NETWORK)' network."
[[ -n "$SAFETY" ]] && echo "  - Undo with the pre-restore snapshot: $SAFETY"
echo ""
