#!/bin/bash
set -euo pipefail
# =============================================================================
# Twenty Custom Web App Script
# =============================================================================
# Runs Twenty with changes to its web app (the front end), such as the search
# bar across the top of every page, while everything else stays the official
# image. The changes are the patch files in ../custom/front-patches/, applied
# in name order to Twenty's source for the version the instance runs.
#
#   1) Build  - clones Twenty's source at a version, applies the patches and
#               builds the web app with Twenty's own Dockerfile. It needs about
#               8 GB of free memory, so it can run on another machine: it writes
#               one archive, twenty-front-<version>-custom.tar.gz, to copy to
#               the server.
#   2) Apply  - on the server: unpacks that archive into <instance>/custom/,
#               adds docker-compose.override.yml and restarts the server with
#               the official image plus the patched web app.
#   3) Remove - deletes the override and goes back to the official image.
#
# Only the server container changes: it is the one that serves the web app.
# db, redis and the worker keep the official images. docker-compose.yml and
# .env are not modified, so the backup and restore scripts work as before.
#
# To upgrade an instance that runs a custom web app:
#   1. Build for the new version.
#   2. Back up, then set TAG=<new version> in .env.
#   3. Apply the new archive. It rebuilds and restarts the server.
# Between 2 and 3, `docker compose up` refuses to build the server: the image
# checks that its web app was built for TAG, so a mismatched one never runs.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/custom/front-patches"

TWENTY_GIT_URL="https://github.com/twentyhq/twenty.git"
DEFAULT_TWENTY_PATH="/var/www/docker/twenty"
RELEASE_TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'
OVERRIDE_MARKER="# Written by twenty-docker-custom-front.sh"
MIN_BUILD_RAM_MB=7500
IMAGE_REPO="twenty-custom-front"

WORK_DIR=""
INSTANCE_DIR=""
BLANKED=()

# ── Helpers ───────────────────────────────────────────────────────────────────

_die() { echo "Error: $*" >&2; exit 1; }

_env_get() {  # _env_get <file> <key> - read, never sourced
  local v
  v="$(sed -n "s/^${2}=//p" "$1" | tail -n1)"
  if [[ "$v" == \'*\' || "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s' "$v"
}

# Upstream's compose file forwards optional variables .env leaves unset, and
# Compose warns about each on every call; blank is what it passes anyway.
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
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then rm -rf "$WORK_DIR"; fi
  [[ $rc -eq 0 ]] && return
  echo "" >&2
  echo "FAILED (exit $rc)." >&2
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

_pick_instance() {
  local base f i num
  read -rep "Twenty instances base path [$DEFAULT_TWENTY_PATH]: " base
  base="${base:-$DEFAULT_TWENTY_PATH}"
  base="${base/#\~/$HOME}"
  base="${base%/}"
  [ -d "$base" ] || _die "'$base' not found."

  local found=()
  for f in "$base"/*/docker-compose.yml; do
    if [ -r "${f%/*}/.env" ] && grep -q 'twentycrm/twenty' "$f"; then
      found+=("${f%/*}")
    fi
  done
  [ ${#found[@]} -gt 0 ] || _die "No Twenty instances found in '$base'."

  if [ ${#found[@]} -eq 1 ]; then
    INSTANCE_DIR="${found[0]}"
    echo "Instance: $(basename "$INSTANCE_DIR")  ($INSTANCE_DIR)"
  else
    echo "Found instances:"
    for i in "${!found[@]}"; do
      echo "  $((i+1))) $(basename "${found[$i]}")  (${found[$i]})"
    done
    read -rp "Select instance number: " num
    if ! [[ "$num" =~ ^[0-9]+$ ]] || [ "$num" -lt 1 ] || [ "$num" -gt "${#found[@]}" ]; then
      _die "Invalid selection."
    fi
    INSTANCE_DIR="${found[$((num-1))]}"
  fi
}

# Recreates whatever the compose files now describe and waits for the server.
_restart_and_wait() {
  echo ""
  echo "==> Restarting Twenty..."
  docker compose up -d || echo "    The worker is not started yet - it waits for the server (see below)."

  local cid status="" restarts=0
  cid="$(docker compose ps -aq server | head -n1)"
  echo -n "==> Waiting for the server to become healthy"
  for _ in $(seq 1 200); do   # 10 minutes
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$cid" 2>/dev/null || true)"
    restarts="$(docker inspect -f '{{.RestartCount}}' "$cid" 2>/dev/null || echo 0)"
    [[ "$status" == healthy || "$restarts" -ge 2 ]] && break
    echo -n "."
    sleep 3
  done
  echo ""
  if [[ "$status" != healthy ]]; then
    docker compose logs --no-color --tail 40 server 2>&1 || true
    _die "the server did not become healthy. To go back to the official web app, run this script and choose Remove."
  fi
  docker compose up -d >/dev/null 2>&1 || true
}

echo ""
echo "=====> Twenty Custom Web App"
echo "========================================"

for cmd in docker tar sed sort sha256sum flock; do
  command -v "$cmd" >/dev/null 2>&1 || _die "'$cmd' is required but not installed."
done
docker compose version >/dev/null 2>&1 || _die "the Docker Compose plugin ('docker compose') is required."
docker info >/dev/null 2>&1 || _die "cannot talk to Docker - is it running, and is $(id -un) in the docker group?"

echo "  1) Build  - build the patched web app for a Twenty version (needs ~8 GB RAM)"
echo "  2) Apply  - run an instance with a built web app"
echo "  3) Remove - put an instance back on the official web app"
read -rp "Select [1/2/3]: " MODE

case "$MODE" in
# ── Build ─────────────────────────────────────────────────────────────────────
1)
  command -v git >/dev/null 2>&1 || _die "'git' is required to build."
  mapfile -t PATCHES < <(find "$PATCH_DIR" -maxdepth 1 -type f -name '*.patch' 2>/dev/null | sort)
  [ ${#PATCHES[@]} -gt 0 ] || _die "no patches in $PATCH_DIR."

  echo ""
  read -rp "Twenty version to build for (TAG in the instance's .env, e.g. v2.71.0): " VERSION
  [[ "$VERSION" =~ $RELEASE_TAG_PATTERN ]] || _die "'$VERSION' is not a release version like v2.71.0."
  read -rep "Save the archive in [$PWD]: " OUT_DIR
  OUT_DIR="${OUT_DIR:-$PWD}"
  OUT_DIR="${OUT_DIR/#\~/$HOME}"
  OUT_DIR="${OUT_DIR%/}"
  [ -d "$OUT_DIR" ] && [ -w "$OUT_DIR" ] || _die "'$OUT_DIR' is not a writable directory."
  ARCHIVE="$OUT_DIR/twenty-front-$VERSION-custom.tar.gz"

  avail_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "$avail_mb" -lt "$MIN_BUILD_RAM_MB" ]; then
    echo ""
    echo "WARNING: only ${avail_mb} MB of memory is free; Twenty's web app build uses up to 8 GB."
    echo "         Build on a bigger machine and copy the archive to the server instead."
    read -rp "Build here anyway? [y/N]: " ANS_RAM
    [[ "$ANS_RAM" =~ ^[Yy]$ ]] || exit 0
  fi

  WORK_DIR="$(mktemp -d)"
  echo ""
  echo "==> Downloading Twenty's source for $VERSION..."
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "twenty/$VERSION" "$TWENTY_GIT_URL" "$WORK_DIR/src" \
    || _die "could not clone tag twenty/$VERSION from $TWENTY_GIT_URL."

  # Every patch is checked before any is applied: one that no longer fits this
  # version's code stops the build instead of producing a half-patched app.
  echo "==> Applying patches..."
  for p in "${PATCHES[@]}"; do
    git -C "$WORK_DIR/src" apply --check "$p" 2>/dev/null \
      || _die "$(basename "$p") does not apply to $VERSION: Twenty changed the code it edits. Update the patch for this version."
  done
  for p in "${PATCHES[@]}"; do
    git -C "$WORK_DIR/src" apply "$p"
    echo "    $(basename "$p")"
  done

  echo "==> Building the web app with Twenty's Dockerfile (this takes a while)..."
  BUILD_IMAGE="$IMAGE_REPO-build:$VERSION"
  docker build -f "$WORK_DIR/src/packages/twenty-docker/twenty/Dockerfile" \
    --target twenty-front-build -t "$BUILD_IMAGE" "$WORK_DIR/src"

  echo "==> Packing the archive..."
  PKG="$WORK_DIR/pkg"
  mkdir -p "$PKG"
  cid="$(docker create "$BUILD_IMAGE")"
  docker cp "$cid:/app/packages/twenty-front/build" "$PKG/front" >/dev/null
  docker rm "$cid" >/dev/null
  docker rmi "$BUILD_IMAGE" >/dev/null
  [ -f "$PKG/front/index.html" ] || _die "the build produced no index.html."
  echo "$VERSION" > "$PKG/BUILT_FOR_TAG"
  for p in "${PATCHES[@]}"; do
    echo "$(sha256sum "$p" | cut -d' ' -f1)  $(basename "$p")"
  done > "$PKG/PATCHES"
  tar -czf "$ARCHIVE" -C "$PKG" BUILT_FOR_TAG PATCHES front
  (cd "$OUT_DIR" && sha256sum "$(basename "$ARCHIVE")" > "$(basename "$ARCHIVE").sha256")

  echo ""
  echo "Built: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
  echo "Patches:"
  sed 's/^[0-9a-f]*  /  - /' "$PKG/PATCHES"
  echo ""
  echo "Copy the archive and its .sha256 to the server, then run this script there"
  echo "and choose Apply. Docker's build cache keeps a few GB for faster rebuilds:"
  echo "'docker builder prune' frees it."
  ;;

# ── Apply ─────────────────────────────────────────────────────────────────────
2)
  echo ""
  _pick_instance
  read -rep "Path to twenty-front-<version>-custom.tar.gz: " ARCHIVE
  ARCHIVE="${ARCHIVE/#\~/$HOME}"
  [ -f "$ARCHIVE" ] || _die "'$ARCHIVE' not found."
  if [ -f "$ARCHIVE.sha256" ]; then
    (cd "$(dirname "$ARCHIVE")" && sha256sum --quiet -c "$(basename "$ARCHIVE").sha256") \
      || _die "$ARCHIVE does not match its .sha256 - copy it again."
  else
    echo "NOTE: no $(basename "$ARCHIVE").sha256 next to the archive; skipping its checksum."
  fi

  WORK_DIR="$(mktemp -d)"
  tar -xzf "$ARCHIVE" -C "$WORK_DIR" || _die "$ARCHIVE is not a readable archive."
  [ -f "$WORK_DIR/BUILT_FOR_TAG" ] && [ -f "$WORK_DIR/front/index.html" ] \
    || _die "$ARCHIVE was not made by this script's Build."
  BUILT_FOR="$(cat "$WORK_DIR/BUILT_FOR_TAG")"
  TAG="$(_env_get "$INSTANCE_DIR/.env" TAG)"
  [ "$BUILT_FOR" = "$TAG" ] \
    || _die "the archive is for Twenty $BUILT_FOR but this instance runs TAG=$TAG. Build for $TAG, or (to upgrade) back up and set TAG=$BUILT_FOR in .env first."

  cd "$INSTANCE_DIR"
  OVERRIDE="$INSTANCE_DIR/docker-compose.override.yml"
  if [ -f "$OVERRIDE" ] && ! grep -qF "$OVERRIDE_MARKER" "$OVERRIDE"; then
    _die "$OVERRIDE exists and was not written by this script. Merge it by hand."
  fi

  echo ""
  echo "Instance : $(basename "$INSTANCE_DIR") (Twenty $TAG)"
  echo "Web app  : built for $BUILT_FOR with:"
  sed 's/^[0-9a-f]*  /             /' "$WORK_DIR/PATCHES"
  echo "The server restarts (about a minute without Twenty)."
  read -rp "Apply? [y/N]: " ANS
  [[ "$ANS" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 0; }

  # The lock shared with the backup and restore scripts.
  exec 9>>"$INSTANCE_DIR/.maintenance.lock"
  flock -w 600 9 || _die "a backup or restore of this instance is still running."

  mkdir -p custom
  rm -rf custom/front.new
  mv "$WORK_DIR/front" custom/front.new
  rm -rf custom/front
  mv custom/front.new custom/front
  cp "$WORK_DIR/BUILT_FOR_TAG" "$WORK_DIR/PATCHES" custom/

  cat > custom/Dockerfile <<'DOCKERFILE'
# Written by twenty-docker-custom-front.sh: the official image with the
# patched web app from ./front. Refuses to build for any other version.
ARG TAG
FROM twentycrm/twenty:${TAG}
ARG TAG
COPY BUILT_FOR_TAG /tmp/BUILT_FOR_TAG
USER root
RUN built_for="$(cat /tmp/BUILT_FOR_TAG)" && \
    if [ "$built_for" != "$TAG" ]; then \
      echo "custom/front was built for Twenty $built_for but TAG is $TAG. Build and apply the web app for $TAG with twenty-docker-custom-front.sh, or remove docker-compose.override.yml." >&2; \
      exit 1; \
    fi && \
    rm -rf /tmp/BUILT_FOR_TAG /app/packages/twenty-server/dist/front
USER 1000
COPY --chown=1000 front/ /app/packages/twenty-server/dist/front/
DOCKERFILE

  cat > "$OVERRIDE" <<YAML
$OVERRIDE_MARKER
# The server runs the official image plus the patched web app in ./custom.
# To go back to the official image, run the script's Remove (or delete this
# file and run: docker compose up -d).
services:
  server:
    image: $IMAGE_REPO:\${TAG}
    pull_policy: build
    build:
      context: ./custom
      args:
        TAG: \${TAG}
YAML

  _quiet_compose
  docker compose config -q || _die "docker-compose.override.yml is invalid."
  _restart_and_wait

  # The web app the server now serves must be the one just applied.
  served="$(docker compose exec -T server sha256sum dist/front/index.html </dev/null | cut -d' ' -f1)"
  [ "$served" = "$(sha256sum custom/front/index.html | cut -d' ' -f1)" ] \
    || _die "the server is not serving the applied web app."

  echo ""
  echo "Done. $(basename "$INSTANCE_DIR") serves the custom web app (Twenty $TAG)."
  echo "Reload Twenty in the browser to see it."
  ;;

# ── Remove ────────────────────────────────────────────────────────────────────
3)
  echo ""
  _pick_instance
  cd "$INSTANCE_DIR"
  OVERRIDE="$INSTANCE_DIR/docker-compose.override.yml"
  [ -f "$OVERRIDE" ] || _die "this instance has no docker-compose.override.yml - it already runs the official image."
  grep -qF "$OVERRIDE_MARKER" "$OVERRIDE" || _die "$OVERRIDE was not written by this script. Remove it by hand."
  echo "The server goes back to the official twentycrm/twenty image (about a minute without Twenty)."
  read -rp "Remove the custom web app? [y/N]: " ANS
  [[ "$ANS" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 0; }

  exec 9>>"$INSTANCE_DIR/.maintenance.lock"
  flock -w 600 9 || _die "a backup or restore of this instance is still running."

  rm -f "$OVERRIDE"
  _quiet_compose
  _restart_and_wait
  rm -rf custom
  for img in $(docker image ls -q "$IMAGE_REPO" | sort -u); do
    docker rmi "$img" >/dev/null 2>&1 || true
  done
  echo ""
  echo "Done. $(basename "$INSTANCE_DIR") runs the official web app again."
  ;;
*)
  _die "Invalid selection."
  ;;
esac
