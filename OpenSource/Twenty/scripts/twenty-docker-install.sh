#!/bin/bash
set -euo pipefail
# =============================================================================
# Twenty Docker Install Script
# =============================================================================
# Deploys Twenty CRM (server + worker + postgres + redis) the way Twenty's own
# installer does (twenty/packages/twenty-docker/scripts/install.sh), behind a
# host Nginx reverse proxy.
#
#   <install-dir>/
#     |-- docker-compose.yml   Twenty's own, from the twenty/<version> git tag
#     `-- .env                 Twenty's own .env.example, filled in (mode 600)
#
# Same steps as the official installer:
#   1. Resolve the latest vX.Y.Z release from Docker Hub (or use VERSION=).
#   2. Download docker-compose.yml and .env.example from the matching
#      twenty/<version> tag, so the compose file and the image always match.
#   3. Set TAG=<version>, generate ENCRYPTION_KEY and PG_DATABASE_PASSWORD.
#   4. docker compose up -d, then wait for the server to report healthy.
#
# What this script adds, all from Twenty's self-hosting docs:
#   - SERVER_URL=https://<domain>
#   - the server port is published on 127.0.0.1 only, so nothing bypasses Nginx
#   - COMPOSE_PROJECT_NAME=twenty-<domain>: upstream hardcodes "twenty", which
#     would make two instances on one host share containers and volumes
#   - optional Let's Encrypt certificate and Nginx vhost (../twenty-nginx.conf)
#
# Everything else (email/SMTP, Google/Microsoft sync, S3, AI) is configured
# after install in Settings -> Admin Panel -> Config, as Twenty recommends.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NGINX_CONF_SRC="$SCRIPT_DIR/../twenty-nginx.conf"

GH_RAW="https://raw.githubusercontent.com/twentyhq/twenty"
HUB_TAGS_URL="https://hub.docker.com/v2/repositories/twentycrm/twenty/tags?page_size=100"
RELEASE_TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'

DEFAULT_BASE="/var/www/docker/twenty"
DEFAULT_PORT="3000"
CONTAINER_PORT="3000"     # NODE_PORT in Twenty's docker-compose.yml
MIN_RAM_MB=1900           # Twenty's docs: at least 2GB of RAM

BUILDING=false INSTALL_DIR="" ENV_FILE="" COMPOSE_FILE=""
WARN=()

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "ERROR: $*" >&2; exit 1; }
# Shown where it happens, and again in the list at the end.
_warn() { echo "WARNING: $*"; WARN+=("$*"); }

dc() { docker compose --project-directory "$INSTALL_DIR" -f "$COMPOSE_FILE" "$@"; }

_valid_domain() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}
_valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# What already holds a TCP port on the host: a listening socket, or a
# container publishing it (those do not always show up in ss).
_port_holder() {  # _port_holder <port>
  # Matched in awk, not `| grep -q`: under pipefail an early grep exit can make
  # ss fail with SIGPIPE, and the port would then look free.
  if command -v ss >/dev/null 2>&1 && ss -ltnH 2>/dev/null | awk -v p="$1" '$4 ~ "[:.]" p "$" { f = 1 } END { exit !f }'; then
    ss -ltnpH 2>/dev/null | grep -E "[:.]${1}[[:space:]]" | head -n3 || true
    return 0
  fi
  docker ps --format '{{.Names}}  {{.Ports}}' | grep -E ":${1}->" && return 0
  return 1
}

# Download to a temp file first, so a failure never leaves an HTTP error page
# behind as docker-compose.yml. Same retries as the official installer.
_download() {  # _download <url> <dest>
  if ! curl -fsSL --retry 3 --retry-delay 2 -o "$2.tmp" "$1"; then
    rm -f "$2.tmp"
    _die "could not download $1
       A 404 means the twenty/<version> tag does not exist (v2.9.0 and older
       predate those tags). Anything else is usually GitHub rate limiting -
       wait a minute and run this script again."
  fi
  mv "$2.tmp" "$2"
}

# The newest vX.Y.Z tag on Docker Hub, exactly as the official installer
# resolves it. Prints nothing if Docker Hub cannot be reached.
_latest_release() {
  curl -fsS --retry 3 --retry-delay 2 "$HUB_TAGS_URL" 2>/dev/null \
    | grep -o '"name":"[^"]*"' | cut -d'"' -f4 \
    | grep -E "$RELEASE_TAG_PATTERN" | sort -V | tail -n1 || true
}

# While BUILDING, a failure (or Ctrl-C) removes everything this run created:
# the containers, their volumes (new, checked below) and the install
# directory. Then the script can simply be run again.
_on_exit() {
  local rc=$?
  [[ $rc -ne 0 && "$BUILDING" == true ]] || return 0
  echo "" >&2
  echo "Install failed - removing what this run created, so it can be run again." >&2
  if [ -f "$COMPOSE_FILE" ] && [ -f "$ENV_FILE" ]; then
    dc down --volumes --remove-orphans >/dev/null 2>&1 || true
  fi
  [[ -n "$INSTALL_DIR" && "$INSTALL_DIR" != / ]] && sudo rm -rf "$INSTALL_DIR" || true
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ── Dependency check ──────────────────────────────────────────────────────────
# Docker first: every step below runs through it.
command -v docker >/dev/null 2>&1 \
  || _die "Docker is not installed. Install Docker Engine (https://docs.docker.com/engine/install/), then run this script again."
docker compose version >/dev/null 2>&1 \
  || _die "the Docker Compose plugin ('docker compose') is not installed. Install it (https://docs.docker.com/compose/install/linux/), then run this script again."
docker info >/dev/null 2>&1 \
  || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"
compose_major="$(docker compose version --short 2>/dev/null | sed -E 's/^v//; s/\..*//')"
[[ "$compose_major" =~ ^[0-9]+$ && "$compose_major" -ge 2 ]] \
  || _die "Docker Compose v2 or newer is required (found '$(docker compose version --short 2>/dev/null)')."
for cmd in curl openssl sed awk grep sort; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
# A fresh server is often root-only, with no sudo.
if [[ $EUID -eq 0 ]]; then sudo() { "$@"; }
else command -v sudo >/dev/null 2>&1 || _die "sudo is required (or run this script as root)."
fi
[ -f "$NGINX_CONF_SRC" ] || _die "twenty-nginx.conf not found at $NGINX_CONF_SRC"

echo ""
echo "=====> Twenty Install"
echo "========================================"
echo ""

# ── Prerequisites ────────────────────────────────────────────────────────────
echo "Before you continue, make sure that a DNS record for the Twenty domain"
echo "points at this server. The Let's Encrypt step at the end needs it."
echo ""
read -rp "Type 'yes' to confirm and continue: " ans_prereq
[[ "${ans_prereq,,}" == "yes" ]] || _die "Aborted - set up the DNS record first, then run this script again."

ram_mb="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
if [[ "$ram_mb" =~ ^[0-9]+$ && "$ram_mb" -gt 0 && "$ram_mb" -lt "$MIN_RAM_MB" ]]; then
  echo ""
  echo "WARNING: this server has ${ram_mb}MB of RAM. Twenty needs at least 2GB;"
  echo "         with less, its processes crash."
  read -rp "Continue anyway? [y/N] " ans_ram
  [[ "$ans_ram" =~ ^[Yy]$ ]] || _die "Aborted - add memory (or swap) first."
fi
echo ""

# ── 1. Domain ─────────────────────────────────────────────────────────────────
read -rp "Enter domain name (e.g. crm.example.com): " domain
[[ -n "$domain" ]] || _die "Domain cannot be empty."
_valid_domain "$domain" || _die "'$domain' is not a valid domain name."
# Lowercased: hostnames are case-insensitive, and the Compose project name
# derived from this has to be lowercase or Compose refuses it.
domain="${domain,,}"
PROJECT_NAME="twenty-${domain//./-}"

# Postgres keeps the password it was first started with. Volumes left from an
# earlier install of this domain would refuse the new one ("password
# authentication failed for user postgres"), so stop here instead.
leftovers="$(docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT_NAME")$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME")"
if [[ -n "$leftovers" ]]; then
  _die "containers or volumes from an earlier Twenty install of $domain still exist
       (Compose project '$PROJECT_NAME'). If that data is not needed, remove them
       with: docker compose -p $PROJECT_NAME down --volumes
       then run this script again."
fi

# ── 2. Install directory ──────────────────────────────────────────────────────
echo ""
echo "Twenty will be installed into a per-domain directory (docker-compose.yml + .env)."
read -rp "Install directory [$DEFAULT_BASE/$domain]: " answer
INSTALL_DIR="${answer:-$DEFAULT_BASE/$domain}"
INSTALL_DIR="${INSTALL_DIR/#\~/$HOME}"
INSTALL_DIR="${INSTALL_DIR%/}"
[[ "$INSTALL_DIR" = /* ]] || _die "Install directory must be an absolute path."
if [ -e "$INSTALL_DIR" ] && [ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]; then
  _die "$INSTALL_DIR already exists and is not empty - remove it first, or choose another path."
fi
ENV_FILE="$INSTALL_DIR/.env"
COMPOSE_FILE="$INSTALL_DIR/docker-compose.yml"

# ── 3. Host port ──────────────────────────────────────────────────────────────
echo ""
echo "Twenty is published on 127.0.0.1:<port> and proxied by Nginx."
read -rp "Host port [$DEFAULT_PORT]: " answer
port="${answer:-$DEFAULT_PORT}"
_valid_port "$port" || _die "Port must be a number between 1 and 65535."
if _port_holder "$port" >&2; then
  _die "port $port is already in use (above) - pick another."
fi

# ── 4. Version ────────────────────────────────────────────────────────────────
# Like the official installer, VERSION= in the environment picks the release.
echo ""
echo "==> Checking the latest Twenty release on Docker Hub..."
latest="$(_latest_release)"
default_version="${VERSION:-$latest}"
if [[ -n "$latest" ]]; then
  echo "    Latest release: $latest"
else
  echo "    Could not reach Docker Hub - enter a release tag by hand."
fi
read -rp "Twenty version${default_version:+ [$default_version]}: " answer
version="${answer:-$default_version}"
[[ -n "$version" ]] || _die "No version given, and the latest could not be resolved."
[[ "$version" =~ $RELEASE_TAG_PATTERN ]] \
  || _die "Version must be a full release tag such as v2.38.1 (not 'latest' or 'v2')."
GIT_REF="twenty/$version"

# ── Owner of the install directory ────────────────────────────────────────────
# The person behind sudo, so .env is theirs and docker compose works without it.
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  OWNER_UID="$(id -u "$SUDO_USER")"; OWNER_GID="$(id -g "$SUDO_USER")"
else
  OWNER_UID="$(id -u)"; OWNER_GID="$(id -g)"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "==================== SUMMARY ===================="
echo "Domain          : $domain"
echo "URL             : https://$domain  (SERVER_URL)"
echo "Version         : $version  (image twentycrm/twenty:$version)"
echo "Compose source  : $GH_RAW/$GIT_REF/packages/twenty-docker/"
echo "Install dir     : $INSTALL_DIR"
echo "Host port       : 127.0.0.1:$port  ->  container :$CONTAINER_PORT"
echo "Compose project : $PROJECT_NAME"
echo "Secrets         : ENCRYPTION_KEY, PG_DATABASE_PASSWORD - generated"
echo "Storage         : local disk (Docker volume ${PROJECT_NAME}_server-local-data)"
echo "================================================="
echo ""
read -rp "Proceed? [Y/n] " ans_proceed
[[ "$ans_proceed" =~ ^[Nn]$ ]] && { echo "Aborted."; exit 0; }
BUILDING=true

# ── Install directory ─────────────────────────────────────────────────────────
echo ""
echo "==> Creating $INSTALL_DIR"
sudo mkdir -p "$(dirname "$INSTALL_DIR")"
sudo install -d -m 750 -o "$OWNER_UID" -g "$OWNER_GID" "$INSTALL_DIR"

# ── Download Twenty's compose file and .env template ─────────────────────────
echo "==> Downloading docker-compose.yml and .env.example from $GIT_REF"
_download "$GH_RAW/$GIT_REF/packages/twenty-docker/docker-compose.yml" "$COMPOSE_FILE"
( umask 077; _download "$GH_RAW/$GIT_REF/packages/twenty-docker/.env.example" "$ENV_FILE" )
chmod 600 "$ENV_FILE"

grep -q 'twentycrm/twenty' "$COMPOSE_FILE" \
  || _die "$COMPOSE_FILE does not look like Twenty's compose file."

# ── Publish the server on loopback only ──────────────────────────────────────
# Upstream publishes "3000:3000" on every interface, and Docker's own firewall
# rules bypass ufw. Twenty's security guide says to bind it to 127.0.0.1 when
# a reverse proxy runs on the host.
grep -qE '^[[:space:]]*-[[:space:]]*"3000:3000"[[:space:]]*$' "$COMPOSE_FILE" \
  || _die "'- \"3000:3000\"' not found in $COMPOSE_FILE - upstream changed the port mapping; this script needs updating."
sed -i -E "s|^([[:space:]]*-[[:space:]]*)\"3000:3000\"[[:space:]]*$|\1\"127.0.0.1:${port}:${CONTAINER_PORT}\"|" "$COMPOSE_FILE"
grep -q "\"127.0.0.1:${port}:${CONTAINER_PORT}\"" "$COMPOSE_FILE" \
  || _die "could not patch the port mapping in $COMPOSE_FILE."
echo "==> docker-compose.yml: server published on 127.0.0.1:$port -> $CONTAINER_PORT"

# ── Fill in .env ──────────────────────────────────────────────────────────────
echo "==> Writing .env"
grep -q '^TAG=' "$ENV_FILE"        || _die "no TAG= line in $ENV_FILE - upstream changed .env.example."
grep -q '^SERVER_URL=' "$ENV_FILE" || _die "no SERVER_URL= line in $ENV_FILE - upstream changed .env.example."
sed -i \
  -e "s|^TAG=.*|TAG=$version|" \
  -e "s|^SERVER_URL=.*|SERVER_URL=https://$domain|" \
  "$ENV_FILE"

# Generated exactly as the official installer does. The Postgres password is
# hex because it goes into PG_DATABASE_URL unencoded.
cat >> "$ENV_FILE" <<ENV_EOF

# === Added by twenty-docker-install.sh ===
# Per-domain project name (upstream hardcodes "twenty"): keeps containers and
# volumes of two instances on one host apart.
COMPOSE_PROJECT_NAME=$PROJECT_NAME

# === Randomly generated secret ===
# Keep a copy somewhere safe. Losing ENCRYPTION_KEY makes every secret stored
# in the database unreadable (OAuth tokens, app variables, 2FA secrets).
# Rotate it only as described in Twenty's key rotation guide.
ENCRYPTION_KEY=$(openssl rand -base64 32)

PG_DATABASE_PASSWORD=$(openssl rand -hex 32)
ENV_EOF
echo "==> .env written to $ENV_FILE (mode 600)"

# ── Review ────────────────────────────────────────────────────────────────────
read -rp "Would you like to review/edit .env? [y/N] " ans_env
[[ "$ans_env" =~ ^[Yy]$ ]] && "${EDITOR:-vim}" "$ENV_FILE"

read -rp "Would you like to review/edit docker-compose.yml? [y/N] " ans_compose
[[ "$ans_compose" =~ ^[Yy]$ ]] && "${EDITOR:-vim}" "$COMPOSE_FILE"

# ── Validate ──────────────────────────────────────────────────────────────────
# Upstream's compose file forwards optional variables (STORAGE_S3_*, ...) that
# .env.example leaves unset, and Compose warns about each one on every call.
# Blank is what Compose passes anyway, so set exactly those to blank, for this
# script's own calls only - .env is not touched.
for v in $(dc config 2>&1 >/dev/null | sed -nE 's/.*The \\?"([A-Za-z_][A-Za-z0-9_]*)\\?" variable is not set.*/\1/p' | sort -u); do
  export "$v="
done
echo "==> Validating docker-compose.yml with this .env..."
dc config -q || _die "docker-compose.yml did not validate with this .env."
echo "    OK"

# ── Start ─────────────────────────────────────────────────────────────────────
echo ""
echo "==> Pulling images (this may take a while)..."
dc pull
echo "==> Starting Twenty (server, worker, db, redis)..."
# The worker waits for the server to be healthy, and upstream's healthcheck
# gives up after ~100s. A slow first start (database setup) makes this fail
# although the server is fine, so wait below and start the worker after.
if ! dc up -d; then
  echo "    The worker is not started yet - it waits for the server (see below)."
fi

# ── Wait for the server to become healthy ────────────────────────────────────
# The first start creates the database schema before the server listens, so
# this takes a few minutes. Same check as the official installer: the
# server's own healthcheck (curl /healthz inside the container).
SERVER_CID="$(dc ps -aq server)"
[[ -n "$SERVER_CID" ]] || _die "the server container was not created."
echo -n "==> Waiting for Twenty to become healthy (first start initialises the database)"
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
  echo "" >&2
  echo "Twenty did not become healthy$([[ "$restarts" -ge 2 ]] && echo " - the server keeps restarting" || echo " within 10 minutes"). Last server log lines:" >&2
  dc logs --no-color --tail 40 server >&2 || true
  echo "" >&2
  read -rp "Keep this install to troubleshoot it (otherwise it is removed)? [y/N] " ans_keep
  if [[ "$ans_keep" =~ ^[Yy]$ ]]; then
    BUILDING=false
    echo "Kept. Look at:  cd $INSTALL_DIR && docker compose logs -f server"
    echo "To start over:  docker compose down --volumes, delete $INSTALL_DIR, run this again."
  fi
  exit 1
fi

# From here on nothing aborts: Twenty is up. Each step below warns and carries
# on, and the warnings are repeated at the end with what is left to do.
BUILDING=false

# Starts the worker if the first `up` gave up on it. Without the worker no
# email is sent and calendar/mail sync never runs.
dc up -d >/dev/null 2>&1 || true
if [[ -z "$(dc ps -q --status running worker 2>/dev/null)" ]]; then
  _warn "the worker is not running, so emails and background sync will not work. Check: docker compose logs worker"
fi

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$port/healthz" 2>/dev/null || true)"
if [[ "$code" == 200 ]]; then
  echo "==> Twenty is up on 127.0.0.1:$port"
else
  _warn "the server is healthy inside Docker, but http://127.0.0.1:$port/healthz answered HTTP ${code:-000} from the host."
fi

# ── Let's Encrypt ─────────────────────────────────────────────────────────────
CERT_DIR="/etc/letsencrypt/live/$domain"
_have_cert() { sudo test -f "$CERT_DIR/fullchain.pem"; }

echo ""
if _have_cert; then
  echo "==> A certificate for $domain already exists in $CERT_DIR - skipping certbot."
else
  read -rp "Would you like to obtain a Let's Encrypt certificate now? [y/N] " ans_cert
  if [[ "$ans_cert" =~ ^[Yy]$ ]]; then
    if ! command -v certbot >/dev/null 2>&1; then
      _warn "certbot is not installed (apt install certbot python3-certbot-nginx), so no certificate was requested. Then run: sudo certbot certonly --nginx -d $domain"
    elif ! sudo certbot certonly --nginx -d "$domain"; then
      _warn "certbot did not issue a certificate for $domain (error above). Check that its DNS record points here and port 80 is open, then run: sudo certbot certonly --nginx -d $domain"
    fi
  fi
fi

# ── Nginx reverse proxy ───────────────────────────────────────────────────────
NGINX_AVAIL="/etc/nginx/sites-available/$domain"
NGINX_ENABLED="/etc/nginx/sites-enabled/$domain"
nginx_live=false

read -rp "Would you like to set up the Nginx reverse proxy? [y/N] " ans_nginx
if [[ "$ans_nginx" =~ ^[Yy]$ ]]; then
  if ! command -v nginx >/dev/null 2>&1; then
    _warn "Nginx is not installed, so no vhost was written. Install it, then copy $NGINX_CONF_SRC to $NGINX_AVAIL and replace twenty.example.com and 127.0.0.1:3000."
  else
    write_vhost=true
    if sudo test -e "$NGINX_AVAIL"; then
      read -rp "$NGINX_AVAIL already exists. Overwrite it? [y/N] " ans_over
      [[ "$ans_over" =~ ^[Yy]$ ]] || write_vhost=false
    fi
    if $write_vhost; then
      sudo cp "$NGINX_CONF_SRC" "$NGINX_AVAIL"
      sudo sed -i \
        -e "s|twenty\.example\.com|$domain|g" \
        -e "s|127\.0\.0\.1:3000|127.0.0.1:$port|g" \
        "$NGINX_AVAIL"
      echo "==> Nginx config written to $NGINX_AVAIL (domain + port substituted)"
    fi

    read -rp "Would you like to enable the site (link to sites-enabled)? [y/N] " ans_link
    if [[ "$ans_link" =~ ^[Yy]$ ]]; then
      if ! _have_cert; then
        # nginx -t would fail on the missing certificate and block every
        # later reload of this host's Nginx, not only this site's.
        _warn "not enabled: there is no certificate in $CERT_DIR yet. Get one (sudo certbot certonly --nginx -d $domain), then: sudo ln -s $NGINX_AVAIL $NGINX_ENABLED && sudo nginx -t && sudo systemctl reload nginx"
      else
        link_created=false
        if ! sudo test -e "$NGINX_ENABLED"; then
          sudo ln -s "$NGINX_AVAIL" "$NGINX_ENABLED"
          link_created=true
          echo "==> Symlink created."
        fi
        echo "==> Testing Nginx configuration..."
        if ! sudo nginx -t; then
          # Leave Nginx as it was, so its next reload does not fail.
          if $link_created; then sudo rm -f "$NGINX_ENABLED"; fi
          _warn "nginx -t failed (above), so the site was not enabled. Fix $NGINX_AVAIL, then: sudo ln -sf $NGINX_AVAIL $NGINX_ENABLED && sudo nginx -t && sudo systemctl reload nginx"
        elif sudo systemctl reload nginx; then
          nginx_live=true
          echo "==> Nginx reloaded."
        else
          _warn "nginx -t passed but 'systemctl reload nginx' failed (above) - is Nginx running?"
        fi
      fi
    fi
  fi
fi

# The public path end to end: port 443, the certificate checked against the
# domain, the vhost, and Twenty behind it. --resolve sends it to this host
# whatever DNS says.
if $nginx_live; then
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
    --resolve "$domain:443:127.0.0.1" "https://$domain/healthz" 2>/dev/null || true)"
  if [[ "$code" == 200 ]]; then
    echo "==> https://$domain answers, certificate valid"
  else
    _warn "https://$domain/healthz answered HTTP ${code:-000} through Nginx on this host - check $NGINX_AVAIL."
  fi
fi

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo "==> Twenty installation complete."
echo "    URL          : https://$domain"
echo "    Version      : $version (TAG in .env)"
echo "    Install dir  : $INSTALL_DIR"
echo "    Secrets      : $ENV_FILE (mode 600 - back this up; ENCRYPTION_KEY"
echo "                   cannot be recovered if lost)"
echo "    Data         : Docker volumes ${PROJECT_NAME}_db-data (Postgres)"
echo "                   and ${PROJECT_NAME}_server-local-data (uploaded files)"
echo ""
echo "    First sign-in: open https://$domain now and sign up. The first account"
echo "                   creates the workspace and becomes the server admin;"
echo "                   sign-ups close after that (single-workspace mode)."
echo "    Email, SSO   : Settings -> Admin Panel -> Config (SMTP under"
echo "                   EMAIL_SETTINGS, Google/Microsoft under *_AUTH)."
echo ""
echo "    Useful commands (run from $INSTALL_DIR):"
echo "    Start   : docker compose up -d"
echo "    Stop    : docker compose down"
echo "    Restart : docker compose restart"
echo "    Logs    : docker compose logs -f server worker"
echo "    Status  : docker compose ps"
echo "    Upgrade : back up, set TAG=<new version> in .env, docker compose up -d"
echo "              (migrations run on start; check: docker compose exec server"
echo "               yarn command:prod upgrade:status)"
echo ""
echo "    Back up / restore:"
echo "      $SCRIPT_DIR/twenty-docker-backup.sh"
echo "      $SCRIPT_DIR/twenty-docker-restore.sh"
if [ ${#WARN[@]} -gt 0 ]; then
  echo ""
  echo "    Needs your attention:"
  for w in "${WARN[@]}"; do echo "      - ${w//$'\n'/$'\n'        }"; done
fi
echo ""
