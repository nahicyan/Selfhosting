# Twenty

[Twenty](https://twenty.com/) is an open-source CRM. This runs Twenty's
official Docker Compose stack (`server`, `worker`, `postgres`, `redis`) behind
a host Nginx reverse proxy that terminates TLS, like every other app in this
repo.

## Layout

```
Twenty/
├── README.md
├── twenty-nginx.conf            # Reverse proxy template (placeholders: twenty.example.com, 127.0.0.1:3000)
├── dialpad-webhook-nginx.conf   # dialpad.landivo.com: POST-only to the Dialpad connector's two webhook paths (local only, git-ignored)
├── twenty/                      # Upstream source (reference only, git-ignored)
├── custom/                      # Local only, git-ignored
│   └── front-patches/           # Changes to Twenty's web app, applied in name order
│       └── 0001-top-search-bar.patch
└── scripts/
    ├── twenty-docker-install.sh # Official install path + SERVER_URL, loopback port, Nginx/certbot
    ├── twenty-docker-backup.sh  # Snapshot: database, uploaded files, .env (cron-capable)
    ├── twenty-docker-restore.sh # Restores a snapshot (full recovery, or data only)
    └── twenty-docker-custom-front.sh # Builds and applies the patched web app (top search bar)
```

Each installed instance lives at `/var/www/docker/twenty/<domain>/` by
default:

| Path                 | Contents                                                            |
|----------------------|---------------------------------------------------------------------|
| `docker-compose.yml` | Twenty's own, from the `twenty/<version>` git tag (port patched)    |
| `.env`               | Twenty's own `.env.example`, filled in by the installer (mode `600`) |

The database and uploaded files live in named Docker volumes,
`twenty-<domain>_db-data` and `twenty-<domain>_server-local-data`.

## Prerequisites

- Docker + the Docker Compose plugin (v2+)
- `curl`, `openssl`, `sed`
- At least 2GB of RAM (Twenty's own minimum)
- Nginx and certbot on the host
- A public DNS record pointing at the host

## Install

```bash
./scripts/twenty-docker-install.sh
```

You confirm the DNS record exists, then answer:

1. **Domain**, e.g. `crm.example.com`
2. **Install directory**, default `/var/www/docker/twenty/<domain>`
3. **Host port**, the `127.0.0.1:<port>` Nginx proxies to (default `3000`)
4. **Version**, default the latest `vX.Y.Z` release on Docker Hub. Like the
   official script, `VERSION=v2.38.1 ./scripts/twenty-docker-install.sh`
   preselects one.

After the summary it starts the stack, waits for the server to report healthy
(the first start sets up the database, so allow a few minutes), then offers a
Let's Encrypt certificate and the Nginx vhost.

### Same as the official installer

The script follows `twenty/packages/twenty-docker/scripts/install.sh` (the
documented one-line install):

1. Resolves the newest `vX.Y.Z` tag from Docker Hub
2. Downloads `docker-compose.yml` and `.env.example` from the matching
   `twenty/<version>` git tag, so the compose file and the image always match
3. Sets `TAG=<version>` and appends a generated `ENCRYPTION_KEY`
   (`openssl rand -base64 32`) and `PG_DATABASE_PASSWORD` (`openssl rand -hex 32`)
4. `docker compose up -d`, then waits for the server container's healthcheck

### What it changes, and why

All of these come from Twenty's own self-hosting docs
(`twenty/packages/twenty-docs/developers/self-host/`):

| Change | Why |
|---|---|
| `SERVER_URL=https://<domain>` | Twenty uses it for links in emails, OAuth callbacks and secure cookies |
| Port published as `127.0.0.1:<port>:3000` | `security.mdx`: bind to localhost when a proxy runs on the host. Ports Docker publishes skip `ufw`. |
| `COMPOSE_PROJECT_NAME=twenty-<domain>` | Upstream hardcodes `name: twenty`, so two instances on one host would share containers and volumes |

The script refuses to install when containers or volumes of the same project
already exist. Postgres keeps the password it was first started with, so a
new password on an old volume fails with `password authentication failed`.

If something fails before the server is healthy, the script removes what it
created (containers, their new volumes and the install directory), so you can
run it again.

## After install

**Sign up straight away.** Twenty runs in single-workspace mode: the first
account to sign up creates the workspace and becomes the server admin, and
sign-ups close after that. Until then, anyone who reaches the URL can claim
the instance.

Email (SMTP), Google and Microsoft sign-in and sync, S3 and AI are configured
in the app under **Settings → Admin Panel → Config**
(`IS_CONFIG_VARIABLES_IN_DB_ENABLED=true` is Twenty's default). Only
infrastructure settings stay in `.env`: `SERVER_URL`, the database, Redis and
the encryption keys.

**Back up `.env`.** Losing `ENCRYPTION_KEY` makes every secret stored in the
database unreadable (OAuth tokens, app variables, 2FA secrets). The backup
script below keeps it with every snapshot.

## Nginx reverse proxy

`twenty-nginx.conf` terminates TLS, redirects `80` → `443` and proxies to
`127.0.0.1:<port>`. Points that matter for Twenty:

- **`Host` and `X-Forwarded-Proto` are required.** Twenty builds its OAuth and
  MCP discovery URLs from them. Without them it advertises
  `http://127.0.0.1:3000`. Twenty trusts these headers from Docker's network by
  default (`TRUST_PROXY`).
- **Buffering is off.** Live record updates, AI chat replies and MCP stream
  over server-sent events, not WebSockets. Buffered, the AI chat only answers
  after a page refresh (`troubleshooting.mdx`).
- `client_max_body_size 100m` matches Twenty's own request limit.
- No `X-Frame-Options`: Twenty sets its own per route.

### Keeping it private

Twenty recommends keeping the app private and opening only the paths that
outside services call (`security.mdx`). To do that with this vhost,
uncomment the `allow`/`deny` lines in `location /` and add one location per
public path you use, for example:

```nginx
location ^~ /webhooks/ {
    proxy_pass http://127.0.0.1:3000;
    # ...same proxy_* lines as location /, without allow/deny
}
```

| Path | Needed for |
|---|---|
| `/webhooks/` | Workflow webhook triggers, Google/Microsoft push sync, SES/Resend events |
| `/s/` | Apps and logic functions with public HTTP routes |
| `/emailing/` | Unsubscribe links and open/click tracking in email campaigns |
| `/mcp`, `/oauth`, `/.well-known` | Claude.ai / ChatGPT cloud connectors (limit to their IP ranges) |

## Upgrading

```bash
./scripts/twenty-docker-backup.sh                 # back up first
cd /var/www/docker/twenty/<domain>
# set TAG=<new version> in .env
docker compose up -d
docker compose exec server yarn command:prod upgrade:status
```

The server runs every upgrade migration on start. Versions from v1.23 up can
jump straight to the latest. Pin `TAG` and upgrade on purpose. Watch Twenty's
GitHub releases for security fixes.

To undo an upgrade, set `TAG` back to the old version in `.env`, then restore
the snapshot you took before it (**Data only**). Starting the old version on
the migrated database without the restore is not supported.

With a custom web app (below), build it for the new version first, then set
`TAG` and run **Apply** instead of `docker compose up -d`.

## Custom web app (top search bar)

`custom/front-patches/` holds changes to Twenty's web app.
`0001-top-search-bar.patch` puts a search bar across the top of every page.
It opens Twenty's own record search in the side panel, the same as pressing
`/`. Results come from every object, and a character typed into the bar
carries over to the search box.

```bash
./scripts/twenty-docker-custom-front.sh
```

| Option | What it does |
|---|---|
| **1) Build** | Clones Twenty's source at a version, applies the patches and builds the web app with Twenty's own Dockerfile. It writes `twenty-front-<version>-custom.tar.gz` and a `.sha256`. Needs about 8 GB of free memory, so run it on a workstation if the server is smaller, then copy both files over. |
| **2) Apply** | On the server: unpacks the archive into `<instance>/custom/` and adds `docker-compose.override.yml`. Restarts the server with the official image plus the patched web app, then checks it is serving it. |
| **3) Remove** | Deletes the override and `custom/`, and goes back to the official image. |

Only the `server` container changes. It is the one that serves the web app.
`db`, `redis` and `worker` keep the official images. `docker-compose.yml`
and `.env` are untouched, so backup and restore work as before. A restore to a
new server brings back data and `.env`, not `custom/`: run **Apply** there
again.

The patched image is built on the server from `twentycrm/twenty:${TAG}`. It
refuses to build when the web app was built for another version. So after
`TAG` changes, `docker compose up` fails before restarting anything until you
**Apply** a web app built for the new version. A patch that no longer fits a
new version's code stops **Build** with a message saying which one. Update it
against that version's source.

## Backup

```bash
./scripts/twenty-docker-backup.sh
```

It asks where to save (default `/home/backup`) and which instance, then
writes one snapshot:

```
/home/backup/twenty/<domain>/<date-time>/
├── postgres/twenty.sql.gz         # pg_dump of the database, verified complete
├── files/local-storage.tar.gz     # the server-local-data volume (uploads)
├── config/.env                    # ENCRYPTION_KEY and all other settings
├── config/docker-compose.yml      # reference copy
├── manifest.txt                   # Twenty version, workspaces, users, storage type
└── SHA256SUMS                     # checked by the restore before it changes anything
```

That is Twenty's own backup (`pg_dump -U postgres default`, from
`docker-compose.mdx`) plus the uploaded files and `.env`, which a database
dump alone doesn't cover. `pg_dump` reads a consistent snapshot, so Twenty
keeps running. The files are archived afterwards, so a file uploaded in
between is at worst an unused extra. The script checks free space first,
verifies the dump and the archive, removes a snapshot that failed part-way,
and keeps the last 7 per domain.

The admin panel can switch storage to S3 without touching `.env`. The backup
reads the effective setting from the database. With S3, uploaded files live in
the bucket, not the snapshot: back the bucket up with your provider.

**Keep `config/.env` with the dump.** Without its `ENCRYPTION_KEY`, the secrets
in the database are unreadable. The snapshot is secret material (mode
`700`/`600`). Copy `/home/backup/twenty/` off the server.

Scheduled: set both variables and every prompt is skipped
(`TWENTY_BACKUP_KEEP` changes how many snapshots are kept, `0` = all):

```cron
15 3 * * * TWENTY_BACKUP_ROOT=/home/backup TWENTY_INSTANCE_DIR=/var/www/docker/twenty/<domain> /path/to/Twenty/scripts/twenty-docker-backup.sh >> $HOME/twenty-backup.log 2>&1
```

Run it as the user that owns the instance (it reads `.env`) and is in the
`docker` group. A lock file in the instance directory stops a backup and a
restore from overlapping.

## Restore

```bash
./scripts/twenty-docker-restore.sh
```

Pick a snapshot, the instance to restore into, and what to restore:

| Option | Restores | For |
|---|---|---|
| **1) Full recovery** | `.env` + database + files | A new server, or rolling the whole instance back |
| **2) Data only** | database + files, keeps the instance's `.env` | Undoing a deletion or a bad upgrade on the same install |

The database and files always go together: file records point at stored
files. Before anything changes, the script checks `SHA256SUMS`, the dump and
the archive. It refuses a snapshot from a newer Twenty than the target's
`TAG`, because migrations only run forward. An older snapshot is migrated on
start. **Data only** is refused when the instance's `ENCRYPTION_KEY` differs
from the snapshot's.

A restore never changes the Twenty version: `TAG` stays the target's, so the
image keeps matching that instance's `docker-compose.yml`.

It then takes a safety snapshot of the target (listed as `pre-restore`;
restore it to undo), stops `server` and `worker` (as in Twenty's own restore
steps), loads the database in one transaction, replaces the files, and waits
for the server to report healthy. You confirm by typing `restore`.

**New server:** run `twenty-docker-install.sh` with the **same domain**, then
choose **Full recovery**. The installer generated a new database password, and
Postgres only reads it when its volume is created, so Full recovery re-creates
the database volume for the snapshot's password to apply. It refuses a
snapshot from another domain.

## Useful commands

Run from `/var/www/docker/twenty/<domain>/`:

```bash
docker compose up -d                 # start
docker compose down                  # stop
docker compose ps                    # status, including health
docker compose logs -f server worker
docker compose exec db psql -U postgres default
```

## Troubleshooting

- **No emails are sent, calendar/mail sync never runs.** The worker isn't
  running: `docker compose ps worker`, then `docker compose up -d`.
- **AI chat only answers after a refresh.** Something between the browser and
  Twenty buffers responses. Check `proxy_buffering off` in the vhost and any
  CDN in front of it.
- **OAuth/MCP clients get `http://127.0.0.1` URLs.** The proxy isn't
  forwarding `Host` / `X-Forwarded-Proto`. Check with
  `curl -si -X POST https://<domain>/mcp | grep -i www-authenticate`.
- **Admin panel not accessible.**
  `docker compose exec db psql -U postgres default -c "UPDATE core.\"user\" SET \"canAccessFullAdminPanel\" = TRUE WHERE email = 'you@example.com';"`
- **`nginx -t` fails on missing certificates.** The vhost references
  `/etc/letsencrypt/live/<domain>/`. The installer only enables the site once
  that certificate exists.

## References

- [Docker Compose](https://docs.twenty.com/developers/self-host/capabilities/docker-compose) (`twenty/packages/twenty-docs/developers/self-host/capabilities/docker-compose.mdx`)
- [Setup / environment variables](https://docs.twenty.com/developers/self-host/capabilities/setup) (`setup.mdx`)
- [Securing your instance](https://docs.twenty.com/developers/self-host/capabilities/security) (`security.mdx`)
- [Upgrade guide](https://docs.twenty.com/developers/self-host/capabilities/upgrade-guide) (`upgrade-guide.mdx`)
- `twenty/packages/twenty-docker/`: the official compose file, `.env.example` and `scripts/install.sh`
