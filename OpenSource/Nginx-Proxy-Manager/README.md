# Nginx Proxy Manager (Docker)

[Nginx Proxy Manager](https://nginxproxymanager.com/) (NPM) is the host's
reverse proxy. It owns ports 80 and 443, gets and renews Let's Encrypt
certificates, and sends each domain to an app. You manage it in a web UI.

On a server that runs NPM there is **no host Nginx**. This is why there is no
`nginx-proxy-manager-nginx.conf` here, unlike the other apps. An app's proxy
settings become a *proxy host* in NPM (see [Adding an app](#adding-an-app)).

The setup follows the official docs: the `jc21/nginx-proxy-manager` image,
SQLite, and `./data` + `./letsencrypt` bind mounts. The changes from the docs
are explained at the top of [docker-compose.yml](docker-compose.yml).

## Layout

```
Nginx-Proxy-Manager/
├── README.md
├── docker-compose.yml                          # Template copied into the instance
├── nginx-proxy-manager/                        # Upstream repo, for reference only (git-ignored)
└── scripts/
    ├── nginx-proxy-manager-docker-install.sh   # .env, network, start, admin account, https admin UI, cron
    ├── nginx-proxy-manager-docker-backup.sh    # Online database copy + data + certificates, timestamped
    └── nginx-proxy-manager-docker-restore.sh   # Restore into the instance, with automatic roll-back
```

The instance lives at `/var/www/docker/nginx-proxy-manager/<domain>/`, where
`<domain>` is the admin UI's address (e.g. `npm.example.com`):

| Path                 | Contents                                                              |
|----------------------|-----------------------------------------------------------------------|
| `docker-compose.yml` | Copy of the template                                                  |
| `.env`               | Image tag, domain, network, admin port, time zone (mode `600`)        |
| `data/`              | `/data`: `database.sqlite`, `keys.json`, generated nginx config, `custom_ssl/`, `access/`, `logs/` |
| `letsencrypt/`       | `/etc/letsencrypt`: certificates, keys, renewal settings, ACME account |

`data/` and `letsencrypt/` belong to root once NPM has started. The scripts
reach them through a short-lived container, so they don't need sudo for this.

Only one NPM runs per host, because there is only one port 80. The Compose
project is always `nginx-proxy-manager` and the container is
`nginx-proxy-manager-app-1`.

## How it works

| Port | Published on        | What                                                  |
|------|---------------------|-------------------------------------------------------|
| 80   | all interfaces      | HTTP: redirects to HTTPS, and Let's Encrypt challenges |
| 443  | all interfaces      | HTTPS for every proxy host                            |
| 81   | `127.0.0.1` only    | Admin UI                                              |

**Admin UI.** The docs publish `81:81`. Ports Docker publishes bypass ufw, so
that would put the admin login on the internet over plain HTTP. Here it is on
`127.0.0.1` only, and you can reach it in two ways:

- At `https://<domain>`. The installer creates a proxy host in NPM that points
  at NPM's own admin UI, with a Let's Encrypt certificate, Force SSL, HSTS and
  Block Common Exploits turned on.
- Over an SSH tunnel:
  `ssh -L 8181:127.0.0.1:81 you@server`, then open <http://localhost:8181>.

**Reaching apps.** NPM runs on a bridge network, so `127.0.0.1` inside it is
NPM itself, not the host. NPM reaches apps in three ways:

1. **Apps in Docker** join the external network the installer creates
   (default `proxy`; this is the docs' "Best Practice: Use a Docker network").
   The proxy host forwards to `<container-name>:<container-port>`. The app
   doesn't need to publish a port at all.
2. **Services on the host** are reached at `host.docker.internal:<port>`. They
   have to listen on an address the container can reach (see below).
3. **Other servers** are reached by their IP or hostname, for example VMs on
   the LAN.

**Firewall.** You don't need ufw rules for ports 80 and 443, because Docker
opens them itself. Port 81 isn't reachable from outside.

**IPv6 clients.** If the Docker network has no IPv6, Docker's userland proxy
accepts IPv6 connections. NPM then logs the bridge gateway instead of the real
client address. IPv4 clients aren't affected.

## Prerequisites

- Docker + the Docker Compose plugin, and your user in the `docker` group
- Nothing else listening on ports 80 or 443. If a host Nginx or Apache is
  running, stop and disable it first. The installer checks this.
- To publish the admin UI: a DNS record for `<domain>` pointing at this
  server, and port 80 reachable from the internet. Let's Encrypt checks both.

## Install

```bash
./scripts/nginx-proxy-manager-docker-install.sh
```

```
  1) New instance
  2) From a backup  (disaster recovery: hosts, users and certificates as they were)
```

Prompts (press Enter to accept the default):

- **Admin UI domain**: e.g. `npm.example.com`. It also names the instance and
  its backups.
- **Publish the admin UI at https://\<domain\>**: default yes (mode 1 only).
- **Admin email / password** (mode 1 only): the first account. The email is also
  the Let's Encrypt account address. Leave the password blank to generate one.
- **Image**: default `jc21/nginx-proxy-manager:2.17.1`, pinned.
- **Docker network**: default `proxy`. A network with that name that already
  exists is reused.
- **Admin UI port on 127.0.0.1**: default `81`.
- **Time zone**: default is the host's time zone.
- **Nightly backup**: default yes (02:45 to `/home/backup`, keeps 7). If `cron`
  is missing, it is installed with `apt-get`.

Every question comes before the summary. After you confirm it, the script
runs to the end without asking anything else.

What it does:

1. Creates the instance directory, writes `.env`, and creates the Docker network
   (bridge interface `br-proxy`)
2. Pulls the image. In mode 2, it unpacks the snapshot into `data/` and
   `letsencrypt/` and checks the database with SQLite's `integrity_check`
3. Starts NPM and waits for it to report healthy (its built-in
   `/usr/bin/check-health`)
4. Mode 1: creates the admin account through NPM's API. This is the same call
   the setup screen makes. It doesn't use `INITIAL_ADMIN_PASSWORD`, because NPM
   writes that password to its log in plain text. The password travels only in
   the environment, never on a command line.
5. Mode 1, if publishing: requests the certificate, then creates the proxy host
   `https://<domain>` → admin UI. Last, it checks the public path from start to
   finish: port 443, the certificate against the domain, the proxy host and the
   admin UI behind it.
6. Schedules the nightly backup in your crontab

A generated password is shown once, at the end. **It isn't saved anywhere**, so
put it in your password manager. Then turn on two-factor authentication for the
account (the user menu at the top right).

**If something fails:**
- **Before NPM is healthy (steps 1-3):** the script prints the last log lines.
  It then removes the container, the directory, and the network if this run
  created it. Fix the cause and run it again.
- **After that (steps 4-6):** nothing aborts. A failed step prints a warning and
  the script carries on. The warnings are listed again at the end, with what is
  left to do in the UI. The most common one is Let's Encrypt failing because DNS
  doesn't point here yet. In that case: **Certificates → Add → Let's Encrypt**
  for `<domain>`, then **Hosts → Proxy Hosts → Add**: `<domain>` →
  `http` `127.0.0.1` port `81`, using that certificate, with Force SSL and HSTS.

## Adding an app

On the NPM server, answer **no** when another app's install script offers to
set up Nginx or certbot. NPM does both of those.

**1. Make the app reachable from NPM.** Add the app's web container to the
`proxy` network in its `docker-compose.yml`:

```yaml
services:
  outline:                 # the app's web service
    networks: [default, proxy]

networks:
  proxy:
    external: true
```

Then run `docker compose up -d`, and look up the container name with
`docker ps`. The `127.0.0.1:<port>` mapping the app already has can stay. NPM
doesn't use it.

For a service running on the host itself (not in Docker), forward to
`host.docker.internal:<port>`. That name resolves to the `docker0` address,
usually `172.17.0.1`. A service bound to `127.0.0.1` can't be reached from a
container, so bind it to that address instead. If ufw is active, allow the port
from NPM's network:
`sudo ufw allow in on br-proxy to any port <port> proto tcp`.

**2. Add the proxy host** in the admin UI under **Hosts → Proxy Hosts → Add**:

- **Details**: the domain, scheme `http`, forward hostname = the container name,
  port = the port **inside** the container (e.g. `3000`). Turn on
  **Block Common Exploits**, and **Websockets Support** if the app uses
  websockets.
- **SSL**: **Request a new certificate**, then turn on **Force SSL**,
  **HTTP/2** and **HSTS**.
- **Advanced**: whatever the app's `*-nginx.conf` in this repo sets on top of a
  plain proxy, such as `client_max_body_size 300m;`, longer
  `proxy_read_timeout`, or `large_client_header_buffers`. The template's comments
  say why each one is needed.

The DNS record for the domain has to point here before you request the
certificate.

## Backups

```bash
./scripts/nginx-proxy-manager-docker-backup.sh
```

Each run makes
`/home/backup/nginx-proxy-manager/<domain>/<YYYY-MM-DD-HH-MM-SS>/`:

| File                 | Contents                                                       |
|----------------------|----------------------------------------------------------------|
| `database.sqlite.gz` | Hosts, certificate records, access lists, users, settings      |
| `data.tar.gz`        | The rest of `/data`: `keys.json`, generated nginx config, `nginx/custom/`, `custom_ssl/`, `access/`. Not `logs/` |
| `letsencrypt.tar.gz` | `/etc/letsencrypt`: certificates, keys, renewal settings, ACME account |
| `config/`            | `.env` and `docker-compose.yml`                                |
| `manifest.txt`       | NPM version, plus counts of hosts, certificates and users      |
| `SHA256SUMS`         | Checked by the restore before anything changes                 |

NPM, and every site behind it, **stays up** during a backup. The database is
copied with SQLite's online backup API (the `better-sqlite3` module in NPM's own
image), so the copy is consistent even while NPM is writing. A copy that fails
SQLite's `integrity_check` fails the backup. A failed run deletes its partial
snapshot. A lock file stops a backup and a restore from running at the same
time.

The snapshot contains private keys and password hashes, so it is written mode
`700`/`600`. Copy it off the server as well, since a backup on the same disk
doesn't survive losing the server.

**Unattended (cron):** set both variables and the script asks nothing:

```bash
NPM_BACKUP_ROOT=/home/backup \
NPM_INSTANCE_DIR=/var/www/docker/nginx-proxy-manager/npm.example.com \
NPM_BACKUP_KEEP=7 \
  ./scripts/nginx-proxy-manager-docker-backup.sh
```

`NPM_BACKUP_KEEP` defaults to 7. Set it to `0` to never prune. The installer adds
the crontab line, which logs to `~/nginx-proxy-manager-backup.log`.

## Restore

```bash
./scripts/nginx-proxy-manager-docker-restore.sh
```

The restore always puts back the database, data and certificates together.
The target keeps its own `.env` (image, ports, network).

1. Checks `SHA256SUMS`, and refuses a snapshot from a newer NPM than the
   target's. NPM migrates forward only.
2. Takes a **pre-restore snapshot** of the target, so you can undo the restore
   from the same menu.
3. Unpacks the snapshot next to the live data and checks its database. NPM keeps
   serving during this step.
4. Stops NPM and swaps the directories. The current access logs are carried
   over.
5. Starts NPM and waits for it to report healthy. The sites are down only
   between steps 4 and 5, usually less than a minute.
6. If NPM isn't healthy within 10 minutes, **it rolls back by itself**: it puts
   the old directories back and starts NPM on them.

**Disaster recovery on a new server:** copy the backup folder over, then run
the installer in **mode 2**. It installs and restores in one run, with the
snapshot's image version. Then point every proxied domain's DNS record at the
new server. The certificates come back with the snapshot, and they renew from
the new server from then on.

## Upgrading

Back up first, because the only way back to an older version is a restore.
Read the [release notes](https://github.com/NginxProxyManager/nginx-proxy-manager/releases),
then:

```bash
cd /var/www/docker/nginx-proxy-manager/<domain>
nano .env        # NPM_IMAGE=jc21/nginx-proxy-manager:<new version>
docker compose pull && docker compose up -d
```

NPM migrates its database when it starts.

## Useful commands

Run these from `/var/www/docker/nginx-proxy-manager/<domain>`:

| Task               | Command                                                  |
|--------------------|----------------------------------------------------------|
| Status / health    | `docker compose ps`                                      |
| NPM log            | `docker compose logs -f app`                             |
| A host's nginx log | `sudo tail -f data/logs/proxy-host-<id>_error.log`       |
| Restart            | `docker compose restart app`                             |
| Stop / start       | `docker compose down` / `docker compose up -d`           |

`docker compose down` stops every site behind NPM. The data in `data/` and
`letsencrypt/` stays.

## Troubleshooting

- **"port 80 is already in use"**: a host web server is running. Stop it with
  `sudo systemctl disable --now nginx` (or `apache2`).
- **Let's Encrypt fails**: the domain's DNS record doesn't point here, or port 80
  isn't reachable from the internet (check the cloud firewall or router port
  forward). Repeated failures count against Let's Encrypt's rate limits, so fix
  the cause before you retry.
- **502 Bad Gateway**: NPM can't reach the forward host. Check that the app's
  container is on the `proxy` network (`docker network inspect proxy`) and that
  the port is the container's internal port.
- **Lost admin password**: NPM has no command-line reset. Another admin can
  reset it under **Users**. Otherwise restore a snapshot whose password you know.
