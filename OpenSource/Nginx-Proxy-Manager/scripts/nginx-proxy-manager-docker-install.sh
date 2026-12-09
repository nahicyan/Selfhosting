#!/bin/bash
set -euo pipefail
# =============================================================================
# Nginx Proxy Manager Docker Install Script
# =============================================================================
# Nginx Proxy Manager (NPM) is this host's reverse proxy. It owns ports 80 and
# 443, issues and renews Let's Encrypt certificates, and forwards each domain
# to an app. There is no host Nginx: NPM takes its place.
#
#   /var/www/docker/nginx-proxy-manager/<domain>/
#     |-- docker-compose.yml   copied from ../docker-compose.yml
#     |-- .env                 written here (mode 600)
#     |-- data/                /data: database.sqlite, keys.json, generated
#     |                        nginx config, custom certificates, access logs
#     `-- letsencrypt/         /etc/letsencrypt: certificates, ACME account
#
# <domain> is the admin UI's own address (e.g. npm.example.com). It names the
# instance and its backups. Only one NPM can run per host - there is only one
# port 80.
#
# Two modes:
#   1) New instance   - creates the first admin account through NPM's API and,
#                       if you want, publishes the admin UI at https://<domain>
#                       through NPM itself, with a Let's Encrypt certificate.
#   2) From a backup  - disaster recovery. Unpacks a
#                       nginx-proxy-manager-docker-backup.sh snapshot (database,
#                       certificates, settings) into the new instance before its
#                       first start, so hosts, users and certificates come back
#                       as they were.
#
# Every question comes first. A failure before NPM is healthy removes what the
# run created, so it can simply be run again. After that nothing aborts:
# whatever is left to do by hand is listed at the end.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_SRC="$SCRIPT_DIR/../docker-compose.yml"

NPM_BASE="/var/www/docker/nginx-proxy-manager"
# Fixed: there is only ever one instance per host, and a fixed name gives the
# container a name you can guess (nginx-proxy-manager-app-1).
PROJECT_NAME="nginx-proxy-manager"
DEFAULT_BACKUP_ROOT="/home/backup"
# Pinned. Check https://github.com/NginxProxyManager/nginx-proxy-manager/releases
# for the current release.
DEFAULT_IMAGE="jc21/nginx-proxy-manager:2.17.1"
DEFAULT_NETWORK="proxy"
DEFAULT_ADMIN_PORT="81"

BUILDING=false INSTALL_DIR="" ENV_FILE="" NET_EXISTS=true network=""
WARN=()

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "ERROR: $*" >&2; exit 1; }
# Shown where it happens, and again in the list at the end.
_warn() { echo "WARNING: $*"; WARN+=("$*"); }

dc() { docker compose --env-file "$ENV_FILE" -f "$INSTALL_DIR/docker-compose.yml" "$@"; }

# While BUILDING, a failure (or Ctrl-C) removes everything this run created:
# the container, the instance directory, and the network if this run made it.
_on_exit() {
  local rc=$?
  [[ $rc -ne 0 && "$BUILDING" == true ]] || return 0
  echo "" >&2
  if [ -f "$ENV_FILE" ] && [ -n "$(dc ps -aq app 2>/dev/null)" ]; then
    echo "Last Nginx Proxy Manager log lines:" >&2
    dc logs --no-color --tail 30 app >&2 || true
  fi
  echo "Install failed - removing what this run created, so it can be run again." >&2
  if [ -f "$ENV_FILE" ]; then dc down >/dev/null 2>&1 || true; fi
  if ! $NET_EXISTS; then docker network rm "$network" >/dev/null 2>&1 || true; fi
  # data/ is root-owned once the container has started.
  sudo rm -rf "$INSTALL_DIR" || true
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A key from .env with one layer of quotes removed. Read, never sourced.
_env_get() {  # _env_get <file> <key>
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

_valid_domain() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}
_valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

_version_ge() {  # _version_ge <a> <b>  ->  true when a >= b
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

# The NPM release an image contains (its NPM_BUILD_VERSION), or nothing.
_image_version() {
  local v
  v="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
    | sed -n 's/^NPM_BUILD_VERSION=//p' | head -n1 || true)"
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)+$ ]] && printf '%s' "$v"
  return 0
}

# What already holds a TCP port on the host, if anything: a listening socket,
# or a container publishing it (those do not always show up in ss).
_port_holder() {  # _port_holder <port> [bind-address]
  local port="$1" addr="${2:-}"
  if command -v ss >/dev/null 2>&1 && ss -ltnH | awk '{print $4}' | grep -qE "^(${addr:-.*}|\*|0\.0\.0\.0|\[::\])[:.]${port}$"; then
    ss -ltnpH 2>/dev/null | grep -E "[:.]${port}[[:space:]]" | head -n3 || true
    return 0
  fi
  docker ps --format '{{.Names}}  {{.Ports}}' | grep -E ":${port}->" && return 0
  return 1
}

# ── Dependency check ──────────────────────────────────────────────────────────
command -v docker >/dev/null 2>&1 \
  || _die "Docker is not installed. Install Docker Engine (https://docs.docker.com/engine/install/), then run this script again."
docker compose version >/dev/null 2>&1 \
  || _die "the Docker Compose plugin ('docker compose') is not installed. Install it (https://docs.docker.com/compose/install/linux/), then run this script again."
docker info >/dev/null 2>&1 \
  || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"
for cmd in curl openssl tar gzip sed awk find sort sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
# A fresh server is often root-only, with no sudo.
if [[ $EUID -eq 0 ]]; then sudo() { "$@"; }
else command -v sudo >/dev/null 2>&1 || _die "sudo is required (or run this script as root)."
fi
[ -f "$COMPOSE_SRC" ] || _die "compose template not found at $COMPOSE_SRC"

# ── One per host ──────────────────────────────────────────────────────────────
mapfile -t EXISTING < <(find "$NPM_BASE" -mindepth 2 -maxdepth 2 -name docker-compose.yml -printf '%h\n' 2>/dev/null | sort)
[ ${#EXISTING[@]} -eq 0 ] \
  || _die "Nginx Proxy Manager is already installed at ${EXISTING[0]}. Only one instance can own ports 80 and 443 - to start over, run 'docker compose down' there and delete the directory first."
for p in 80 443; do
  if _port_holder "$p" >&2; then
    _die "port $p is already in use (above). NPM has to own ports 80 and 443 - stop what holds it (a host Nginx or Apache?), then run this script again."
  fi
done

echo ""
echo "=====> Nginx Proxy Manager Install"
echo "========================================"
echo "  1) New instance"
echo "  2) From a backup  (disaster recovery: hosts, users and certificates as they were)"
echo ""
read -rp "Select [1/2]: " MODE
[[ "$MODE" == 1 || "$MODE" == 2 ]] || _die "Invalid selection."

domain="" image="" admin_port="" tz="" SNAP="" SNAP_VERSION=""

# ── Mode 2: pick the snapshot ─────────────────────────────────────────────────
if [[ "$MODE" == 2 ]]; then
  echo ""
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
  BACKUPS_DIR="${BACKUP_ROOT%/}/nginx-proxy-manager"
  [ -d "$BACKUPS_DIR" ] || _die "'$BACKUPS_DIR' not found."

  mapfile -t DOMAIN_DIRS < <(find "$BACKUPS_DIR" -mindepth 1 -maxdepth 1 -type d | sort)
  [ ${#DOMAIN_DIRS[@]} -gt 0 ] || _die "No backups found in '$BACKUPS_DIR'."
  if [ ${#DOMAIN_DIRS[@]} -eq 1 ]; then
    DOMAIN_DIR="${DOMAIN_DIRS[0]}"
  else
    echo ""
    for i in "${!DOMAIN_DIRS[@]}"; do echo "  $((i+1))) $(basename "${DOMAIN_DIRS[$i]}")"; done
    read -rp "Select domain number: " n
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#DOMAIN_DIRS[@]} ] || _die "Invalid selection."
    DOMAIN_DIR="${DOMAIN_DIRS[$((n-1))]}"
  fi

  mapfile -t SNAPS < <(find "$DOMAIN_DIR" -mindepth 2 -maxdepth 2 -name SHA256SUMS -printf '%h\n' | sort -r)
  [ ${#SNAPS[@]} -gt 0 ] || _die "No snapshots in '$DOMAIN_DIR'."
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
  read -rp "Select snapshot number: " n
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#SNAPS[@]} ] || _die "Invalid selection."
  SNAP="${SNAPS[$((n-1))]}"

  echo "Verifying checksums..."
  (cd "$SNAP" && sha256sum --quiet -c SHA256SUMS) || _die "$SNAP failed its checksum test - pick another snapshot."
  for f in database.sqlite.gz data.tar.gz letsencrypt.tar.gz config/.env; do
    [ -f "$SNAP/$f" ] || _die "$SNAP has no $f."
  done

  domain="$(_env_get "$SNAP/config/.env" NPM_DOMAIN)"
  image="$(_env_get "$SNAP/config/.env" NPM_IMAGE)"
  network="$(_env_get "$SNAP/config/.env" NPM_NETWORK)"
  admin_port="$(_env_get "$SNAP/config/.env" NPM_ADMIN_LOCAL_PORT)"
  tz="$(_env_get "$SNAP/config/.env" NPM_TZ)"
  SNAP_VERSION="$(_manifest_get "$SNAP" "NPM version")"
  echo "==> Loaded the settings of $SNAP"
fi

# ── Questions ─────────────────────────────────────────────────────────────────
echo ""
echo "The admin UI's own address. It also names this instance and its backups."
read -rp "Admin UI domain, e.g. npm.example.com${domain:+ [$domain]}: " ans
domain="${ans:-$domain}"
_valid_domain "$domain" || _die "'$domain' is not a valid domain name."
domain="${domain,,}"

publish=no admin_email="" admin_password="" generated=false
if [[ "$MODE" == 1 ]]; then
  echo ""
  echo "NPM can publish its own admin UI at https://$domain, with a Let's Encrypt"
  echo "certificate. That needs a DNS record for $domain pointing at this server"
  echo "and port 80 reachable from the internet. Without it, the admin UI is only"
  echo "reachable from this host (use an SSH tunnel)."
  read -rp "Publish the admin UI at https://$domain? [Y/n] " ans
  [[ "$ans" =~ ^[Nn]$ ]] || publish=yes

  echo ""
  echo "The first admin account. Its email is also the Let's Encrypt account email,"
  echo "so expiry warnings reach it."
  read -rp "Admin email: " admin_email
  [[ "$admin_email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || _die "'$admin_email' is not an email address."
  while :; do
    read -rsp "Admin password (blank = generate a strong one): " p1; echo
    if [[ -z "$p1" ]]; then
      admin_password="$(openssl rand -hex 16)"
      generated=true
      echo "    Generated - it is shown at the end."
      break
    fi
    if [ ${#p1} -lt 8 ]; then echo "    At least 8 characters - try again."; continue; fi
    read -rsp "Confirm admin password: " p2; echo
    if [[ "$p1" != "$p2" ]]; then echo "    They do not match - try again."; continue; fi
    admin_password="$p1"
    break
  done
fi

echo ""
read -rp "Image [${image:-$DEFAULT_IMAGE}]: " ans
image="${ans:-${image:-$DEFAULT_IMAGE}}"
[[ "$image" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || _die "'$image' is not an image reference."

echo ""
echo "Apps reach NPM - and NPM reaches apps - over one Docker network. An app"
echo "joins it, and its proxy host forwards to <container-name>:<port>."
read -rp "Docker network [${network:-$DEFAULT_NETWORK}]: " ans
network="${ans:-${network:-$DEFAULT_NETWORK}}"
[[ "$network" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || _die "'$network' is not a valid network name."
[[ "$network" != bridge && "$network" != host && "$network" != none ]] \
  || _die "'$network' is one of Docker's built-in networks - pick another name."
if docker network inspect "$network" >/dev/null 2>&1; then
  NET_EXISTS=true
  [[ "$(docker network inspect -f '{{.Driver}}' "$network")" == bridge ]] \
    || _die "network '$network' exists but is not a bridge network - pick another name."
  echo "    Network '$network' already exists - reusing it."
else
  NET_EXISTS=false
fi

read -rp "Admin UI port on 127.0.0.1 [${admin_port:-$DEFAULT_ADMIN_PORT}]: " ans
admin_port="${ans:-${admin_port:-$DEFAULT_ADMIN_PORT}}"
_valid_port "$admin_port" || _die "Port must be a number between 1 and 65535."
[[ "$admin_port" != 80 && "$admin_port" != 443 ]] || _die "the admin UI cannot use port $admin_port."
if _port_holder "$admin_port" '127\.0\.0\.1' >&2; then
  _die "port $admin_port is already in use on 127.0.0.1 (above) - pick another."
fi

host_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
[[ -n "$host_tz" ]] || host_tz="$(readlink /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p' || true)"
read -rp "Time zone [${tz:-${host_tz:-Etc/UTC}}]: " ans
tz="${ans:-${tz:-${host_tz:-Etc/UTC}}}"
[[ "$tz" =~ ^[A-Za-z0-9_+/-]+$ ]] || _die "'$tz' is not a time zone name."

# NPM's nginx listens on [::]:80 as well; with no IPv6 in the kernel at all
# that fails with "Address family not supported by protocol".
disable_ipv6=false
[ -e /proc/net/if_inet6 ] || disable_ipv6=true

# Scheduled at the very end, where nothing it does can stop the install.
cron_note=""
if ! command -v crontab >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
  cron_note=" - installs cron, which is missing"
fi
read -rp "Schedule a nightly backup (02:45, to $DEFAULT_BACKUP_ROOT, keeps 7)$cron_note? [Y/n] " ans
backup=yes
[[ "$ans" =~ ^[Nn]$ ]] && backup=no

INSTALL_DIR="$NPM_BASE/$domain"
ENV_FILE="$INSTALL_DIR/.env"
if [ -e "$INSTALL_DIR" ] && [ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]; then
  _die "$INSTALL_DIR already exists and is not empty - remove it first, or use another domain."
fi

echo ""
echo "==================== SUMMARY ===================="
echo "Mode            : $([[ "$MODE" == 1 ]] && echo "New instance" || echo "From backup $SNAP")"
echo "Domain          : $domain"
if [[ "$MODE" == 1 ]]; then
  echo "Admin UI        : $([[ "$publish" == yes ]] && echo "https://$domain (Let's Encrypt) + " || true)127.0.0.1:$admin_port"
  echo "Admin account   : $admin_email"
else
  echo "Admin UI        : as in the snapshot + 127.0.0.1:$admin_port"
  echo "Restoring       : database, settings and certificates (NPM ${SNAP_VERSION:-?})"
fi
echo "Image           : $image"
echo "Public ports    : 80, 443 (all interfaces)$($disable_ipv6 && echo ", IPv4 only - no IPv6 in this kernel")"
echo "Docker network  : $network$($NET_EXISTS && echo " (existing)" || echo " (new)")"
echo "Time zone       : $tz"
echo "Install dir     : $INSTALL_DIR"
echo "Nightly backup  : $([[ "$backup" == yes ]] && echo "02:45 to $DEFAULT_BACKUP_ROOT, keeps 7$cron_note" || echo no)"
echo "================================================="
read -rp "Proceed? [Y/n] " ans
[[ "$ans" =~ ^[Nn]$ ]] && { echo "Aborted."; exit 0; }
BUILDING=true

# ── Instance directory ────────────────────────────────────────────────────────
echo ""
echo "==> Creating $INSTALL_DIR"
sudo mkdir -p "$NPM_BASE"
sudo install -d -m 750 -o "$(id -u)" -g "$(id -g)" "$INSTALL_DIR"
cp "$COMPOSE_SRC" "$INSTALL_DIR/docker-compose.yml"
mkdir "$INSTALL_DIR/data" "$INSTALL_DIR/letsencrypt"

( umask 077; cat > "$ENV_FILE" <<EOF
# Nginx Proxy Manager - generated by nginx-proxy-manager-docker-install.sh
# Read by docker compose (--env-file) and by the backup and restore scripts.
# Apply a change with: docker compose up -d
COMPOSE_PROJECT_NAME=$PROJECT_NAME

# Pinned. To upgrade, back up first, set a newer tag here, then
# docker compose pull && docker compose up -d. NPM migrates its database on
# start, and there is no way back to an older version except a restore.
NPM_IMAGE=$image

# The admin UI's address, which also names this instance and its backups.
NPM_DOMAIN=$domain
# The external Docker network apps join so NPM can reach them.
NPM_NETWORK=$network
# Host port for the admin UI, published on 127.0.0.1 only.
NPM_ADMIN_LOCAL_PORT=$admin_port

# Prefixed, so a TZ in your shell cannot override them (Compose prefers the
# shell environment to this file).
NPM_TZ=$tz
NPM_DISABLE_IPV6=$disable_ipv6
EOF
)

dc config -q || _die "docker-compose.yml did not validate with this .env."

# ── Network ───────────────────────────────────────────────────────────────────
if ! $NET_EXISTS; then
  # A fixed bridge name (br-proxy by default), so ufw rules can name it.
  echo "==> Creating Docker network '$network' (bridge br-${network:0:12})"
  docker network create --driver bridge --opt com.docker.network.bridge.name="br-${network:0:12}" \
    --label "nginx-proxy-manager.instance=$domain" "$network" >/dev/null
fi

# ── Image ─────────────────────────────────────────────────────────────────────
echo "==> Pulling $image"
dc pull -q
IMAGE_VERSION="$(_image_version "$image")"

# ── Mode 2: unpack the snapshot ───────────────────────────────────────────────
# Before the first start, into the empty data/ and letsencrypt/. Done in a
# throwaway container from the image itself, as root, so file owners and
# modes come back exactly; its node checks the database with SQLite's own
# integrity check.
if [[ "$MODE" == 2 ]]; then
  if [[ -n "$SNAP_VERSION" && -n "$IMAGE_VERSION" ]] && ! _version_ge "$IMAGE_VERSION" "$SNAP_VERSION"; then
    _die "the snapshot is from NPM $SNAP_VERSION, but $image is $IMAGE_VERSION. NPM migrates forward only - run again with $SNAP_VERSION or newer."
  fi
  echo "==> Unpacking the snapshot"
  # shellcheck disable=SC2016  # runs in the helper container's shell
  docker run --rm --network none -w /app \
    -v "$INSTALL_DIR/data:/data" -v "$INSTALL_DIR/letsencrypt:/etc/letsencrypt" -v "$SNAP:/snap:ro" \
    --entrypoint sh "$image" -c '
      set -e
      tar -xzf /snap/data.tar.gz -C /data
      gzip -dc /snap/database.sqlite.gz > /data/database.sqlite
      tar -xzf /snap/letsencrypt.tar.gz -C /etc/letsencrypt
      node -e "$1" /data/database.sqlite
    ' sh '
      const db = new (require("/app/node_modules/better-sqlite3"))(process.argv[1], { readonly: true, fileMustExist: true });
      const r = db.pragma("integrity_check", { simple: true });
      if (r !== "ok") { console.error("SQLite integrity_check: " + r); process.exit(1); }
    ' || _die "the snapshot could not be unpacked (see above)."
fi

# ── Start ─────────────────────────────────────────────────────────────────────
echo "==> Starting Nginx Proxy Manager"
dc up -d
APP_CID="$(dc ps -q app)"
# The first start generates keys and the database. A start from a backup also
# installs the Certbot DNS plugins its certificates use, which can take minutes.
echo -n "==> Waiting for it to become healthy"
status="" restarts=0
for _ in $(seq 1 200); do   # 10 minutes
  status="$(docker inspect -f '{{.State.Health.Status}}' "$APP_CID" 2>/dev/null || true)"
  restarts="$(docker inspect -f '{{.RestartCount}}' "$APP_CID" 2>/dev/null || echo 0)"
  [[ "$status" == healthy || "$restarts" -ge 2 ]] && break
  echo -n "."
  sleep 3
done
echo ""
[[ "$status" == healthy ]] || _die "Nginx Proxy Manager did not become healthy$([[ "$restarts" -ge 2 ]] && echo " (it keeps restarting)")."

# ── From here on nothing aborts ───────────────────────────────────────────────
# NPM is up. Each step below warns and carries on, and the warnings are
# repeated at the end with what is left to do.
BUILDING=false

# Calls NPM's API from inside the container, with its own curl and jq, so the
# host needs neither and nothing depends on the published admin port. The JSON
# body is built by jq from env.* values: the password and token travel in the
# environment, never on a command line that `ps` shows.
# shellcheck disable=SC2016  # runs in the container's shell
API_SH='
set -e
umask 077
h=$(mktemp) o=$(mktemp)
trap "rm -f $h $o" EXIT
echo "Content-Type: application/json" > "$h"
if [ -n "$NPM_TOKEN" ]; then printf "Authorization: Bearer %s\n" "$NPM_TOKEN" >> "$h"; fi
code=$(jq -nc "$3" | curl -sS --max-time 600 -X "$1" -H "@$h" --data-binary @- -o "$o" -w "%{http_code}" "http://127.0.0.1:81$2")
case "$code" in
  2??) jq -r "$4" < "$o" ;;
  *) echo "NPM API $1 $2: HTTP $code - $(jq -r ".error.message // ." < "$o" 2>/dev/null || cat "$o")" >&2; exit 1 ;;
esac
'
TOKEN="" cert_id=""
_api() {  # _api <METHOD> <path> <jq program that builds the body> [jq filter for the reply]
  NPM_TOKEN="$TOKEN" NPM_A_EMAIL="$admin_email" NPM_A_PASS="$admin_password" \
  NPM_A_DOMAIN="$domain" NPM_A_CERT="${cert_id:-0}" \
    docker exec -e NPM_TOKEN -e NPM_A_EMAIL -e NPM_A_PASS -e NPM_A_DOMAIN -e NPM_A_CERT \
      "$APP_CID" sh -c "$API_SH" sh "$1" "$2" "$3" "${4:-.}" </dev/null
}

admin_ok=false published=false
if [[ "$MODE" == 1 ]]; then
  # A fresh NPM has no users and accepts this one unauthenticated - the same
  # call its setup screen makes. Not INITIAL_ADMIN_EMAIL/PASSWORD: NPM writes
  # that password to its log in plain text.
  echo "==> Creating the admin account $admin_email"
  if _api POST /api/users \
      '{name: "Administrator", nickname: "Admin", email: env.NPM_A_EMAIL, roles: ["admin"], is_disabled: false, auth: {type: "password", secret: env.NPM_A_PASS}}' \
      >/dev/null; then
    admin_ok=true
  else
    _warn "the admin account was not created (error above). Open the admin UI over an SSH tunnel (see below): NPM shows its setup screen, where you create the first user."
  fi

  if $admin_ok && [[ "$publish" == yes ]]; then
    # Certificate first, then the host: a host created with certificate_id
    # "new" stays behind on plain HTTP when Let's Encrypt fails.
    manual="In the admin UI: Certificates -> Add -> Let's Encrypt for $domain, then Hosts -> Proxy Hosts -> Add: $domain -> http 127.0.0.1 port 81, with that certificate, Force SSL and HSTS on."
    if ! TOKEN="$(_api POST /api/tokens '{identity: env.NPM_A_EMAIL, secret: env.NPM_A_PASS}' '.token // empty')" || [[ -z "$TOKEN" ]]; then
      _warn "could not log in to the API, so https://$domain is not set up. $manual"
    else
      echo "==> Requesting a Let's Encrypt certificate for $domain (this can take a minute)"
      if ! cert_id="$(_api POST /api/nginx/certificates \
          '{provider: "letsencrypt", domain_names: [env.NPM_A_DOMAIN], meta: {dns_challenge: false}}' '.id // empty')" \
          || ! [[ "$cert_id" =~ ^[0-9]+$ ]]; then
        _warn "Let's Encrypt did not issue a certificate for $domain (error above). Check that its DNS record points at this server and that port 80 is open to the internet. $manual"
      else
        # The proxy host forwards to NPM's own admin server inside the
        # container. NPM's login rate limit already handles this case (it keys
        # on the account as well as the address).
        echo "==> Creating the proxy host https://$domain -> admin UI"
        if _api POST /api/nginx/proxy-hosts \
            '{domain_names: [env.NPM_A_DOMAIN], forward_scheme: "http", forward_host: "127.0.0.1", forward_port: 81,
              certificate_id: (env.NPM_A_CERT | tonumber), ssl_forced: true, http2_support: true,
              hsts_enabled: true, hsts_subdomains: false, block_exploits: true, allow_websocket_upgrade: true,
              caching_enabled: false, access_list_id: 0, advanced_config: "", locations: [], meta: {}}' \
            >/dev/null; then
          published=true
        else
          _warn "the certificate for $domain exists, but the proxy host was not created (error above). In the admin UI: Hosts -> Proxy Hosts -> Add: $domain -> http 127.0.0.1 port 81, SSL tab: that certificate, Force SSL and HSTS on."
        fi
      fi
    fi
  fi
fi

# The public path end to end: port 443, the certificate checked against the
# domain, the proxy host, and the admin server behind it. --resolve sends it to
# this host whatever DNS says.
if $published; then
  if out="$(curl -sS --max-time 20 --resolve "$domain:443:127.0.0.1" "https://$domain/api/" 2>&1)" \
      && [[ "$out" == *'"status":"OK"'* ]]; then
    echo "==> https://$domain answers, certificate valid"
  else
    _warn "https://$domain did not answer as expected: ${out:0:200}"
  fi
fi

# ── Nightly backup ────────────────────────────────────────────────────────────
cron_line="45 2 * * * NPM_BACKUP_ROOT=$DEFAULT_BACKUP_ROOT NPM_INSTANCE_DIR=$INSTALL_DIR $SCRIPT_DIR/nginx-proxy-manager-docker-backup.sh >> $HOME/nginx-proxy-manager-backup.log 2>&1"
# Called from an if, so a failing step returns instead of ending the script.
_schedule() {
  if ! command -v crontab >/dev/null 2>&1; then
    command -v apt-get >/dev/null 2>&1 || { echo "cron is not installed."; return 1; }
    echo "==> Installing cron"
    { sudo apt-get update -qq && sudo apt-get install -y -qq cron; } >/dev/null || return 1
  fi
  if [ ! -d "$DEFAULT_BACKUP_ROOT" ]; then
    sudo install -d -m 750 -o "$(id -u)" -g "$(id -g)" "$DEFAULT_BACKUP_ROOT" || return 1
  fi
  [ -w "$DEFAULT_BACKUP_ROOT" ] || _warn "$DEFAULT_BACKUP_ROOT is not writable by $(id -un) - the nightly backup fails until it is."
  { crontab -l 2>/dev/null | grep -vF "NPM_INSTANCE_DIR=$INSTALL_DIR " || true; echo "$cron_line"; } | crontab -
}
if [[ "$backup" == yes ]]; then
  if _schedule; then
    echo "==> Nightly backup scheduled. Log: $HOME/nginx-proxy-manager-backup.log"
  else
    _warn "the nightly backup is not scheduled. Install cron, then add this line with 'crontab -e':"$'\n'"$cron_line"
  fi
fi

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo "==> Nginx Proxy Manager is running."
echo "    Install dir   : $INSTALL_DIR"
echo "    Public ports  : 80 and 443"
if $published; then
  echo "    Admin UI      : https://$domain"
fi
echo "    From this host: http://127.0.0.1:$admin_port"
echo "    Over SSH      : ssh -L 8181:127.0.0.1:$admin_port $(id -un)@<this-server>"
echo "                    then open http://localhost:8181"
if [[ "$MODE" == 1 ]] && $admin_ok; then
  echo "    Admin login   : $admin_email"
  if $generated; then
    echo "    Password      : $admin_password"
    echo "                    Not stored anywhere - put it in your password manager now."
  fi
  echo "    Then turn on two-factor authentication for it (user menu, top right)."
fi
if [[ "$MODE" == 2 ]]; then
  echo "    Logins        : the users and passwords in the snapshot"
  echo ""
  echo "    Point the DNS record of every proxied domain at this server. The"
  echo "    certificates came back with the snapshot and renew from here."
fi
echo ""
echo "    Put an app behind it: join the app's container to the '$network' network"
echo "    (README.md -> Adding an app), then add a proxy host forwarding to"
echo "    <container-name>:<container-port>, with a Let's Encrypt certificate."
echo ""
echo "    Back up / restore:"
echo "      $SCRIPT_DIR/nginx-proxy-manager-docker-backup.sh"
echo "      $SCRIPT_DIR/nginx-proxy-manager-docker-restore.sh"
if [ ${#WARN[@]} -gt 0 ]; then
  echo ""
  echo "    Needs your attention:"
  for w in "${WARN[@]}"; do echo "      - ${w//$'\n'/$'\n'        }"; done
fi
echo ""
