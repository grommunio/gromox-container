# Grommunio Containers

Docker Compose deployment for [grommunio](https://grommunio.com/) groupware, based on openSUSE Leap 16.1 with supervisord as process manager.

> **Warning**: This is complex software with sane defaults. For production use, change all default passwords and review the configuration carefully.

For Kubernetes there is a Helm chart: see [charts/grommunio/README.md](charts/grommunio/README.md) and [docs/kubernetes.md](docs/kubernetes.md).

## Architecture

```
                    ┌──────────────────────────────────────────┐
  Host ports        │        Docker Network (grommunio)        │
  ──────────        │                                          │
  25  ──► 2525  ──► │  ┌──────────────┐   ┌──────────────┐     │
  80  ──► 8081  ──► │  │  gromox-core │   │gromox-archive│     │
  443 ──► 8443  ──► │  │              │   │  :8443 :2693 │     │
  465 ──► 2465  ──► │  │  supervisord │   │  supervisord │     │
  587 ──► 2587  ──► │  │  18 services │   │  8 services  │     │
  993 ──► 2993  ──► │  └──────┬───────┘   └──────┬───────┘     │
  143 ──► 2143  ──► │         │                  │             │
  110 ──► 2110  ──► │  ┌──────┴───────┐   ┌──────┴───────┐     │
  995 ──► 2995  ──► │  │  gromox-db   │   │  archive-db  │     │
  8443──► 9443  ──► │  │  chat-db     │   └──────────────┘     │
                    │  │  files-db    │                        │
                    │  │  office-db   │   ┌───────────────┐    │
                    │  └──────────────┘   │ gromox-office │    │
                    │                     │  supervisord  │    │
                    │                     │  7 services   │    │
                    │                     └───────────────┘    │
                    └──────────────────────────────────────────┘
```

All service containers run unprivileged - no `privileged: true`, `SYS_ADMIN`, or special runtimes required. The public listeners are remapped above 1024; the only listener below 1024 is the local delivery of gromox-core on `127.0.0.1:24`.

## Requirements

- Docker Engine with Docker Compose v2.24 or newer (`docker compose version`)
- at least 4 GB RAM for gromox-core (8 GB with Office)
- a DNS name (`FQDN`) that points to the host; for Let's Encrypt, port 80 must be reachable from the internet
- SELinux hosts (openSUSE Leap 16, Fedora, RHEL) work out of the box: the only
  bind mount (`./gromox_letsencrypt`) is declared with the `z` label

## Quick Start

### 1. Configure

`var.env` holds the defaults and is tracked in git. Put your own values into
`var.local.env` (git-ignored); it is read after `var.env` and overrides it:

```bash
cat > var.local.env <<'EOF'
FQDN=mail.example.com
DOMAIN=example.com
ADMIN_PASS=ChangeMe
CHAT_ADMIN_PASS=ChangeMe
FILES_ADMIN_PASS=ChangeMe
SSL_INSTALL_TYPE=2
EOF
```

`ADMIN_PASS` needs at least 6 characters. Values are parsed by Docker Compose:
write a literal `$` as `$$` (or put the value in single quotes) and avoid ` #`
inside a value.

The database passwords are set on both sides: for the five MariaDB services
in `docker-compose.yml` and as `MYSQL_PASS` and `*_MYSQL_PASS` for the
applications. To change them, put the application side into `var.local.env`
and the MariaDB side into `docker-compose.override.yml` (git-ignored, Docker
Compose reads it in addition to `docker-compose.yml`). Do this before the
first start: MariaDB applies the values only when it initialises an empty
data volume.

```yaml
# docker-compose.override.yml
services:
  gromox-db:
    environment:
      MARIADB_ROOT_PASSWORD: ChangeMe
      MARIADB_PASSWORD: ChangeMe        # MYSQL_PASS
  chat-db:
    environment:
      MARIADB_ROOT_PASSWORD: ChangeMe
      MARIADB_PASSWORD: ChangeMe        # CHAT_MYSQL_PASS
  # files-db (FILES_MYSQL_PASS), office-db (OFFICE_MYSQL_PASS) and
  # archive-db (ARCHIVE_MYSQL_PASS) in the same way
```

Keep your settings in these untracked files (`var.local.env`,
`docker-compose.override.yml`, `.env`) and leave `docker-compose.yml` and
`var.env` as they are: `git pull` aborts when a tracked file that it would
update has local changes.

### 2. Start services

Docker Compose builds the three images on the first start. To run the images
published on container.grommunio.com instead, name
`docker-compose.registry.yml` in `.env` (git-ignored) before the first start.
Create `.env` with this line (add the line if the file exists):

```
COMPOSE_FILE=docker-compose.yml:docker-compose.registry.yml:docker-compose.override.yml
```

Create the override file if you have none:

```bash
[ -e docker-compose.override.yml ] || echo 'services: {}' > docker-compose.override.yml
```

Once `COMPOSE_FILE` is set, Docker Compose reads exactly the files named
there: an override file that is not listed is ignored without a message, and
a listed file that is missing is an error. Run every `docker compose` command
in this directory and without `-f`: otherwise the `COMPOSE_FILE` line is not
used and Compose builds the images locally. `docker compose config --images`
shows the images that will be used. Tags, the supported edition and the other
settings are described in [docs/REGISTRY.md](docs/REGISTRY.md).

Start the services, with either kind of image:

```bash
docker compose up -d
```

The first startup takes several minutes as each container initializes databases, generates certificates, and configures services. Follow the progress with `docker compose logs -f gromox-core` and `docker compose ps` (the containers report `healthy` once every service runs).

### 3. Access

| Service | URL |
|---------|-----|
| Webmail | `https://<FQDN>/` |
| Admin UI | `https://<FQDN>:8443/` |
| ActiveSync | `https://<FQDN>/Microsoft-Server-ActiveSync` |
| CalDAV/CardDAV | `https://<FQDN>/dav/` |
| Chat | `https://<FQDN>/chat/` (if enabled) |
| Files | `https://<FQDN>/files/` (if enabled) |
| Archive | `https://<FQDN>/archive/` (if enabled, built-in accounts `admin@local`, `auditor@local`) |

Login to the admin UI with username `admin` and the password set via `ADMIN_PASS`. Create a domain and users there; mail users log in to webmail, IMAP and SMTP with their e-mail address.

## Containers

### gromox-core

The main container running all core groupware services:

| Service | Process | Description |
|---------|---------|-------------|
| nginx | `nginx -g "daemon off;"` | Reverse proxy (web, admin, sync, DAV, files, office, archive) |
| postfix | `master -d` | Mail transport agent |
| gromox-http | `/usr/libexec/gromox/http` | HTTP/MAPI/AutoDiscover |
| gromox-imap | `/usr/libexec/gromox/imap` | IMAP server |
| gromox-pop3 | `/usr/libexec/gromox/pop3` | POP3 server |
| gromox-delivery | `/usr/libexec/gromox/delivery` | Local mail delivery |
| gromox-delivery-queue | `/usr/libexec/gromox/delivery-queue` | Delivery queue processor |
| gromox-zcore | `/usr/libexec/gromox/zcore` | MAPI core |
| gromox-istore | `/usr/libexec/gromox/istore` | Information store (exmdb, [::1]:5000; see `ISTORE_STANDALONE`) |
| gromox-midb | `/usr/libexec/gromox/midb` | Message index DB |
| gromox-event | `/usr/libexec/gromox/event` | Event notification |
| grommunio-admin-api | `uwsgi` | Admin REST API |
| grommunio-antispam | `rspamd` | Spam filtering |
| grommunio-chat | `grommunio-chat` | Messaging (optional) |
| php-fpm | `php-fpm -F` | PHP FastCGI |
| redis | `redis-server` | Cache/session store |
| saslauthd | `saslauthd -d -r -a pam` | SMTP authentication |
| crond | `cron -n` | Scheduled tasks (search index, cleanup, certbot) |

### gromox-archive

Email archiving with full-text search:

| Service | Process | Description |
|---------|---------|-------------|
| grommunio-archive | `/usr/sbin/piler` | Archive daemon |
| grommunio-archive-smtp | `/usr/sbin/piler-smtp` | Archive SMTP receiver (port 2693) |
| grommunio-archive-indexer-delta | loop | Delta indexing every `ARCHIVE_INDEXER_DELTA_INTERVAL` |
| grommunio-archive-indexer-main | loop | Daily housekeeping (merge, purge, sign, statistics) |
| grommunio-archive-schema-upgrade | script | Applies schema changes of a newer archive package to an existing database, once per start (see [Updating](#updating)) |
| searchd | `searchd --nodetach` | Sphinx full-text search |
| nginx | `nginx -g "daemon off;"` | Web interface |
| php-fpm | `php-fpm -F` | PHP FastCGI |

### gromox-office

Document editing and file sync:

| Service | Process | Description |
|---------|---------|-------------|
| ds-docservice | `DocService/docservice` | Document editor server |
| ds-converter | `FileConverter/converter` | Document format converter |
| rabbitmq | `rabbitmq-server` | Message queue for office |
| nginx | `nginx -g "daemon off;"` | Web interface |
| php-fpm | `php-fpm -F` | PHP FastCGI |
| redis | `redis-server` | Cache |
| crond | `cron -n` | Files background tasks |

## Configuration

### Environment Variables (var.env / var.local.env)

#### Required

| Variable | Description | Example |
|----------|-------------|---------|
| `FQDN` | Server fully qualified domain name | `mail.example.com` |
| `DOMAIN` | Mail domain | `example.com` |
| `ADMIN_PASS` | Admin password for grommunio (admin UI, rspamd UI), at least 6 characters | `SecurePassword123` |
| `MYSQL_HOST` | MySQL host for gromox core | `gromox-db` |
| `MYSQL_USER` | MySQL user for gromox | `grommunio` |
| `MYSQL_PASS` | MySQL password | `ChangeMe` |
| `MYSQL_DB` | MySQL database name | `grommunio` |

#### SSL/TLS

| Variable | Description | Default |
|----------|-------------|---------|
| `SSL_INSTALL_TYPE` | `0` = certificate from a built-in CA (10 years, renewed automatically), `2` = Let's Encrypt, `3` = own certificate | `0` |
| `SSL_BUNDLE` / `SSL_KEY` | Type 3: paths (inside gromox-core) of the full-chain certificate and the private key, e.g. mounted below `/etc/grommunio-common/ssl/own/` | |
| `SSL_EMAIL` | Email for Let's Encrypt notifications | `admin@DOMAIN` |
| `MAIL_DOMAINS` | Additional names for the Let's Encrypt certificate (comma separated) | |

#### Chat (optional)

| Variable | Description |
|----------|-------------|
| `ENABLE_CHAT` | `true` to set up and run grommunio-chat (default: `true`) |
| `CHAT_MYSQL_HOST` | MySQL host for chat |
| `CHAT_MYSQL_USER` | MySQL user for chat |
| `CHAT_MYSQL_PASS` | MySQL password for chat |
| `CHAT_MYSQL_DB` | MySQL database for chat |
| `CHAT_ADMIN_PASS` | Chat admin password |
| `CHAT_CONFIG` | Path to chat config (default: `/etc/grommunio-chat/config.json`) |

#### Files (optional)

| Variable | Description |
|----------|-------------|
| `ENABLE_FILES` | `true` to enable grommunio Files |
| `FILES_HOST` | Hostname of the files container (default: `gromox-office`) |
| `FILES_MYSQL_HOST` | MySQL host for Files |
| `FILES_MYSQL_USER` | MySQL user for Files |
| `FILES_MYSQL_PASS` | MySQL password for Files |
| `FILES_MYSQL_DB` | MySQL database for Files |
| `FILES_ADMIN_PASS` | Files admin password |
| `TRUSTED_PROXIES` | Networks Files trusts as reverse proxies (default: the compose network) |

#### Office (optional)

| Variable | Description |
|----------|-------------|
| `ENABLE_OFFICE` | `true` to enable grommunio Office |
| `OFFICE_HOST` | Hostname of office container (default: `gromox-office`) |
| `OFFICE_MYSQL_HOST` | MySQL host for Office |
| `OFFICE_MYSQL_USER` | MySQL user for Office |
| `OFFICE_MYSQL_PASS` | MySQL password for Office |
| `OFFICE_MYSQL_DB` | MySQL database for Office |

#### Archive (optional)

| Variable | Description |
|----------|-------------|
| `ENABLE_ARCHIVE` | `true` to enable email archiving |
| `ARCHIVE_HOST` | Hostname of archive container (default: `gromox-archive`) |
| `ARCHIVE_MYSQL_HOST` | MySQL host for Archive |
| `ARCHIVE_MYSQL_USER` | MySQL user for Archive |
| `ARCHIVE_MYSQL_PASS` | MySQL password for Archive |
| `ARCHIVE_MYSQL_DB` | MySQL database for Archive |
| `ARCHIVE_ADMIN_PASS` | Password of the built-in `admin@local` account (default: `ADMIN_PASS`) |
| `ARCHIVE_AUDIT_PASS` | Password of the built-in `auditor@local` account (default: `ADMIN_PASS`) |
| `ARCHIVE_RETENTION_DAYS` | Retention of newly archived mail in days. Default: `2557` (7 years) |
| `ARCHIVE_INDEXER_DELTA_INTERVAL` | Sphinx delta indexer interval (sleep-compatible format, e.g. `600`, `10m`, `1h`). Default: `10m` |
| `ARCHIVE_INDEXER_MAIN_INTERVAL` | Interval between daily housekeeping runs (main merge, purge, sign, stats, daily-report). Default: `24h` |

#### Keycloak SSO (optional)

| Variable | Description |
|----------|-------------|
| `ENABLE_KEYCLOAK` | `true` to enable the integration with a Keycloak server that you run (the images do not contain one) |
| `KEYCLOAK_REALM` | Keycloak realm name |
| `KEYCLOAK_URL` | URL of the Keycloak server, e.g. `https://sso.example.com/` |
| `KEYCLOAK_CLIENT_ID` | OAuth client ID |
| `KEYCLOAK_CLIENT_SECRET` | OAuth client secret |

#### Advanced

| Variable | Description | Default |
|----------|-------------|---------|
| `INDEX_SCHEDULE` | cron schedule for the webmail full-text search index (`grommunio-index`), empty disables | `*/15 * * * *` |
| `CLEAR_DBS` | `true` to drop and recreate a populated core database when the database initialisation runs (first start with an empty `gromox_config` volume). **Destroys all mail metadata** | `false` |
| `MYSQL_ROOT_PASS` | MySQL root password (required if `CLEAR_DBS=true`) | |
| `FORCE_RECONFIG` | `true` to re-run the one-time initialisation of gromox-core on the next start (certificate check, admin password set to `ADMIN_PASS`, chat admin). The database initialisation is not repeated | `false` |
| `ARCHIVE_NEW_KEY` | `true` to let gromox-archive create a new encryption key although the archive database already references mails (they become unreadable) | `false` |
| `CORE_HOST` | Hostname of the core container as seen from archive/office (mail relay) | `gromox-core` |
| `RELAYHOST` | SMTP relay host for outbound mail | (empty) |
| `MESSAGE_SIZE_LIMIT` | Largest message postfix accepts, in bytes (`message_size_limit`, 0 = unlimited). gromox itself accepts up to 64 MiB | `37748736` (36 MiB) |
| `ISTORE_STANDALONE` | `gromox.cfg:istore_standalone`: `3` runs the Information Store as `gromox-istore` with one worker process per mailbox, `1` as one `gromox-istore` process, `0` inside `gromox-http` | `3` |
| `TIMEZONE` | Timezone | `Europe/Vienna` |
| `TRUSTED_PROXIES` | Networks grommunio Files trusts as reverse proxies | the compose network |
| `LOGFILE` | Setup log file path | `/var/log/grommunio-setup.log` |
| `X500` | X.500 organization identifier (auto-generated if empty) | |

## Port Mapping

The container ports in this table are above 1024. One listener inside
gromox-core uses a lower port: gromox-delivery-queue on `127.0.0.1:24` (local
delivery, not published). Docker allows that by default; see
[docs/kubernetes.md](docs/kubernetes.md), "Capabilities", for what it needs
when capabilities are dropped.

| Host Port | Container Port | Protocol | Service |
|-----------|---------------|----------|---------|
| 25 | 2525 | SMTP | Postfix inbound mail |
| 80 | 8081 | HTTP | nginx (Let's Encrypt challenges, HTTP→HTTPS redirect) |
| 443 | 8443 | HTTPS | nginx (webmail, sync, DAV, files, office, archive) |
| 465 | 2465 | SMTPS | Postfix implicit TLS, authenticated submission |
| 587 | 2587 | Submission | Postfix STARTTLS, authenticated submission |
| 993 | 2993 | IMAPS | Gromox IMAP over TLS |
| 995 | 2995 | POP3S | Gromox POP3 over TLS |
| 143 | 2143 | IMAP | Gromox IMAP (STARTTLS) |
| 110 | 2110 | POP3 | Gromox POP3 (STARTTLS) |
| 8443 | 9443 | HTTPS | Grommunio Admin Web UI |

The archive container exposes ports **8443** (nginx) and **2693** (archive SMTP) on the Docker network only (not on the host). The office container exposes **8443** on the Docker network only.

## Volumes

| Volume | Mount Point | Purpose |
|--------|-------------|---------|
| `cert_data` | `/etc/grommunio-common/ssl` | TLS certificate and key (shared across containers) |
| `gromox_config` | `/etc/gromox` | Gromox service configuration, X500 id, init markers |
| `gromox` | `/var/lib/gromox` | Gromox data (mailboxes) |
| `postfix_spool` | `/var/spool/postfix` | Mail queue |
| `redis_data` | `/var/lib/redis` | rspamd statistics (Bayes), greylisting, history |
| `grommunio_admin_api` | `/var/lib/grommunio-admin-api` | Admin API data |
| `grommunio_admin_config` | `/etc/grommunio-admin-api` | Admin API configuration (LDAP settings) and JWT signing key |
| `grommunio_admin_license` | `/etc/grommunio-admin-common/license` | Uploaded license |
| `grommunio_antispam` | `/var/lib/grommunio-antispam` | Antispam data |
| `grommunio_dav` | `/var/lib/grommunio-dav` | Cache database of the CalDAV/CardDAV address list (GAL), written only when that list is enabled; the sync state is kept in the mailboxes |
| `grommunio_web` | `/var/lib/grommunio-web` | Webmail sessions and search indexes |
| `grommunio_chat_config` | `/etc/grommunio-chat` | Chat configuration |
| `grommunio_chat_data` | `/var/lib/grommunio-chat` | Chat uploads and plugins (the web client in `client/` is replaced by the one of the image on every start) |
| `./gromox_letsencrypt` (bind) | `/etc/letsencrypt` | Let's Encrypt account, certificates and renewal state |
| `files_data` | `/var/lib/grommunio-files` | Files configuration and user data |
| `office_data` | `/var/lib/grommunio-office` | Office document cache and the Files/Office JWT secret |
| `archive_data` | `/var/lib/grommunio-archive` | Archived mail store, search index and the **encryption key** |
| `opensuse_data` | `/data` | Shared data volume (legacy) |
| `gromox_services` | `/home/gromox-services` | Service scripts (legacy) |
| `gromox_mysql_data` | MariaDB data | Core database |
| `chat_mysql_data` | MariaDB data | Chat database |
| `files_mysql_data` | MariaDB data | Files database |
| `office_mysql_data` | MariaDB data | Office database |
| `archive_mysql_data` | MariaDB data | Archive database |

Everything that is not on a volume is regenerated from the environment on every container start, so containers can be recreated (image update, `docker compose up` after a configuration change) without losing anything.

## Operations

### Viewing service status

```bash
docker compose ps                                    # healthy = all services running
docker exec gromox-core supervisorctl status
docker exec gromox-archive supervisorctl status
docker exec gromox-office supervisorctl status
```

### Restarting a single service

```bash
docker exec gromox-core supervisorctl restart nginx
docker exec gromox-core supervisorctl restart postfix
docker exec gromox-core supervisorctl restart gromox-imap
```

### Viewing service logs

```bash
# Container log (entrypoint, configuration)
docker compose logs gromox-core

# Supervisor logs (service start/stop/crash)
docker exec gromox-core cat /var/log/supervisord.log

# Per-service logs
docker exec gromox-core cat /var/log/supervisor-nginx.log
docker exec gromox-core cat /var/log/supervisor-gromox-imap-err.log

# Setup log (initialisation and configuration)
docker exec gromox-core cat /var/log/grommunio-setup.log

# Follow logs in real-time
docker exec gromox-core tail -f /var/log/supervisor-postfix.log
```

### Changing the configuration

Edit `var.local.env` and recreate the containers:

```bash
docker compose up -d
```

Configuration derived from the environment (hostnames, feature flags, nginx,
postfix, gromox settings, Files settings) is re-applied on every start, and
with it the password of the rspamd UI (`ADMIN_PASS`) and the passwords of the
built-in archive accounts (`ARCHIVE_ADMIN_PASS`, `ARCHIVE_AUDIT_PASS`).
Credentials of other accounts that exist already are not changed; to reset the
grommunio admin password to `ADMIN_PASS` (and re-run the other one-time steps:
certificate check, chat admin creation) set `FORCE_RECONFIG=true` once, run
`docker compose up -d`, then remove it again.

### Updating

An update replaces the containers by new ones; the data is on volumes and is
kept. The new containers write the configuration again and bring the
databases up to date themselves (see the table below). Starting the previous
images again does not undo that: the way back is the backup of step 1.

Two changes to know about before an update from an earlier version:

* The default of `ADMIN_PASS` in `var.env` has changed. On an installation
  that never set its own value, the password of the rspamd UI and of the
  built-in archive accounts `admin@local` and `auditor@local` (unless
  `ARCHIVE_ADMIN_PASS` and `ARCHIVE_AUDIT_PASS` are set) follows the
  environment on every start and therefore changes to the new default with
  this update. The password of the admin UI is set only by the first
  initialisation and stays as it is. Set your own `ADMIN_PASS` in
  `var.local.env`.
* The Keycloak server and grommunio-auth are no longer part of the
  `gromox-core` image. The web server routes that came with them are gone as
  well: `/auth/` and the routes of the gromox-http OIDC bridge (`/adfs/`,
  `/oidc/`, `/common/v2.0/.well-known/openid-configuration`). The images never
  configured that bridge; if you configured it yourself, mount a file with
  these three locations into `/etc/grommunio-common/nginx/locations.d/`.
  `ENABLE_KEYCLOAK` needs a Keycloak server that you run.

Step 2 does not touch the running containers. To keep the downtime short, you
can do it first and step 1 directly before step 3. In that case, run
`git rev-parse --short HEAD`, the first command of the block in step 1, before
`git pull`: after `git pull` it prints the new commit, not the one to return
to. Use this order when you move edits out of the tracked files in step 2: the
backup then contains `var.local.env` and `docker-compose.override.yml` as they
are after the move.

1. **Back up** as described under [Backup](#backup), with the application
   containers stopped, and keep what you are running:

   ```bash
   git rev-parse --short HEAD     # the state of the compose files
   for c in core archive office; do
     ref=$(docker inspect --format '{{.Config.Image}}' gromox-$c) || continue
     tag=before-update   # locally built images: they cannot be built again with the previous packages
     case "$ref" in      # registry images: their build tag, the GROMMUNIO_TAG to return to
       */*) tag=$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' gromox-$c) ;;
     esac
     docker tag "$(docker inspect --format '{{.Image}}' gromox-$c)" "${ref%:*}:$tag" && echo "kept ${ref%:*}:$tag"
   done
   ```

   The loop gives the images of the three containers a tag that the update
   does not move, so that they stay available on this host. It reads the
   running containers: run it before step 3 and not again after it. With
   locally built images, a run after the new containers have started moves
   the tag `before-update` to the new images, and the previous ones have no
   name left. The registry removes old builds after a while: copy a build
   that you may need for longer into your own registry or keep it with
   `docker save`.

2. **Get the new version.** `git pull` belongs to both ways: the compose
   files and the images are maintained together. It aborts when a tracked
   file that it would update has local changes; `git status --short` and
   `git diff` show your edits. Save them and the configuration that Compose
   uses before you move anything:

   ```bash
   git diff var.env docker-compose.yml > local-changes.diff
   docker compose config > config-before.yml
   ```

   `config-before.yml` contains every password and the diff those that you
   changed; both lie in this directory, where git lists them as untracked:
   delete them when the update is checked. Move your values out, settings
   from `var.env` into `var.local.env` and database passwords from
   `docker-compose.yml` into `docker-compose.override.yml` (see
   [Configure](#1-configure)). Move other changes of `docker-compose.yml`
   (ports, volumes) into `docker-compose.override.yml` as well; a list such
   as `ports` is added to, write `ports: !override [...]` to replace it
   (Docker Compose 2.24.4 or newer). Check with
   `git diff var.env docker-compose.yml` that every change is now in
   `var.local.env` or `docker-compose.override.yml`, then undo the edits with
   `git checkout -- var.env docker-compose.yml`. This command discards them
   and cannot be undone.

   Locally built images:

   ```bash
   git pull
   docker compose build --pull --no-cache
   docker compose pull                      # MariaDB
   ```

   `--no-cache` is needed. The packages are installed in the first layers of
   the Dockerfiles; without it Docker reuses these layers, and with them the
   packages of your previous build, as long as the base image is unchanged.

   Images from the registry (`docker-compose.registry.yml`):

   ```bash
   git pull
   docker compose pull
   ```

   This fetches the newest build of the tag in `GROMMUNIO_TAG` (default: the
   release line `2026.06`) and of the MariaDB image, see
   [docs/REGISTRY.md](docs/REGISTRY.md). Verify the signatures of the tags
   that you pull, see [Signatures](docs/REGISTRY.md#signatures) there.

3. **Recreate the containers** whose image or configuration changed. If you
   moved changes in step 2, compare the configuration with the saved one
   first:

   ```bash
   docker compose config | diff config-before.yml -
   ```

   The output shows the image names and what the new files changed, for
   example a new default. A port, a volume, a password or a setting of yours
   that appears there was not carried over. Then:

   ```bash
   docker compose up -d
   ```

4. **Check:**

   ```bash
   docker compose ps       # all "healthy" after a few minutes
   docker compose logs gromox-core gromox-archive gromox-office | grep -E "ERROR|WARNING|schema-upgrade:"
   ```

   `healthy` means that every service process is running, not that the
   applications work: open webmail, the admin UI and, where enabled, chat,
   Files and the archive once. Send a message to a mailbox from outside and
   from that mailbox to an external address, and check that the mail queue
   empties: `docker exec gromox-core postqueue -p` prints
   `Mail queue is empty` when no message waits.

5. **Clean up** when you no longer need the way back: remove the images that
   step 1 kept. Images from the registry, with the names that the loop
   printed:

   ```bash
   docker image rm <image>:<build tag>
   ```

   Locally built images:

   ```bash
   for c in core archive office; do docker image rm grommunio-gromox-$c:before-update; done
   ```

What the new containers do with the existing data:

| Data | On the start of the new container |
|------|-----------------------------------|
| Configuration (nginx, postfix, gromox, Files, archive) | written again from the environment, on every start |
| gromox user database (`gromox-db`) | schema upgraded by `gromox-istore` (`gromox-http` with `ISTORE_STANDALONE=0`) |
| Mailboxes (`gromox`) | each mailbox is upgraded when it is opened for the first time (the mailbox is not available meanwhile; its database file can temporarily grow to double its size, so keep free space on the volume) |
| Files (`files-db`, `files_data`) | `occ upgrade` before the services start. A failure is logged as `ERROR: grommunio Files upgrade failed` with the cause and the container is healthy all the same; Files does not work until the upgrade succeeds, which is tried again on every start |
| Chat (`chat-db`, `grommunio_chat_data`) | the chat server migrates its database; the web client on the volume is replaced by the one of the image, uploads and plugins are kept |
| Archive (`archive-db`) | schema changes of the archive package are applied in the background after the services have started, the archive keeps working meanwhile (log lines with `schema-upgrade:`). A change that rebuilds tables can take minutes on a large archive; an interrupted run is repeated on the next start. A rebuild needs free space of about the size of the table on the volume of the archive database (`archive_mysql_data`); without it the upgrade fails with `The table ... is full`. The upgrade gives up after two minutes of waiting for a lock that another transaction holds on a table, and statements on that table wait as long; a schema change that another run of the upgrade still executes is waited for until it is done. A run that failed is repeated on the next start as well |
| MariaDB (`*_mysql_data`) | system tables are upgraded when the MariaDB release series changed (`MARIADB_AUTO_UPGRADE`) |
| Admin password, chat admin account | not touched (one-time steps, see `FORCE_RECONFIG`) |
| Certificate | kept, and handled as on every start: an own certificate is copied again, certbot is tried again while there is no Let's Encrypt certificate, a certificate of the built-in CA that is about to expire is issued again |

#### Going back

Starting the previous images again works as long as you have them. If the
update changed the compose files, `git checkout <commit>` with the commit
printed in step 1 brings back the ones that belong to these images
(`git checkout -` returns to the current ones). An installation that began to
use `docker-compose.registry.yml` with this update stays on the current
files: the earlier commit does not have that file, and Docker Compose stops
with an error as long as `.env` names it. Before you start the previous
images, read the list below about the data that the newer software leaves
behind: one of its items names two commands that are needed directly after
the start when the gromox-core build is older than `2026.11-202612172017` or
when you built the image before the project had the `gromox-istore` service.
Then:

* Registry images: set `GROMMUNIO_TAG` in `.env` to the build kept in step 1,
  then `docker compose up -d` (the image is on the host; `docker compose pull`
  only works while the registry still has that build).
* Locally built images: `docker tag grommunio-gromox-core:before-update grommunio-gromox-core`
  (the same for `-archive` and `-office`), then `docker compose up -d`. If you
  changed to the registry images with this update, remove the `COMPOSE_FILE`
  line from `.env` first.

The data stays as the newer software left it:

* grommunio Files does not run on data of a newer Files version, not even of
  a newer patch level. The older image changes nothing: gromox-office is
  healthy, and `/files/` answers with HTTP 503. Its log then says
  `ERROR: grommunio Files cannot start` with the reason. A build with a
  `2026.11-` build tag logs
  `WARNING: Files database grofiles is populated but config.php is missing: not re-installing to avoid data loss. Restore /var/lib/grommunio-files/config/config.php or drop the database.`
  instead. The file is in place: do not drop the database. Use an image with
  the Files version of the data, or restore the backup.
* The upgraded schemas of the gromox, chat and archive databases and of the
  mailboxes are kept; older software is not tested on them.
* An image with a `2026.11-` build tag does not replace the web client of
  grommunio Chat on the volume, so the volume keeps the client of the newer
  image. If that client differs from the one in the older image, the page
  `/chat/` names a script that the older image does not have, the request for
  it is answered with HTTP 404, and the chat web interface does not load. The
  chat server itself runs. Updating again or restoring the backup ends this.
* A gromox-core build older than `2026.11-202612172017`, and an image that
  you built before the project had this service, has no `gromox-istore`
  service (`docker exec gromox-core ls /etc/supervisor.d/` then lists no
  `gromox-istore.conf`), but finds the setting of the newer image in its
  configuration and then serves no mailbox: the container is healthy, the
  check of step 4 shows no error, a login works, and no mailbox can be
  opened. Mail that arrives in this state is accepted and not delivered; it
  stays in `/var/lib/gromox/queue/save`, also after the following commands.
  Directly after starting such an image run
  `docker exec gromox-core sed -i 's/^istore_standalone=.*/istore_standalone=0/' /etc/gromox/gromox.cfg`
  and `docker compose restart gromox-core`.
* A gromox-core build from `2026.11-202612172017` on that still carries a
  `2026.11-` build tag has the numeric IDs of the accounts `grodav` and
  `grosync` the other way round than all other builds, and cannot write the
  files that those have left in `/var/lib/grommunio-dav`. After starting it
  run `docker exec gromox-core chown -R grodav:grodav /var/lib/grommunio-dav`.

To get back to the state before the update, first select the previous images
as described above, without starting them, then restore the backup of step 1
(see [Backup](#backup)); its last command starts the containers. Everything
that happened after the backup (mail, also accepted mail that is still in
the queue, changes in mailboxes, archived mail, uploaded files) is lost by
that.

### Updating SSL certificates

**Built-in CA** (`SSL_INSTALL_TYPE=0`, the default): gromox-core creates a local CA and issues the server certificate from it (valid 10 years, renewed automatically before expiry). The CA certificate is trusted by all containers; install it on your clients to avoid certificate warnings:
```bash
docker cp gromox-core:/etc/grommunio-common/ssl/ca.pem grommunio-ca.pem
```
To start over with a new CA and certificate (this re-runs the one-time initialisation, which also sets the admin password back to `ADMIN_PASS`):
```bash
docker exec gromox-core rm -f /etc/grommunio-common/ssl/ca.key /etc/grommunio-common/ssl/ca.pem /etc/grommunio-common/ssl/server-bundle.pem /etc/grommunio-common/ssl/server.key /etc/gromox/.setup/entry_done
docker compose restart gromox-core gromox-archive gromox-office
```

**Let's Encrypt** (set `SSL_INSTALL_TYPE=2`):
- Certbot runs during the first start; port 80 must be reachable from the internet
- Renewal is attempted every 12 hours via cron; nginx is stopped only while a renewal actually runs
- Renewal deploys the new certificate and restarts the TLS services automatically
- If Certbot fails, an existing certificate is kept, otherwise one from the built-in CA is generated

**Own certificates** (set `SSL_INSTALL_TYPE=3`): mount the full-chain certificate and the key into gromox-core and point `SSL_BUNDLE` / `SSL_KEY` at them, e.g. in a `docker-compose.override.yml`:
```yaml
services:
  gromox-core:
    volumes:
      - ./certs:/etc/grommunio-common/ssl/own:ro,z
```
```
SSL_INSTALL_TYPE=3
SSL_BUNDLE=/etc/grommunio-common/ssl/own/fullchain.pem
SSL_KEY=/etc/grommunio-common/ssl/own/privkey.pem
```
The files are copied into the shared certificate volume on every start of gromox-core, so a renewed certificate is picked up with `docker compose restart gromox-core gromox-archive gromox-office`.

### Backup

Key data to back up. With the application containers stopped, the dumps and
the volume archives fit together and are a state you can return to, for
example before an update. The applications are down for the duration, and
the archives need the space of all mailboxes again. A later run writes to
the same files in `backup/`: rename the directory first to keep an earlier
backup, for example the one taken before an update. Run the blocks in the
directory of `docker-compose.yml` (the mounts of `backup` carry the `z` label
for SELinux hosts, like the bind mount in `docker-compose.yml`):

```bash
mkdir -p backup
# the applications stop, the databases keep running for the dumps
docker compose stop gromox-core gromox-archive gromox-office

# Databases (consistent dumps). A dump replaces the previous one only when it is complete.
for db in gromox-db chat-db files-db office-db archive-db; do
  docker exec $db sh -c 'mariadb-dump --all-databases --single-transaction -uroot -p"$MARIADB_ROOT_PASSWORD"' > backup/$db.sql.new \
    && tail -n 1 backup/$db.sql.new | grep -q '^-- Dump completed' \
    && mv backup/$db.sql.new backup/$db.sql || echo "DUMP OF $db FAILED: backup/$db.sql was not replaced"
done

# Mailboxes, configuration, certificates, mail queue, Files data, archive store + key, chat uploads, rspamd data
for v in gromox gromox_config cert_data grommunio_admin_api grommunio_admin_config grommunio_admin_license \
         grommunio_antispam grommunio_dav grommunio_web grommunio_chat_config grommunio_chat_data \
         postfix_spool redis_data files_data office_data archive_data; do
  docker run --rm -v grommunio_$v:/data:ro -v "$(pwd)/backup:/backup:z" busybox tar czf /backup/$v.tar.gz /data \
    || echo "ARCHIVE OF $v FAILED"
done

# Let's Encrypt state
tar czf backup/letsencrypt.tar.gz gromox_letsencrypt/

# Your settings, where present
cp -p var.local.env .env docker-compose.override.yml backup/ 2>/dev/null

docker compose start gromox-core gromox-archive gromox-office   # unless an update follows
```

A line with `FAILED` names a part that this run could not back up (a dump of
an earlier run is left in place, and the incomplete one stays as
`backup/<db>.sql.new`): repeat the backup then. The lines `socket ignored`
that `tar` prints are harmless. To check a finished backup:

```bash
tail -qn 1 backup/*.sql
gzip -t backup/*.tar.gz && echo "archives complete"
```

The first command prints one line `-- Dump completed on <date>` per dump, the
second prints `archives complete` when every archive can be read. Leave out
the last command of the backup block when an update follows directly: the
update starts the containers. If you keep settings in
`variables_data/var.env` or mount a certificate directory of your own, copy
them as well.

To restore, stop the application containers, load the dumps into the running
database containers and unpack the archives into the volumes. Put
`var.local.env` and `docker-compose.override.yml` of the backup back first if
they are lost or have changed: the restored databases carry the passwords of
that time (`.env` is in the backup as well, for a restore into a new
directory). The block reads the directory `backup`. To restore a backup whose
directory you renamed, rename the current `backup` directory, if there is
one, and give the directory of that backup the name `backup` again.

```bash
# nothing is changed unless all five dumps are complete and every volume has a readable archive
ok=1
for db in gromox-db chat-db files-db office-db archive-db; do
  tail -n 1 backup/$db.sql | grep -q '^-- Dump completed' || { echo "backup/$db.sql is missing or incomplete"; ok=0; }
done
for v in gromox gromox_config cert_data grommunio_admin_api grommunio_admin_config grommunio_admin_license \
         grommunio_antispam grommunio_dav grommunio_web grommunio_chat_config grommunio_chat_data \
         postfix_spool redis_data files_data office_data archive_data; do
  [ -e backup/$v.tar.gz ] || { echo "backup/$v.tar.gz is missing"; ok=0; }
done
for f in backup/*.tar.gz; do gzip -t "$f" || { echo "$f is missing or damaged"; ok=0; }; done

[ $ok = 1 ] && {
  docker compose stop gromox-core gromox-archive gromox-office
  for db in gromox-db chat-db files-db office-db archive-db; do
    docker exec $db sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS \`$MARIADB_DATABASE\`"'
    docker exec -i $db sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"' < backup/$db.sql
  done
  for f in backup/*.tar.gz; do
    v=$(basename "$f" .tar.gz); [ "$v" = letsencrypt ] && continue
    docker run --rm -v grommunio_$v:/data -v "$(pwd)/backup:/backup:z" busybox \
      sh -c "find /data -mindepth 1 -delete && tar xzf /backup/$v.tar.gz -C /"
  done
  # Let's Encrypt state: tar xzf backup/letsencrypt.tar.gz
  docker compose up -d
}
```

The dumps contain the MariaDB system tables: load them into the MariaDB
release series they were taken from. A backup that was made with an earlier
version of this section has no archive of some volumes: take their names out
of the list of the check, these volumes then keep their content.

### Upgrading from the previous container layout

1. **Configuration.** Earlier versions told you to edit the tracked `var.env`
   and to copy it to `variables_data/var.env`. `variables_data/var.env` is
   still read (between `var.env` and `var.local.env`), so the effective values
   do not change. Before `git pull`, move local edits of the tracked file out
   of the way, otherwise the pull aborts:
   ```bash
   [ -e var.local.env ] || cp var.env var.local.env   # keep your values (or use variables_data/var.env)
   git checkout -- var.env
   git pull
   ```
   Then remove `CLEAR_DBS` from `var.local.env` and `variables_data/var.env`:
   `var.env` of earlier versions shipped `CLEAR_DBS="true"`. On an initialised
   deployment it does nothing (gromox-core warns about it on every start), but
   it drops the core database as soon as gromox-core starts with an empty
   `gromox_config` volume.
2. **Data that was not on a volume.** Earlier versions kept the archive store
   and encryption key, the Files data and `config.php`, and the chat uploads in
   the container layer. If those containers were never recreated, copy the data
   out *before* the first `docker compose up -d` with the new version:
   ```bash
   docker cp grommunio-gromox-archive-1:/etc/grommunio-archive/grommunio-archive.key ./archive.key
   docker cp grommunio-gromox-archive-1:/var/lib/grommunio-archive/store ./archive-store
   docker cp grommunio-gromox-office-1:/var/lib/grommunio-files/config/config.php ./files-config.php
   docker cp grommunio-gromox-office-1:/var/lib/grommunio-files/data ./files-data
   docker cp grommunio-gromox-core-1:/var/lib/grommunio-chat ./chat-data
   ```
   The old gromox-core container also held the LDAP settings of the admin API
   (`/etc/grommunio-admin-api`), an uploaded license
   (`/etc/grommunio-admin-common/license`), the chat configuration
   (`/etc/grommunio-chat/config.json`) and the mail queue: copy the first
   three as well if you use them (same paths in the new `gromox-core`), and
   let the queue drain (`docker exec grommunio-gromox-core-1 mailq`) before
   you remove the container.
   After the upgrade copy them into the new containers (`/.` copies the
   content of a directory into the existing one). `docker cp` creates the
   files as root: give the Files data and the archive store back to their
   accounts.
   ```bash
   docker cp ./archive.key gromox-archive:/var/lib/grommunio-archive/grommunio-archive.key
   docker cp ./archive-store/. gromox-archive:/var/lib/grommunio-archive/store
   docker cp ./files-config.php gromox-office:/var/lib/grommunio-files/config/config.php
   docker cp ./files-data/. gromox-office:/var/lib/grommunio-files/data
   docker cp ./chat-data/. gromox-core:/var/lib/grommunio-chat
   docker exec gromox-office chown -R grofiles:grofiles /var/lib/grommunio-files/config/config.php /var/lib/grommunio-files/data
   docker compose restart gromox-core gromox-archive gromox-office
   docker exec gromox-archive chown -R groarchive:groarchive /var/lib/grommunio-archive/store
   ```
   gromox-archive refuses to start with a new key while the archive database
   already references mails (set `ARCHIVE_NEW_KEY=true` to start a new store);
   gromox-office refuses to re-install Files over a populated database without
   its `config.php` and logs a warning. Mailboxes, databases, certificates and
   the Let's Encrypt state were already on volumes and are picked up unchanged.
3. The built-in archive accounts `admin@local`/`auditor@local` get
   `ARCHIVE_ADMIN_PASS`/`ARCHIVE_AUDIT_PASS` (default `ADMIN_PASS`) on every
   start; webmail search indexes created by earlier versions are made readable
   for grommunio-web automatically.

### Resetting everything

```bash
docker compose down -v    # Removes containers AND volumes (all data lost!)
docker compose up -d      # Fresh start
```

## Troubleshooting

### Container won't start

```bash
docker compose logs gromox-core
docker compose ps          # are the databases healthy?
```

The entrypoint aborts (and Docker restarts the container) when the database
is unreachable or a required variable (`FQDN`, `DOMAIN`, passwords) is missing.

### Service in FATAL state

```bash
docker exec gromox-core cat /var/log/supervisor-<service-name>-err.log
```

### Files or Archive show a 502

The gromox-core nginx proxies `/files`, `/office` and `/archive` to the other containers; check that they are healthy (`docker compose ps`) and that `ENABLE_FILES`/`ENABLE_OFFICE`/`ENABLE_ARCHIVE` match in all containers (they share the same env files).

### Chat not starting

Chat only starts if `ENABLE_CHAT=true` and `CHAT_CONFIG` points to an existing config file:

```bash
docker exec gromox-core ls -la /etc/grommunio-chat/config.json
docker exec gromox-core supervisorctl status grommunio-chat
```

### Fetchmail

The admin UI offers fetchmail settings, but fetchmail is not installed in the container image; the settings have no effect.

### Checking port bindings

```bash
docker exec gromox-core ss -tlnp
```

All ports should be above 1024, except `127.0.0.1:24` (gromox-delivery-queue, local delivery). Expected nginx ports: 8081, 8443 (web), 8080 (admin HTTP, internal), 9443 (admin HTTPS).

Postfix trusts (`mynetworks`) only loopback and the compose network, excluding the network gateways through which Docker proxies connections from the host; everything else must authenticate to relay.

## Project Structure

```
.
├── docker-compose.yml              # Service orchestration
├── docker-compose.registry.yml     # Published images instead of local builds
├── docker-compose.override.yml     # Your compose changes (git-ignored)
├── .env                            # Your compose settings (git-ignored)
├── var.env                         # Default environment (tracked)
├── var.local.env                   # Your overrides (git-ignored)
├── README.md                       # This file
├── common/                         # Shared by the three images: helpers, SSL setup, health check, certificate watch
├── gromox-core/
│   ├── Dockerfile                  # Core container image
│   ├── README.md                   # Services, ports and startup of the core container
│   ├── sysusers.conf               # Numeric IDs of the system accounts
│   ├── docker-entrypoint.sh        # Startup: runtime dirs → DB wait → init → configure → supervisord
│   ├── entrypoint.sh               # One-time initialisation (certificate, admin password, chat)
│   ├── configure.sh                # Idempotent configuration applied on every start
│   ├── supervisord.conf            # Supervisord main config
│   ├── supervisor.d/               # Per-service configs
│   ├── scripts/db.sh               # Core database initialisation
│   └── config/                     # Config templates
├── gromox-archive/
│   ├── Dockerfile
│   ├── sysusers.conf
│   ├── docker-entrypoint.sh
│   ├── configure.sh                # Every start: piler, sphinx, nginx configuration
│   ├── entrypoint.sh               # Initialisation: schema, encryption key, initial index
│   ├── schema-upgrade.sh           # Schema changes of a newer archive package (see Updating)
│   ├── supervisord.conf
│   ├── supervisor.d/
│   └── config/
├── gromox-office/
│   ├── Dockerfile
│   ├── sysusers.conf
│   ├── docker-entrypoint.sh
│   ├── configure.sh                # Every start: Files settings (occ), Office default.json, nginx
│   ├── entrypoint.sh               # Initialisation: Files install, Office schema, fonts
│   ├── supervisord.conf
│   ├── supervisor.d/
│   └── config/
├── mariadb/                        # MariaDB image of the registry (Dockerfile)
├── tools/                          # publish-images.sh, publish-chart.sh (see docs/REGISTRY.md)
├── charts/grommunio/               # Helm chart (see its README.md)
├── docs/                           # REGISTRY.md (registry, tags), kubernetes.md
└── tests/                          # End-to-end test (e2e.py)
```

## Startup Sequence

Each container follows this startup sequence:

1. **docker-entrypoint.sh** applies environment defaults, creates the runtime directories under `/run` (the packages' `tmpfiles.d` entries, since there is no systemd) and waits for its database(s)
2. **gromox-core** waits for its database and runs `db.sh` and `entrypoint.sh` once (guarded by marker files on the `gromox_config` volume); **archive/office** wait for the shared certificate written by gromox-core and run their `entrypoint.sh`, which checks the persistent state itself
3. **configure.sh** (re)generates all configuration derived from the environment: nginx listeners and location blocks, postfix, gromox `*.cfg`, admin-api/admin-web configuration, PHP, cron jobs
4. **supervisord** starts as PID 1 and manages all long-running services

## Maintainer

- [Grommunio Team](https://github.com/grommunio)
- [Open Circle](https://github.com/open-circle-ltd)
