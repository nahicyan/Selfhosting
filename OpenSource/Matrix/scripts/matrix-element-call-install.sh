#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NGINX_CONF_SRC="$SCRIPT_DIR/../matrix-element-call-nginx.conf"

# Sets up the Element Call backend (LiveKit SFU + lk-jwt-service). Independent
# of Synapse/MAS — no shared secrets — but Synapse's well-known client JSON
# must point at this domain for clients to find it (see matrix-synapse-install.sh).

# ── Docker ────────────────────────────────────────────────────────────────────
# Checked before anything else: every step below runs through Docker.
command -v docker >/dev/null 2>&1 \
  || { echo "ERROR: Docker is not installed. Install Docker Engine (https://docs.docker.com/engine/install/), then run this script again."; exit 1; }
docker compose version >/dev/null 2>&1 \
  || { echo "ERROR: the Docker Compose plugin ('docker compose') is not installed. Install it (https://docs.docker.com/compose/install/linux/), then run this script again."; exit 1; }
docker info >/dev/null 2>&1 \
  || { echo "ERROR: cannot talk to Docker - is it running, and is $(id -un) in the docker group?"; exit 1; }

# ── Prerequisites ────────────────────────────────────────────────────────────
# Confirmed by the person running this: the Nginx site expects the certificate
# in /etc/letsencrypt/live/<domain>/, and certbot only issues it once the DNS
# record points here.
echo "Before you continue, make sure that:"
echo "  1. A DNS record for the RTC / Element Call domain points at this server."
echo "  2. A Let's Encrypt certificate for the RTC / Element Call domain exists in"
echo "     /etc/letsencrypt/live/<domain>/."
echo ""
read -rp "Type 'yes' to confirm both and continue: " ans_prereq
[[ "${ans_prereq,,}" == "yes" ]] || { echo "Aborted - set these up first, then run this script again."; exit 1; }
echo ""

# ── Gather inputs ─────────────────────────────────────────────────────────────
read -rp "Enter RTC / Element Call backend domain (e.g. rtc.example.com): " rtcdomain
[[ -z "$rtcdomain" ]] && { echo "RTC domain cannot be empty."; exit 1; }

read -rp "Enter Matrix server name, the part after ':' in user IDs (e.g. matrix.example.com): " servername
[[ "$servername" =~ ^[A-Za-z0-9.:,-]+$ ]] || { echo "Matrix server name is empty or has invalid characters. Use commas to list several."; exit 1; }

echo "==> RTC domain : $rtcdomain"
echo "==> Matrix server name : $servername"
echo

# ── Firewall question ─────────────────────────────────────────────────────────
# LiveKit runs on the host network, so ufw does filter its ports. 7880 is left
# out on purpose: only Nginx talks to it, over localhost.
UFW_RULES=(
  "7881/tcp|LiveKit SFU TCP"
  "7882/udp|LiveKit SFU UDP"
  "50100:50200/udp|LiveKit RTC UDP range"
)
ufw_ports=""
ufw_fix=""
for rule in "${UFW_RULES[@]}"; do
  ufw_ports+="${ufw_ports:+, }${rule%%|*}"
  ufw_fix+="${ufw_fix:+ && }sudo ufw allow ${rule%%|*}"
done

warnings=()
_warn() { warnings+=("$1"); echo "WARNING: $1"; }

# Looked up through sudo: Debian leaves /usr/sbin out of a normal user's PATH.
has_ufw=false
ans_ufw=""
if sudo sh -c 'command -v ufw' >/dev/null 2>&1; then
  has_ufw=true
  echo "Element Call needs these ports open to the internet:"
  for rule in "${UFW_RULES[@]}"; do
    printf '  %-16s %s\n' "${rule%%|*}" "${rule#*|}"
  done
  read -rp "Add these ufw rules? Recommended. [Y/n] " ans_ufw
  echo
fi

# ── Generate random secrets ─────────────────────────────────────────────────────
# livekit_key/secret are self-contained to this backend — shared only between
# livekit.yaml and lk-jwt-service's environment in the same docker-compose file.
livekit_key="matrixrtc"
livekit_secret=$(openssl rand -base64 48)

# Get public IP (needed for LiveKit external IP)
echo "==> Detecting public IP..."
ip=$(curl -s https://api.ipify.org)
echo "==> Public IP: $ip"

# ── Set up Element Call backend directory ───────────────────────────────────────
INSTALL_DIR="/var/www/docker/RTC/$rtcdomain"
sudo mkdir -p "$INSTALL_DIR"
cd "$INSTALL_DIR"

echo "==> Writing livekit.yaml..."
sudo tee livekit.yaml > /dev/null << LVEOF
port: 7880
bind_addresses:
  - "0.0.0.0"
rtc:
  tcp_port: 7881
  udp_port: 7882
  port_range_start: 50100
  port_range_end: 50200
  use_external_ip: true
keys:
  $livekit_key: $livekit_secret
room:
  auto_create: false
logging:
  level: info
LVEOF

echo "==> Writing docker-compose.yml..."
sudo tee docker-compose.yml > /dev/null << RTCEOF
services:
  livekit:
    image: livekit/livekit-server:latest
    container_name: livekit-sfu
    command: --config /etc/livekit.yaml
    network_mode: host
    volumes:
      - ./livekit.yaml:/etc/livekit.yaml:ro
    restart: unless-stopped

  lk-jwt-service:
    image: ghcr.io/element-hq/lk-jwt-service:latest
    container_name: lk-jwt-service
    environment:
      - LIVEKIT_JWT_BIND=:8070
      - LIVEKIT_URL=wss://$rtcdomain/livekit/sfu
      - LIVEKIT_KEY=$livekit_key
      - LIVEKIT_SECRET=$livekit_secret
      # Only these homeservers' users can start calls here (this relies on
      # room.auto_create: false in livekit.yaml). Users from other homeservers
      # can still join a call that is already running.
      - LIVEKIT_FULL_ACCESS_HOMESERVERS=$servername
    ports:
      - "127.0.0.1:8070:8070"
    restart: unless-stopped
RTCEOF

# ── Open required firewall ports ──────────────────────────────────────────────
if [[ "$has_ufw" == false ]]; then
  _warn "ufw is not installed, so no rules were added. If another firewall covers this server, open: $ufw_ports"
elif [[ "$ans_ufw" =~ ^[Nn]$ ]]; then
  _warn "ufw rules were skipped, so calls will not connect if ufw is on. Add them with: $ufw_fix"
else
  echo "==> Adding ufw rules..."
  for rule in "${UFW_RULES[@]}"; do
    sudo ufw allow "${rule%%|*}" comment "${rule#*|}" \
      || _warn "ufw did not take a rule. Add it with: sudo ufw allow ${rule%%|*}"
  done
  if [[ "$(sudo ufw status 2>/dev/null)" != "Status: active"* ]]; then
    _warn "ufw is inactive, so the rules are saved but nothing is filtered. Allow SSH first, then turn it on: sudo ufw allow OpenSSH && sudo ufw enable"
  fi
fi

# ── Start Element Call backend ──────────────────────────────────────────────────
echo "==> Starting Element Call backend..."
docker compose up -d
echo "==> Containers started."

# ── Let's Encrypt ─────────────────────────────────────────────────────────────
echo
read -rp "Would you like to obtain a Let's Encrypt certificate now? [y/N] " ans_cert
if [[ "$ans_cert" =~ ^[Yy]$ ]]; then
  sudo certbot certonly --nginx -d "$rtcdomain"
fi

# ── Nginx reverse proxy ───────────────────────────────────────────────────────
read -rp "Would you like to set up the Nginx reverse proxy? [y/N] " ans_nginx
if [[ "$ans_nginx" =~ ^[Yy]$ ]]; then
  NGINX_AVAIL="/etc/nginx/sites-available/$rtcdomain"

  if [[ ! -f "$NGINX_CONF_SRC" ]]; then
    echo "ERROR: nginx config template not found at $NGINX_CONF_SRC"
    exit 1
  fi

  sudo cp "$NGINX_CONF_SRC" "$NGINX_AVAIL"
  sudo sed -i \
    -e "s|rtc\.example\.com|$rtcdomain|g" \
    "$NGINX_AVAIL"
  echo "==> Nginx config written to $NGINX_AVAIL"

  read -rp "Would you like to enable the site (link to sites-enabled)? [y/N] " ans_link
  if [[ "$ans_link" =~ ^[Yy]$ ]]; then
    sudo ln -sf "$NGINX_AVAIL" "/etc/nginx/sites-enabled/$rtcdomain"
    echo "==> Symlink created."
  fi

  echo "==> Testing Nginx configuration..."
  sudo nginx -t
  echo "==> Reloading Nginx..."
  sudo systemctl reload nginx
  echo "==> Nginx reloaded."
fi

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo "================================================================"
echo " Element Call backend installation complete!"
echo "  RTC backend: https://$rtcdomain"
echo ""
echo "  Make sure Synapse's well-known client JSON (written by"
echo "  matrix-synapse-install.sh) points org.matrix.msc4143.rtc_foci at"
echo "  https://$rtcdomain/livekit/jwt"
echo ""
echo "  Ports needed from the internet: $ufw_ports"
echo "  If your hosting provider has its own firewall, open them there too."
if [[ ${#warnings[@]} -gt 0 ]]; then
  echo ""
  echo "  Warnings:"
  for warning in "${warnings[@]}"; do
    echo "   - $warning"
  done
fi
echo "================================================================"
