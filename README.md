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

Two further services are optional and exist only with the Compose profile
`keycloak`: `gromox-keycloak`, a Keycloak server for single sign-on to
grommunio Web, and its database `keycloak-db` (see
[Single sign-on with the bundled Keycloak](#single-sign-on-with-the-bundled-keycloak)).
Neither of them publishes a port:

```
  Browser ──► 443 ──► gromox-core ──────► gromox-keycloak ──────► keycloak-db
                      nginx: /auth/       :9080 (HTTP)            (network keycloak-db)
                                               │
                                               └──► gromox-db (read-only account)
```

* The browser reaches Keycloak only through the web server of gromox-core,
  below `https://<FQDN>/auth/`. The web server passes on what a sign-in
  needs and nothing else: the administration console, for example, answers
  404 there.
* gromox-core reaches `gromox-keycloak` on the Docker network (`grommunio`)
  to read the signing key of Keycloak. grommunio Web uses the public address
  `https://<FQDN>/auth/`, also from inside the container.
* `gromox-keycloak` keeps its state in `keycloak-db`. The two share a network
  of their own (`keycloak-db`) that no other container is on and that has no
  connection to the outside. Users and passwords stay in grommunio:
  `gromox-keycloak` reads them from `gromox-db` with a read-only account.

## Requirements

- Docker Engine with Docker Compose v2.24 or newer (`docker compose version`)
- at least 4 GB RAM for gromox-core (8 GB with Office)
- about 1 GB more RAM with the bundled Keycloak (optional, see
  [Single sign-on with the bundled Keycloak](#single-sign-on-with-the-bundled-keycloak))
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

The bundled Keycloak has a sixth MariaDB service, `keycloak-db`, which exists
only with the profile `keycloak`. Its passwords are set in the same way, see
[Switching the sign-in on](#switching-the-sign-in-on).

Keep your settings in these untracked files (`var.local.env`,
`docker-compose.override.yml`, `.env`) and leave `docker-compose.yml` and
`var.env` as they are: `git pull` aborts when a tracked file that it would
update has local changes.

### 2. Start services

Docker Compose builds the three images on the first start (and the image of
the bundled Keycloak while the profile `keycloak` is active). To run the images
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

`supervisorctl status` also lists the program `keycloak-watch`. It runs only
with `ENABLE_KEYCLOAK=true` or `bundled` (see
[Single sign-on with the bundled Keycloak](#single-sign-on-with-the-bundled-keycloak))
and is shown as `STOPPED` otherwise. The health check of the container does
not count it in either case: the mail system does not depend on it.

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

### gromox-keycloak

Optional, only with the Compose profile `keycloak`: the Keycloak server
behind single sign-on for grommunio Web, with the grommunio user federation
and the grommunio login theme. The container runs Keycloak as its only
service, without supervisord. Its file system is read-only; everything
Keycloak stores is in the database service `keycloak-db`. Users and passwords
stay in grommunio.

See [gromox-keycloak/README.md](gromox-keycloak/README.md) for the image
(start, variables, realm setup, health check) and
[Single sign-on with the bundled Keycloak](#single-sign-on-with-the-bundled-keycloak)
for how to use it.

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

Single sign-on for grommunio Web through Keycloak. `ENABLE_KEYCLOAK` selects
the server: `bundled` is the Keycloak container of this project (see
[Single sign-on with the bundled Keycloak](#single-sign-on-with-the-bundled-keycloak)),
`true` is a Keycloak server that you operate elsewhere (see
[Single sign-on with a Keycloak server operated elsewhere](#single-sign-on-with-a-keycloak-server-operated-elsewhere)).
In both cases only the browser sign-in to grommunio Web changes; mail clients
keep the mailbox password.

| Variable | Description | Default |
|----------|-------------|---------|
| `ENABLE_KEYCLOAK` | `false`: grommunio Web uses its password login. `true`: sign-in through a Keycloak server operated elsewhere. `bundled`: sign-in through the Keycloak container of this project, which needs the Compose profile `keycloak` | `false` |
| `KEYCLOAK_URL` | With `true`: URL of the Keycloak server below which `/realms/<realm>` is served, e.g. `https://sso.example.com/`. With `bundled`: the public address of Keycloak, `https://<name>/auth/` without a port; leave it empty | `true`: none, must be set. `bundled`: `https://<FQDN>/auth/` |
| `KEYCLOAK_REALM` | Realm of the mail system | `true`: none, must be set. `bundled`: `grommunio` |
| `KEYCLOAK_CLIENT_ID` | Client of grommunio Web in that realm | `true`: none, must be set. `bundled`: `grommunio` |
| `KEYCLOAK_CLIENT_SECRET` | **Secret.** Secret of that client. With `bundled`: at least 32 characters, none of them a plus sign or a percent sign, for example from `openssl rand -hex 32`; gromox-core and the Keycloak container refuse another value with an `ERROR` line. With `true`: the secret that your server has for the client; leave it empty only for a public client, which has no secret | none. `bundled`: must be set. `true`: must be set unless the client is a public client |

Only with `ENABLE_KEYCLOAK=bundled`:

| Variable | Description | Default |
|----------|-------------|---------|
| `KEYCLOAK_HOST` | Name under which gromox-core reaches the Keycloak container on the Docker network | `gromox-keycloak` |
| `KEYCLOAK_LDAP_USERS` | `allow` activates the sign-in although mailboxes authenticate against LDAP; their users can then not sign in to grommunio Web (see [Mailboxes that authenticate against LDAP](#mailboxes-that-authenticate-against-ldap)) | (empty) |
| `KEYCLOAK_ADMIN_CONSOLE` | `true` serves the Keycloak administration console on the admin port (`https://<FQDN>:8443/auth/`) and keeps an administrator for it (see [Keycloak administration console](#keycloak-administration-console)) | `false` |
| `KEYCLOAK_ADMIN_USER` | Name of that administrator | `admin` |
| `KEYCLOAK_ADMIN_PASS` | **Secret.** Password of that administrator: at least 16 characters and none of the default values of `var.env` | none, must be set with `KEYCLOAK_ADMIN_CONSOLE=true` |
| `KEYCLOAK_HEAP` | Memory options of Java for Keycloak, for example `-Xms128m -Xmx1g` | (empty: the default of Keycloak, `-Xms64m -Xmx512m`) |
| `KEYCLOAK_MYSQL_HOST` | Host of Keycloak's own database | `keycloak-db` |
| `KEYCLOAK_MYSQL_USER` | User of that database | `grokeycloak` |
| `KEYCLOAK_MYSQL_PASS` | **Secret.** Password of that user | a default in `var.env`: change it |
| `KEYCLOAK_MYSQL_DB` | Name of that database. It must not be the gromox database (`MYSQL_DB` on the server of `MYSQL_HOST`): the Keycloak container does not start with it | `grokeycloak` |
| `KEYCLOAK_GROMOX_MYSQL_USER` | Read-only account with which Keycloak reads the users from the gromox database. gromox-core creates it at every start, sets its password to `KEYCLOAK_GROMOX_MYSQL_PASS` and lets it read the eight tables that a sign-in needs. The account must be one that nothing but the bundled Keycloak uses. gromox-core refuses `root`, the accounts of the database server itself, the account of gromox (`MYSQL_USER`) and the account of another service on the same database server with an `ERROR` line that names `KEYCLOAK_GROMOX_MYSQL_USER`; it then sends nothing to the database | `grokeycloak_ro` |
| `KEYCLOAK_GROMOX_MYSQL_PASS` | **Secret.** Password of that account | a default in `var.env`: change it |

`MYSQL_ROOT_PASS` (see Advanced) is needed with `bundled` as well: gromox-core
creates the read-only account with it. `KEYCLOAK_MYSQL_PASS` has a second
side, the service `keycloak-db` in `docker-compose.yml`; how to change both is
described under [Switching the sign-in on](#switching-the-sign-in-on). The
rules for the realm name and the client name are in
[gromox-keycloak/README.md](gromox-keycloak/README.md).

#### Advanced

| Variable | Description | Default |
|----------|-------------|---------|
| `INDEX_SCHEDULE` | cron schedule for the webmail full-text search index (`grommunio-index`), empty disables | `*/15 * * * *` |
| `CLEAR_DBS` | `true` to drop and recreate a populated core database when the database initialisation runs (first start with an empty `gromox_config` volume). **Destroys all mail metadata** | `false` |
| `MYSQL_ROOT_PASS` | MySQL root password of `gromox-db` (required if `CLEAR_DBS=true`, and with `ENABLE_KEYCLOAK=bundled`, where gromox-core creates the read-only database account of Keycloak with it) | |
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

The Keycloak container (profile `keycloak`) listens on **9080** (HTTP) and **9000** (health and metrics) on the Docker network only. Do not publish them: port 9080 answers plain HTTP and trusts the forwarding headers of every peer. Browsers reach the sign-in pages of Keycloak through port 443 (`https://<FQDN>/auth/`) and its administration console, when it is switched on, through port 8443.

## Volumes

| Volume | Mount Point | Purpose |
|--------|-------------|---------|
| `cert_data` | `/etc/grommunio-common/ssl` | TLS certificate and key (shared across containers) |
| `gromox_config` | `/etc/gromox` | Gromox service configuration, X500 id, init markers, state of the sign-in through Keycloak (signing key, activation marker) |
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
| `keycloak_mysql_data` | MariaDB data | Database of the bundled Keycloak (only with the profile `keycloak`): the realm with its signing key, sessions, and what users stored in Keycloak (second factors) |

Everything that is not on a volume is regenerated from the environment on every container start, so containers can be recreated (image update, `docker compose up` after a configuration change) without losing anything.

## Operations

### Viewing service status

```bash
docker compose ps                                    # healthy = all services running
docker exec gromox-core supervisorctl status
docker exec gromox-archive supervisorctl status
docker exec gromox-office supervisorctl status
```

The Keycloak container (profile `keycloak`) has no supervisord. Its health
check is `docker exec gromox-keycloak /home/healthcheck.sh`; a failed check
prints one line that names it.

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

The Keycloak container writes everything to its container log:
`docker compose logs gromox-keycloak`. What gromox-core logs about the sign-in
through Keycloak (lines with `configure:` and `keycloak-watch:`) is in the
container log of gromox-core.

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

Three changes to know about before an update from an earlier version:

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
  `ENABLE_KEYCLOAK=true` needs a Keycloak server that you run. A Keycloak
  server of this project is available as a container of its own
  (`ENABLE_KEYCLOAK=bundled`, see
  [Single sign-on with the bundled Keycloak](#single-sign-on-with-the-bundled-keycloak));
  only with it gromox-core serves `/auth/` again, and there only what a
  sign-in needs.
* An installation with `ENABLE_KEYCLOAK=true` needs no change for the
  update: the first start of the new gromox-core takes it over as it is, and
  grommunio Web keeps signing in through Keycloak. That includes a client
  without a secret (a public client, `KEYCLOAK_CLIENT_SECRET` empty).

  What gromox-core does differently from then on: a program of its own,
  `keycloak-watch`, asks the Keycloak server for its signing key once a
  minute, so a new key no longer needs a restart of gromox-core; the key is
  read from the realm document
  (`<KEYCLOAK_URL>realms/<realm>`), and `KEYCLOAK_URL` works with and without
  a slash at its end; once an hour the program asks the server whether it
  still accepts the client of grommunio Web, and logs a `WARNING:` line when
  it does not; a missing `KEYCLOAK_URL`, `KEYCLOAK_REALM` or
  `KEYCLOAK_CLIENT_ID` and a malformed value are logged as an `ERROR:` line;
  and an installation that never signed in through Keycloak keeps the
  password login of grommunio Web until the server answers and accepts the
  client, instead of offering a sign-in that cannot succeed.
  See
  [Single sign-on with a Keycloak server operated elsewhere](#single-sign-on-with-a-keycloak-server-operated-elsewhere).
  With `ENABLE_KEYCLOAK=false` nothing changes.

With the bundled Keycloak (profile `keycloak`) the steps below include its two
containers as long as `COMPOSE_PROFILES=keycloak` is in `.env`. The backup and
the loop of step 1, the check of step 4 and the clean-up of step 5 need an
addition for it, and going back to an image from before this feature needs
one step first: read
[Updating with the bundled Keycloak](#updating-with-the-bundled-keycloak)
before you begin.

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
| Sign-in through Keycloak (`gromox_config`) | kept: where the sign-in was activated, grommunio Web signs in through Keycloak from the first start of the new container on and does not show its password form in between |
| Keycloak (`keycloak-db`, only with the profile `keycloak`) | Keycloak updates the schema of its database itself when the image brings a newer Keycloak, before it answers. The realm setup then puts the settings of the image in place again and logs every change (`realm-setup: CHANGED:`). See [Updating with the bundled Keycloak](#updating-with-the-bundled-keycloak) |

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
* An image from before the bundled Keycloak does not know
  `ENABLE_KEYCLOAK=bundled`. With such a gromox-core, grommunio Web shows its
  password form again, and files of the sign-in stay on the volume
  `gromox_config`. Switch the sign-in off with the current image before you
  go back, see [Going back to an older image](#going-back-to-an-older-image).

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
The built-in CA issues a certificate for a host name of any valid length (up to 253 characters). A common name in a certificate holds at most 64 characters: for an `FQDN` longer than 39 characters the name of the CA carries its first 39 characters, for one longer than 64 the common name of the server certificate its first 64. The subject alternative name, which is what clients compare, always carries the whole `FQDN`. A new certificate and its key take their place only when they are complete. When a certificate cannot be issued, gromox-core logs a line that begins with `ERROR: the built-in CA could not issue a certificate for <FQDN>:`; it says what failed, and normally that the files in `/etc/grommunio-common/ssl` are as they were. The CA itself is valid for ten years and is not renewed: to go on with the built-in CA after that time, start over with a new CA as described below.

The files `server-bundle.pem.keep` and `server.key.keep` that can appear in `/etc/grommunio-common/ssl` belong to gromox-core. With `ENABLE_KEYCLOAK=bundled` it keeps the certificate and the key that are in place under these names while it issues a certificate for a changed `FQDN`, and puts them back when that fails or when the start was ended half-way. Do not remove them.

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

> **With the bundled Keycloak** (profile `keycloak`): the two blocks of this
> section leave out the Keycloak database. Use the blocks under
> [Backing up and restoring Keycloak](#backing-up-and-restoring-keycloak)
> instead. They are the same blocks with the Keycloak container and its
> database added, and everything this section says applies to them as well.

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
directory). For such a restore, put these files there, start the
installation once (`docker compose up -d`) and wait until the database
containers are healthy: the block loads the dumps into running database
containers. The block reads the directory `backup`. To restore a backup whose
directory you renamed, rename the current `backup` directory, if there is
one, and give the directory of that backup the name `backup` again. With the
bundled Keycloak, use the restore block under
[Backing up and restoring Keycloak](#backing-up-and-restoring-keycloak)
instead of the one below.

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

With the bundled Keycloak, the first command includes the two Keycloak
containers and the volume of the Keycloak database only while the profile is
active (`COMPOSE_PROFILES=keycloak` in `.env`). Without the profile, Docker
Compose leaves the two containers running, and their volume is not among the
volumes that the command removes. To name the profile for this one command,
run `docker compose --profile keycloak down -v`. To start over with Keycloak
alone and keep the mail data, see [Resetting Keycloak](#resetting-keycloak).

## Single sign-on with the bundled Keycloak

With `ENABLE_KEYCLOAK=bundled`, users sign in to grommunio Web through a
Keycloak server that runs as a container of this deployment
(`gromox-keycloak`, with its own database `keycloak-db`). The container sets
up its realm itself, and nothing has to be created in Keycloak: users and
passwords stay in grommunio. Keycloak reads the users from the gromox
database and has every password verified against it. The feature is off by
default (`ENABLE_KEYCLOAK=false`), and an installation that does not switch
it on is not changed by it.

Single sign-on changes the browser sign-in of grommunio Web. Mail clients are
not affected: IMAP, POP3, SMTP, ActiveSync, Outlook (MAPI/HTTP, EWS) and
CalDAV/CardDAV keep accepting the mailbox password. A second factor
configured in Keycloak therefore protects the browser sign-in only. The admin
UI, grommunio Chat, Files and the archive keep their own sign-in as well.

Know this before you switch it on:

* From the moment the sign-in is activated, grommunio Web accepts no password
  of its own any more, also while Keycloak is down. The way back is
  `ENABLE_KEYCLOAK=false`, see
  [Switching the sign-in off](#switching-the-sign-in-off).
* The two containers need about 1 GB of RAM.
* A user whose mailbox authenticates against LDAP cannot sign in through the
  bundled Keycloak, see
  [Mailboxes that authenticate against LDAP](#mailboxes-that-authenticate-against-ldap).
* gromox-core itself must reach `https://<FQDN>/` under that name and trust
  its certificate, see [Limits](#limits). With the certificate of the
  built-in CA (`SSL_INSTALL_TYPE=0`) it does.
* The bundled Keycloak exists for Docker Compose only. The Helm chart does
  not contain it.

### Switching the sign-in on

The installation runs, with images that know the feature: update first if
yours are older (see [Updating](#updating)). Run the commands in the
directory of `docker-compose.yml`.

1. **Switch the profile on.** Add this line to `.env` (create the file if
   there is none):

   ```
   COMPOSE_PROFILES=keycloak
   ```

   The profile adds the services `keycloak-db` and `gromox-keycloak`, the
   network `keycloak-db` and the volume `keycloak_mysql_data`. Keep the line
   for as long as you use the bundled Keycloak: Docker Compose includes the
   two services in its commands only with it, see
   [Docker Compose commands and the profile](#docker-compose-commands-and-the-profile).

2. **Set the variables** in `var.local.env`:

   ```
   ENABLE_KEYCLOAK=bundled
   KEYCLOAK_CLIENT_SECRET=<at least 32 characters>
   KEYCLOAK_MYSQL_PASS=<password of the Keycloak database>
   KEYCLOAK_GROMOX_MYSQL_PASS=<password of the read-only account>
   ```

   `KEYCLOAK_CLIENT_SECRET` has no default and must be set: at least 32
   characters, none of them a plus sign or a percent sign;
   `openssl rand -hex 32` prints a suitable value. gromox-core and Keycloak
   both read it from here, you enter it nowhere else. Both refuse a value
   that breaks one of these rules, with a line such as
   `ERROR: KEYCLOAK_CLIENT_SECRET must not contain a plus sign or a percent sign: Keycloak does not take them as written from grommunio Web (for example: openssl rand -hex 32)`:
   the Keycloak container then does not start, and gromox-core does not
   activate the sign-in. The two passwords have
   defaults in `var.env`. Set your own: while one of them still has its
   default, gromox-core logs a line such as
   `WARNING: KEYCLOAK_MYSQL_PASS still has the default value from var.env - change it in var.local.env before exposing this host`
   at every start.

   Leave `KEYCLOAK_URL`, `KEYCLOAK_REALM` and `KEYCLOAK_CLIENT_ID` empty. With
   `bundled` they then stand for `https://<FQDN>/auth/`, the realm `grommunio`
   and the client `grommunio`. All variables are listed under
   [Keycloak SSO (optional)](#keycloak-sso-optional).

   `KEYCLOAK_MYSQL_PASS` is the password of Keycloak's own database and has
   to be set on the side of MariaDB as well, like the passwords of the other
   database services (see [Configure](#1-configure)). Add the service
   `keycloak-db` below `services:` in `docker-compose.override.yml`; if the
   file holds only the line `services: {}`, replace that line by this block:

   ```yaml
   services:
     keycloak-db:
       environment:
         MARIADB_ROOT_PASSWORD: <root password of the Keycloak database>
         MARIADB_PASSWORD: <password of the Keycloak database>     # KEYCLOAK_MYSQL_PASS
   ```

   Do this before the first start with the profile: MariaDB applies the
   values only when it initialises an empty data volume.
   `KEYCLOAK_GROMOX_MYSQL_PASS` has no second side: gromox-core creates the
   read-only account on `gromox-db` at every start and gives it this
   password. It does so as database root, with `MYSQL_ROOT_PASS`: if you
   changed the root password of `gromox-db` in `docker-compose.override.yml`,
   `MYSQL_ROOT_PASS` in `var.local.env` must have the same value.

   In `var.local.env` and in `docker-compose.override.yml`, write a literal
   `$` in a value as `$$`: Docker Compose can take a single `$` as the
   beginning of a variable and then changes the value.

   If the installation signed in through a Keycloak server operated elsewhere
   until now (`ENABLE_KEYCLOAK=true`), `KEYCLOAK_URL`, `KEYCLOAK_REALM` and
   `KEYCLOAK_CLIENT_ID` still hold the values of that server. Remove them from
   `var.local.env`, and set a `KEYCLOAK_CLIENT_SECRET` of its own for the
   bundled Keycloak: with the values of the other server the sign-in does not
   work. gromox-core says so in its log: with `ERROR:` lines about a value
   that the bundled Keycloak cannot have (its address is always
   `https://<name>/auth/`), or, where the values pass, with a line that the
   key list of the realm under the public address does not name the signing
   key (see [Troubleshooting the sign-in](#troubleshooting-the-sign-in)).
   Nothing is taken over from that server. The sign-in stays activated
   during the change: grommunio Web does not go back to its password form,
   and nobody can sign in to it until the bundled Keycloak answers. Users then
   sign in with the e-mail address and the mailbox password.

3. **Start.** The command creates the two new containers and recreates the
   application containers, as after every change of `var.local.env`:

   ```bash
   docker compose up -d
   ```

   With locally built images Docker Compose builds the image of
   `gromox-keycloak` first. With the images from the registry it pulls
   `gromox-keycloak` with the tag in `GROMMUNIO_TAG`; the tag `2026.11` does
   not exist for this image, see [docs/REGISTRY.md](docs/REGISTRY.md).

4. **Wait until the sign-in is activated.** gromox-core says so in its log:

   ```bash
   docker compose logs gromox-core | grep "Keycloak sign-in"
   ```

   The sign-in is activated when this line appears (`<fingerprint>` stands
   for 16 hexadecimal digits):

   ```
   keycloak-watch: Keycloak sign-in activated: grommunio Web signs in through https://<FQDN>/auth/ (realm grommunio, signing key <fingerprint>) and accepts no password from now on. The way back is ENABLE_KEYCLOAK=false and a restart of gromox-core.
   ```

   Until then a line
   `Keycloak sign-in: not active yet: <cause>; grommunio Web uses password login`
   names what is still missing, see
   [Until the sign-in is activated](#until-the-sign-in-is-activated).

5. **Check.** `docker compose ps` lists `gromox-keycloak` and `keycloak-db`
   as `healthy`. Open `https://<FQDN>/web/` in a browser: it shows the login
   page of Keycloak. Sign in with the e-mail address and the mailbox password
   of a mail user.

### Until the sign-in is activated

gromox-core does not wait for Keycloak. It starts as it always does, and
grommunio Web keeps its password form and accepts passwords until the
sign-in is activated. The program `keycloak-watch` in gromox-core looks at
Keycloak every 15 seconds and activates the sign-in as soon as all of this
holds:

1. No mailbox authenticates against LDAP, or `KEYCLOAK_LDAP_USERS=allow` is
   set.
2. The read-only account with which Keycloak reads the users is in place in
   the gromox database. gromox-core creates and checks the account when it
   starts, and at no other time.
3. Keycloak answers on the Docker network with its realm and the signing key
   of the realm.
4. The public address `https://<FQDN>/auth/` answers from inside gromox-core,
   with a certificate that the container trusts, and it is this Keycloak
   that answers there: the discovery document of the realm under that
   address names `https://<FQDN>/auth/realms/<realm>` as the issuer, and
   the key list of the realm names the signing key of point 3.
5. Keycloak accepts the client and the secret of grommunio Web.

gromox-core looks at them in this order, and a look ends at the first that
does not hold. While one of them does not hold, gromox-core stays healthy
and logs the cause: once, again when the cause changes and after an hour,
not at every look. A first start typically logs these lines, in this order:

```
configure: Keycloak sign-in: not active yet: Could not fetch bearer public key from http://gromox-keycloak:9080/auth/realms/grommunio: (7) Failed to connect to gromox-keycloak:9080 ...; grommunio Web uses password login
keycloak-watch: Keycloak sign-in: not active yet: Keycloak answers at http://gromox-keycloak:9080/auth/realms/grommunio; its public address https://<FQDN>/auth/ and the client of grommunio Web are checked with the next look; grommunio Web uses password login
keycloak-watch: Keycloak sign-in activated: grommunio Web signs in through https://<FQDN>/auth/ (realm grommunio, signing key <fingerprint>) and accepts no password from now on. The way back is ENABLE_KEYCLOAK=false and a restart of gromox-core.
```

The first line is the normal state while the Keycloak container is still
starting (`...` stands for the rest of the message, which names the reason
of the failed connection). How long the activation takes depends on what
has to start: with a new, empty Keycloak database, allow more than a minute
after `docker compose up -d`. There is no fixed time. The other causes and
what to do about them are listed under
[Troubleshooting the sign-in](#troubleshooting-the-sign-in).

The activation is remembered on the volume `gromox_config`
(`/etc/gromox/keycloak.active`) and outlasts restarts, new containers and
image updates. From then on:

* gromox-core logs
  `Keycloak sign-in: active (server https://<FQDN>/auth/, realm grommunio)`
  at every start. Another line in its place means that something is in the
  way, see [The line of a start](#the-line-of-a-start).
* grommunio Web sends every browser without a session to Keycloak and
  accepts no password. A browser that had signed in with a password before
  the activation stays signed in until its session ends.
* `keycloak-watch` looks at Keycloak once a minute, and every 15 seconds
  while Keycloak does not answer or presents a signing key that gromox-core
  has not taken over. Every look reads the signing key of the realm. The
  client of grommunio Web is asked for after a start of gromox-core, after
  an outage of Keycloak and after a new key; the public address is looked
  at after a start, right after an outage and once an hour.
* When both containers start together, gromox-core is up before Keycloak. It
  then logs, once each and without `ERROR`,
  `the sign-in is waiting for Keycloak at http://gromox-keycloak:9080/auth/realms/grommunio, which does not answer yet; nobody can sign in to grommunio Web until it does.`
  with the cause in brackets, and
  `Keycloak answers at http://gromox-keycloak:9080/auth/realms/grommunio`
  when Keycloak is there. Only when Keycloak has not answered 180 seconds
  after the start of gromox-core is the line an `ERROR`, see
  [Troubleshooting the sign-in](#troubleshooting-the-sign-in).

### Signing in

After the activation `https://<FQDN>/web/` leads to the login page of
Keycloak (an address below `https://<FQDN>/auth/realms/grommunio/`). Users
sign in there with the e-mail address of their mailbox and the mailbox
password, the same password as before. An alias or an alternative name of
the mailbox is not accepted as user name. Keycloak refuses a wrong password
("Invalid username or password.") and locks an account for a short time
after repeated failures. Signing out of grommunio Web also ends the session
in Keycloak.

Keycloak offers no registration, no password reset and no account page:
users, passwords and names are managed in grommunio as before, and there is
nothing to set up per user in Keycloak.

A session of Keycloak ends after 30 minutes without activity and after 10
hours at the latest (the defaults of Keycloak). The user then signs in again.
An open grommunio Web counts as activity: it renews its sign-in with
Keycloak about every five minutes.

Nothing changes for mail clients. IMAP, POP3, SMTP, ActiveSync, Outlook
(MAPI/HTTP, EWS) and CalDAV/CardDAV keep asking for the mailbox password and
offer no sign-in with a token; single sign-on for Outlook is not switched on.
The admin UI (`https://<FQDN>:8443/`), grommunio Chat, Files and the archive
keep their own sign-in.

### Docker Compose commands and the profile

`keycloak-db` and `gromox-keycloak` belong to the Compose profile `keycloak`.
With `COMPOSE_PROFILES=keycloak` in `.env`, Docker Compose treats them like
the other services, and the commands of this README apply to them as they
stand. Without the line (it was removed, or a command is run in a directory
without that `.env`) Docker Compose leaves the two services out of every
command that does not name them:

| Command | With the profile | Without the profile |
|---------|------------------|---------------------|
| `docker compose up -d` | creates and starts the two Keycloak containers with the others | leaves the two Keycloak containers as they are: it does not create them and does not start stopped ones. Where the sign-in is activated, nobody can sign in to grommunio Web while Keycloak does not run |
| `docker compose pull`, `docker compose build` | include the image of `gromox-keycloak` | leave it out: gromox-core gets the new image, `gromox-keycloak` keeps the old one |
| `docker compose stop`, `docker compose start` | include the two containers | leave them as they are |
| `docker compose down` | removes the two containers and the network `keycloak-db` with the others; the volumes stay | removes the other containers and leaves the two Keycloak containers running |
| `docker compose ps` | lists the two containers | still lists them while they exist |

A command that names a service acts on it with and without the profile, for
example `docker compose stop gromox-keycloak keycloak-db` or
`docker compose logs gromox-keycloak`. To switch the profile on for one
command, write it as an option: `docker compose --profile keycloak <command>`.

Two things to know about the Keycloak container:

* Stopping it can take up to 180 seconds (`stop_grace_period`) during its
  first start, while Keycloak creates its database schema. Do not kill it
  then. A running Keycloak stops within seconds.
* Do not publish a port of it, see [Security](#security).

### Keycloak administration console

The administration console of Keycloak is off by default, and the sign-in
needs none of it. Switch it on to look at sessions, to sign a user out or to
require a second factor for the browser sign-in:

1. Restrict access to the admin port first. Docker Compose publishes port
   8443 on all interfaces of the host, and with the console that port is a
   login for every mailbox (see [Security](#security)). One way is to
   publish the port on one address of the host only: replace the `ports`
   list of gromox-core in `docker-compose.override.yml`
   (`ports: !override`, see [Updating](#updating)) by a list of all ports
   that you publish, with `"127.0.0.1:8443:9443"`, or another address of the
   host, in place of `"8443:9443"`.
2. Set in `var.local.env`:

   ```
   KEYCLOAK_ADMIN_CONSOLE=true
   KEYCLOAK_ADMIN_PASS=<at least 16 characters>
   ```

   `KEYCLOAK_ADMIN_PASS` has no default and must not be one of the default
   values of `var.env`; write a literal `$` in it as `$$`. The administrator
   is named `admin`, or as `KEYCLOAK_ADMIN_USER` says.
3. Run `docker compose up -d`. gromox-core and `gromox-keycloak` both need
   the setting and are recreated.

The console is then at `https://<FQDN>:8443/auth/`, on the admin port only:
port 443 answers 404 for it. Sign in with the administrator and the password
above. This account belongs to the realm `master` of Keycloak, not to the
realm of the mail users. If browsers reach the admin port under another
address than `https://<FQDN>:8443`, set `ADMIN_URL` to that address
(`https://<name>[:<port>]`): the console is then at `<ADMIN_URL>/auth/`.

* The password is written from `KEYCLOAK_ADMIN_PASS` at every start of the
  Keycloak container. Change it in `var.local.env`, not in the console.
* The realm settings that the container manages are put back at every start
  of the container; a change made to them in the console holds until then.
  [gromox-keycloak/README.md](gromox-keycloak/README.md) lists them ("What is
  enforced") and those that are yours to change ("What is set once").
* Do not create accounts, clients, identity providers, other user storage
  or protocol mappers in the realm of the mail users, see
  [Security](#security).
* Without a usable password gromox-core logs
  `ERROR: KEYCLOAK_ADMIN_CONSOLE=true needs KEYCLOAK_ADMIN_PASS (at least 16 characters); the Keycloak administration console stays off`
  (or a line that says what is wrong with the password). The console stays
  off; the sign-in to grommunio Web is not affected.
* With `KEYCLOAK_ADMIN_CONSOLE=false` and `docker compose up -d` the console
  is gone again, and the container disables the administrator that it had
  created.
* When no administrator can sign in any more,
  [gromox-keycloak/README.md](gromox-keycloak/README.md) ("Operations") has a
  command that creates a temporary one.

### Limits

* **No password login to grommunio Web after the activation**, also while
  Keycloak is down or its container is missing. There is no fallback to
  passwords. The way back is `ENABLE_KEYCLOAK=false`.
* **Only the browser sign-in of grommunio Web.** Mail clients and Outlook
  keep the mailbox password, and a second factor in Keycloak does not
  protect them.
* **The grommunio user database only.** The bundled Keycloak cannot verify
  passwords against LDAP, see
  [Mailboxes that authenticate against LDAP](#mailboxes-that-authenticate-against-ldap).
* **Sign-in with the primary address** of the mailbox, not with an alias or
  an alternative name.
* **The realm is managed by the container.** It is for the users of
  grommunio only: accounts made by hand, clients, identity providers and
  other user storage have no place in it (see [Security](#security)).
* **`https://<FQDN>/auth/` and nowhere else.** A `KEYCLOAK_URL` with another
  path, with a port or without `https` is refused.
* **The public name must work from inside gromox-core.** `FQDN` must resolve
  there and lead to the web server of the mail system, and the certificate
  must be one that the container trusts. A certificate of the built-in CA
  (`SSL_INSTALL_TYPE=0`) is trusted; if `FQDN` was changed after the first
  start, gromox-core issues a new certificate for the new name at its next
  start with `ENABLE_KEYCLOAK=bundled` (the CA stays the same). If that
  fails, the certificate and the key that were in place stay and mail is not
  affected; gromox-core logs why, and
  `ERROR: the certificate that was in place stays: grommunio Web cannot complete a sign-in through Keycloak until the certificate names <FQDN>`.
  An own certificate (`SSL_INSTALL_TYPE=3`)
  is never replaced: it has to name
  `FQDN`, and when it comes from a certificate authority of your own, the
  certificate of that authority has to be in the bundle (`SSL_BUNDLE`). A
  certificate of a public certificate authority, for example Let's Encrypt
  (`SSL_INSTALL_TYPE=2`), needs nothing further.
* **After a change of `FQDN`** run `docker compose up -d`, so that
  gromox-core and `gromox-keycloak` are both recreated. A Keycloak container
  that still knows the old name refuses every sign-in with
  "Invalid parameter: redirect_uri". gromox-core sees that when it looks at
  the public address (after its start, right after an outage of Keycloak
  and once an hour) and logs a `WARNING` that Keycloak was started for
  another public address, see
  [Keycloak refuses the sign-in](#keycloak-refuses-the-sign-in).
* **Sessions end** after 30 minutes without activity and after 10 hours at
  the latest; the user then signs in again.
* **Accounts of the Files plugin in grommunio Web** that use the grommunio
  credentials stop working while grommunio Web signs in through Keycloak.
* **The login pages have a request limit**: 5 requests per second and client
  address, 100 more at once, then HTTP 429. Behind a reverse proxy or NAT,
  all users share one client address.
* **After more than 30 minutes without a connection**, for example on a
  computer that slept, an open page of grommunio Web can stay at its notice
  "Connection problem" although the network is back. The user loads the
  page again, which leads to the login page of Keycloak.
* **A lost Keycloak database cannot be replaced silently**, see
  [A new signing key](#a-new-signing-key).
* **Docker Compose only.** The Helm chart does not contain the bundled
  Keycloak.

### Security

* Single sign-on changes the browser sign-in of grommunio Web. Mail clients
  are not affected: IMAP, POP3, SMTP, ActiveSync, Outlook (MAPI/HTTP, EWS)
  and CalDAV/CardDAV keep accepting the mailbox password. A second factor
  configured in Keycloak therefore protects the browser sign-in only.
* Whoever can administer the bundled Keycloak, or read or write its
  database, can sign in as any user. Treat `KEYCLOAK_ADMIN_PASS`, the
  Keycloak database and its backups like the administrator password of the
  mail system. The administration console is a login for every mailbox, and
  Docker Compose publishes the admin port (8443) on all interfaces: restrict
  it before you switch the console on.
* The realm is managed by the container and is for the users of grommunio
  only. Do not create accounts by hand in it, and do not add clients,
  identity providers, other user storage or protocol mappers. An account of
  the realm whose user name is the address, an alias or an alternative name
  of a mailbox opens that mailbox: whoever can create accounts in the realm
  can open mailboxes.
* A mailbox that is suspended in grommunio is closed at once: gromox refuses
  its password, also on the login page of Keycloak, and every token that
  names it, so a session of grommunio Web ends with its next request.
  Keycloak itself does not learn of the suspension and keeps its own session
  for the user until that session ends (30 minutes without activity, 10
  hours at most). A changed password does not end a session that Keycloak
  has either: a browser with such a session gets into grommunio Web without
  the new password until the session has ended. To end the sessions of a
  user, for example after a password reset because of a suspected
  compromise, sign the user out in the administration console. A browser
  that has grommunio Web open then loses the mailbox when grommunio Web next
  renews its sign-in, within about five minutes. What a user or an
  administrator stored in Keycloak (second factors) is not changed by
  anything done in grommunio.
* Passwords typed into the sign-in page, tokens and the client secret travel
  unencrypted between gromox-core and the Keycloak container, as database
  traffic does. The container network is part of the trusted base.
* The account with which Keycloak reads the gromox database
  (`KEYCLOAK_GROMOX_MYSQL_USER`) is given the right to read the eight tables
  that a sign-in needs, and nothing else. gromox-core takes no right away:
  an account of that name that existed before keeps what it had. When the
  account has more, the start of gromox-core logs
  `WARNING: the account <name> of Keycloak has more rights on the database server <MYSQL_HOST> than SELECT on its eight tables in database <MYSQL_DB>`
  with the numbers of these rights; a database administrator can take them
  away with `REVOKE`. The line counts rights for the whole server, on
  databases, on tables and on columns, not rights that come through a role.
* No port of the Keycloak container is published, and none must be: its port
  9080 answers plain HTTP and trusts the forwarding headers of every peer,
  and its port 9000 serves the health and metrics endpoints without
  authentication.
* The web server of gromox-core passes on four kinds of addresses to
  Keycloak: `/auth/realms/<realm>/protocol/openid-connect/`,
  `/auth/realms/<realm>/login-actions/`,
  `/auth/realms/<realm>/.well-known/openid-configuration` and
  `/auth/resources/`. Nothing else below `/auth/` reaches Keycloak on port
  443: the administration console, other realms, health and metrics answer
  404. So do the three addresses that end in a slash when they are asked
  for without it: the web server does not redirect to the address with the
  slash.
* The web server writes no query string of these addresses to its access
  log, and none of the addresses of the administration console on the admin
  port (`/auth` and everything below `/auth/`). The address to which
  Keycloak sends the browser back (`/web?...code=...`) is logged with the
  one-time code of that sign-in.

### Switching the sign-in off

1. Set `ENABLE_KEYCLOAK=false` in `var.local.env` and recreate the
   containers:

   ```bash
   docker compose up -d
   ```

   gromox-core logs `Keycloak sign-in: off`. grommunio Web shows its password
   form again and accepts the mailbox passwords, and the addresses below
   `/auth/` answer 404. gromox-core removes what the sign-in wrote, among it
   the stored signing key and the activation marker. A browser that was
   signed in through Keycloak gets the password form with its next request.
   gromox-core does not contact Keycloak for this step.

   Two of the files matter for the way back, and gromox-core says so at
   every start for as long as it cannot remove one of them (a directory in
   its place, a protected file):

   * `ERROR: Keycloak sign-in: off, but /etc/gromox/keycloak.json could not be removed. grommunio Web goes by that path: while it exists, grommunio Web accepts no password, and with the sign-in switched off gromox-core does not look after a sign-in through Keycloak either. Remove it, or remove what protects it and restart gromox-core: then grommunio Web uses password login`.
     This line takes the place of `Keycloak sign-in: off`.
   * `ERROR: Keycloak sign-in: off, but /etc/gromox/bearer_pubkey could not be removed. gromox accepts the tokens that Keycloak signs for as long as that file exists. Remove it, or remove what protects it and restart gromox-core`.

2. The two Keycloak containers keep running, unused. Stop them by name, and
   remove the line `COMPOSE_PROFILES=keycloak` from `.env`, so that the next
   `docker compose up -d` does not start them again:

   ```bash
   docker compose stop gromox-keycloak keycloak-db
   ```

   The stopped containers and the volume `keycloak_mysql_data` stay. When you
   switch the sign-in on again later (steps 1 to 4 of
   [Switching the sign-in on](#switching-the-sign-in-on)), Keycloak has what
   it stored, the realm has the same signing key, and the sign-in is
   activated by itself.

3. To remove Keycloak for good, remove the two stopped containers, their
   network and the volume. The last command deletes the Keycloak database:
   the realm, its signing key and what users stored in Keycloak (second
   factors).

   ```bash
   docker rm gromox-keycloak keycloak-db
   docker network rm grommunio_keycloak-db
   docker volume rm grommunio_keycloak_mysql_data
   ```

4. gromox-core does not remove the read-only database account of Keycloak
   (`KEYCLOAK_GROMOX_MYSQL_USER`, default `grokeycloak_ro`) from the gromox
   database: the way back to passwords does not depend on the database. To
   remove the account (write its name in place of `grokeycloak_ro` if you
   changed `KEYCLOAK_GROMOX_MYSQL_USER`):

   ```bash
   echo "DROP USER 'grokeycloak_ro'@'%'" | docker exec -i gromox-db sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'
   ```

### A new signing key

gromox accepts the tokens of Keycloak because gromox-core holds the public
signing key of the realm (`/etc/gromox/bearer_pubkey`). `keycloak-watch`
compares it once a minute with the key that Keycloak presents. Three cases:

* **The Keycloak containers were recreated or updated, and the volume
  `keycloak_mysql_data` is the same.** The realm has the same key. Nothing
  happens, and nothing has to be done.
* **An administrator rotated the key of the realm** (the realm presents a new
  key and still lists the previous one). gromox-core takes the new key over
  by itself, within about a minute, and logs
  `realm grommunio has a new signing key (<old> -> <new>) and still lists the previous one, a key rotation: /etc/gromox/bearer_pubkey replaced. Users who are signed in to grommunio Web see "Session expired" with their next click and sign in again; loading the page anew instead signs them in without a password while Keycloak still has their session`.
  Until then a new sign-in goes round between grommunio Web and Keycloak and
  ends not signed in. Keep the previous key in the realm until gromox-core
  has logged this line: a previous key that is removed or disabled earlier
  is the third case.
* **The realm presents a new key and no longer lists the stored one.** Either
  the Keycloak database was replaced, emptied or lost, and everything that
  existed only in Keycloak went with it: second factors, sessions and
  settings made in the administration console. Or the previous key was
  removed from the realm or disabled there before gromox-core had taken the
  new one over; nothing else is lost then. gromox-core cannot tell the two
  apart and does not take such a key over by itself. It logs, once and
  again after an hour for as long as it lasts:

  ```
  keycloak-watch: ERROR: realm grommunio presents a new signing key (<fingerprint>) and no longer lists the stored one. Either the Keycloak database was replaced or reset (second factors and other settings that existed only in Keycloak are then gone), or the previous key was removed from the realm or disabled there. To continue with the new key run: docker exec gromox-core /home/scripts/keycloak-accept-key <fingerprint>
  ```

  Until the key is accepted, grommunio Web stays closed: it accepts no
  password, and a sign-in goes round between grommunio Web and Keycloak and
  ends not signed in. Mail clients keep working. If the database was
  replaced by mistake, restore it instead (see
  [Backing up and restoring Keycloak](#backing-up-and-restoring-keycloak)).
  Otherwise accept the key, with the fingerprint that the line names:

  ```bash
  docker exec gromox-core /home/scripts/keycloak-accept-key <fingerprint>
  ```

  The command prints
  `Key <fingerprint> noted. keycloak-watch takes it over with its next look at Keycloak (within 15 seconds) ...`
  and then
  `Key <fingerprint> is in use: grommunio Web signs in through Keycloak again.`
  Sign-ins work again from then on, and the log of gromox-core has a line
  that begins with
  `signing key <fingerprint> of realm grommunio accepted with keycloak-accept-key:`.
  Its other answers:

  * `Not taken over: the realm presents another key than <fingerprint> (docker logs gromox-core names it).`
    The fingerprint is not the one of the key that the realm presents.
  * `Not taken over yet: Keycloak does not answer, or keycloak-watch is not running. The key is taken over once Keycloak presents it (docker logs gromox-core).`
    Start Keycloak; the command does not have to be repeated.
  * `Key <fingerprint> is the stored key already.` Nothing to do.
  * `The sign-in through Keycloak is not activated: there is no stored key to replace.`
    Nothing to do: the sign-in is activated by itself with the key that
    Keycloak presents.
  * `Cannot write /etc/gromox/keycloak.accept-key: it is a directory.` or
    `Cannot write /etc/gromox/keycloak.accept-key.` The command could not
    leave its note for `keycloak-watch`. Remove the directory, or what
    protects the file, and run the command again.

### Mailboxes that authenticate against LDAP

The bundled Keycloak verifies passwords against the grommunio user database
only. A user whose mailbox authenticates against LDAP could not sign in to
grommunio Web through it. gromox-core therefore counts these mailboxes at
every start and does not activate the sign-in while there is one:

```
configure: ERROR: Keycloak sign-in stays off: <n> mailboxes authenticate against LDAP. The bundled Keycloak verifies passwords against the grommunio user database only; these users could no longer sign in to grommunio Web. Use a Keycloak server of your own with an LDAP user federation (ENABLE_KEYCLOAK=true), or set KEYCLOAK_LDAP_USERS=allow.
```

There are two ways on:

* Use a Keycloak server of your own that has an LDAP user federation, with
  `ENABLE_KEYCLOAK=true`, see
  [Single sign-on with a Keycloak server operated elsewhere](#single-sign-on-with-a-keycloak-server-operated-elsewhere).
* Set `KEYCLOAK_LDAP_USERS=allow` in `var.local.env` and run
  `docker compose up -d`. The sign-in is then activated, and the users of
  these mailboxes can no longer sign in to grommunio Web. Their mail clients
  are not affected.

The mailboxes are counted when gromox-core starts, not while it runs. A
sign-in that is activated stays activated: if there are such mailboxes at a
later start and `KEYCLOAK_LDAP_USERS=allow` is not set, gromox-core logs a
`WARNING` that names their number.

When the count cannot be had, because the gromox database does not answer
within three seconds or refuses the question, a sign-in that is not
activated yet stays off as well. gromox-core logs

```
configure: ERROR: Keycloak sign-in stays off: the mailboxes that authenticate against LDAP could not be counted in database grommunio on gromox-db. The next start counts again; KEYCLOAK_LDAP_USERS=allow activates the sign-in without the count.
```

Restart gromox-core once the database answers
(`docker restart gromox-core`).

### Backing up and restoring Keycloak

What belongs to the bundled Keycloak, and where the backup has it:

| What | Where | In the backup |
|------|-------|---------------|
| Everything that Keycloak stores: the realm, its signing key, sessions, second factors, settings made in the console | database service `keycloak-db` (volume `keycloak_mysql_data`) | `backup/keycloak-db.sql` |
| What gromox-core keeps for the sign-in: the signing key and the activation marker | `/etc/gromox` (volume `gromox_config`) | `backup/gromox_config.tar.gz` |
| The profile (`COMPOSE_PROFILES=keycloak`) | `.env` | `backup/.env` |
| `KEYCLOAK_CLIENT_SECRET` and the passwords | `var.local.env`, `docker-compose.override.yml` | copies in `backup/` |
| The read-only account of Keycloak | database service `gromox-db` | `backup/gromox-db.sql` |

The Keycloak container itself holds no data. Keep the dump of the Keycloak
database as safe as the administrator password of the mail system: whoever
can read or change that database can sign in as any user.

The two blocks below are the blocks of [Backup](#backup) with two additions:
`gromox-keycloak` is stopped and started with the application containers, and
`keycloak-db` is in the lists of databases. Everything that section says
about its blocks applies to these as well. To back up:

```bash
mkdir -p backup
# the applications and Keycloak stop, the databases keep running for the dumps
docker compose stop gromox-core gromox-archive gromox-office gromox-keycloak

# Databases (consistent dumps). A dump replaces the previous one only when it is complete.
for db in gromox-db chat-db files-db office-db archive-db keycloak-db; do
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

docker compose start gromox-core gromox-archive gromox-office gromox-keycloak   # unless an update follows
```

`tail -qn 1 backup/*.sql` then prints six lines `-- Dump completed on <date>`.

To restore, put `.env`, `var.local.env` and `docker-compose.override.yml` of
the backup back first if they are lost or have changed: without the line
`COMPOSE_PROFILES=keycloak` in `.env` the last command of the block does not
start Keycloak, and the restored databases carry the passwords of the time
of the backup. The block loads the dumps into running database containers:
for a restore into a new directory, start the installation once with these
three files (`docker compose up -d`) and wait until the database containers
are healthy. Keycloak sets up a new realm during that start, and gromox-core
activates the sign-in with its key. The block then replaces both, the
Keycloak database and what gromox-core stored, with the state of the backup.

```bash
# nothing is changed unless all six dumps are complete and every volume has a readable archive
ok=1
for db in gromox-db chat-db files-db office-db archive-db keycloak-db; do
  tail -n 1 backup/$db.sql | grep -q '^-- Dump completed' || { echo "backup/$db.sql is missing or incomplete"; ok=0; }
done
for v in gromox gromox_config cert_data grommunio_admin_api grommunio_admin_config grommunio_admin_license \
         grommunio_antispam grommunio_dav grommunio_web grommunio_chat_config grommunio_chat_data \
         postfix_spool redis_data files_data office_data archive_data; do
  [ -e backup/$v.tar.gz ] || { echo "backup/$v.tar.gz is missing"; ok=0; }
done
for f in backup/*.tar.gz; do gzip -t "$f" || { echo "$f is missing or damaged"; ok=0; }; done

[ $ok = 1 ] && {
  docker compose stop gromox-core gromox-archive gromox-office gromox-keycloak
  for db in gromox-db chat-db files-db office-db archive-db keycloak-db; do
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

After the restore:

* The Keycloak database and `/etc/gromox` come from the same backup: the
  realm has the signing key that gromox-core holds, and the sign-in works
  without a further step. Where nothing else changed, the realm setup of the
  Keycloak container finds everything in place and logs
  `realm-setup: done: 0 change(s)`.
* The restored Keycloak database carries the client secret of the time of
  the backup. Where it differs from `KEYCLOAK_CLIENT_SECRET`, the realm setup
  of the Keycloak container sets it to the configured value at its start and
  logs `CHANGED: client <client>: secret set from the environment`. If
  gromox-core logs afterwards that Keycloak does not accept the client, see
  [A sign-in does not complete](#a-sign-in-does-not-complete).
* A dump of `gromox-db` from the time before the sign-in was switched on does
  not contain the read-only account of Keycloak. gromox-core creates it again
  when it starts, which the last command of the block does.
* A Keycloak database for which there is no dump cannot be brought back.
  Start with an empty one, see [Resetting Keycloak](#resetting-keycloak).

To restore the Keycloak database alone, for example after it was replaced by
mistake, stop Keycloak, load the dump and start Keycloak again. The mail
system keeps running; nobody can sign in to grommunio Web meanwhile. If
gromox-core logs the `ERROR` line of [A new signing key](#a-new-signing-key)
afterwards, it holds another key than the restored realm presents: accept
the key as described there.

```bash
# nothing is changed unless the dump is complete
tail -n 1 backup/keycloak-db.sql | grep -q '^-- Dump completed' && {
  docker compose stop gromox-keycloak
  docker exec keycloak-db sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS \`$MARIADB_DATABASE\`"'
  docker exec -i keycloak-db sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"' < backup/keycloak-db.sql
  docker compose start gromox-keycloak
}
```

### Updating with the bundled Keycloak

The steps are those of [Updating](#updating). With `COMPOSE_PROFILES=keycloak`
in `.env`, `docker compose build`, `docker compose pull` and
`docker compose up -d` include the Keycloak container, so that it is updated
together with gromox-core. Both images contain the gromox package and should
come from the same build: update the two together, not one of them alone.
With images from the registry, `GROMMUNIO_TAG` is the tag of both. What
differs in the steps:

* **Step 1.** Use the backup block of
  [Backing up and restoring Keycloak](#backing-up-and-restoring-keycloak). In
  the loop that keeps the running images, write `core archive office keycloak`
  in place of `core archive office`, so that the image of the Keycloak
  container is kept as well.
* **Step 3.** `docker compose up -d` recreates `gromox-keycloak` as well. If
  the new image brings a newer Keycloak, Keycloak updates the schema of its
  database during this start, before it answers. Do not stop or kill the
  container meanwhile, which is while the last line of
  `docker compose logs gromox-keycloak` says
  `creating the service account for the realm setup`: a start that is killed
  in this step can leave the database in a state that no later start
  accepts. The backup of step 1 is the way back from that. Until Keycloak
  answers again, grommunio Web does not go back to passwords: a new sign-in
  has to wait, and a user who is signed in is signed out when grommunio Web
  renews its sign-in during that time, which it does about every five
  minutes (see
  [A sign-in ends at a 502 or 504 page](#a-sign-in-ends-at-a-502-or-504-page)).
* **Step 4.** Check Keycloak as well:

  ```bash
  docker compose logs gromox-keycloak | grep -E "ERROR|WARNING|realm-setup: (CHANGED|done)"
  docker compose logs gromox-core | grep -E "Keycloak sign-in|keycloak-watch"
  docker exec gromox-core rpm -q gromox
  docker exec gromox-keycloak rpm -q gromox
  ```

  The first command shows what the realm setup changed (lines with
  `CHANGED:`) and its last line, `realm-setup: done: <n> change(s)`. Lines
  of Keycloak itself with `type="INTROSPECT_TOKEN_ERROR"` and
  `error="invalid_token"` are expected, see
  [Troubleshooting the sign-in](#troubleshooting-the-sign-in). The
  second shows the state of the sign-in, which has to be
  `Keycloak sign-in: active`. The last two print the gromox package of each
  container: the same line when the two images come from the same build. If
  they differ with images from the registry, see
  [docs/REGISTRY.md](docs/REGISTRY.md) for how to select a build that has
  every image. Then sign in to grommunio Web once.
* **Step 5.** With locally built images, write `core archive office keycloak`
  in the loop here as well.

### Going back to an older image

[Going back](#going-back) describes how the previous images are started
again. For the bundled Keycloak it depends on the image of gromox-core that
you go back to:

* **An image that knows the bundled Keycloak.** Go back with gromox-core and
  `gromox-keycloak` together: the loop of step 1 kept both images when
  `keycloak` was in its list. With registry images, `GROMMUNIO_TAG` selects
  both. With locally built images, run
  `docker tag grommunio-gromox-keycloak:before-update grommunio-gromox-keycloak`
  as well. The Keycloak database stays as the newer image left it. If that
  image contains a newer Keycloak than the image you go back to, it has
  updated the schema of the database, and an older Keycloak is not tested on
  such a database. To compare the two, run
  `docker exec gromox-keycloak rpm -q grommunio-keycloak` before and after
  going back: it prints the Keycloak package of the running container. If
  the versions differ, restore the Keycloak database from the backup of
  step 1 after the older images were started (the last block of
  [Backing up and restoring Keycloak](#backing-up-and-restoring-keycloak)).
  What was stored in Keycloak after that backup is lost by this; the mail
  data is not touched.
* **An image from before the bundled Keycloak.** It does not know
  `ENABLE_KEYCLOAK=bundled`: with it grommunio Web shows its password form
  and accepts the mailbox passwords, so a second factor that exists in
  Keycloak is not asked for. The activation marker and the stored signing
  key stay on the volume `gromox_config` meanwhile. Switch the sign-in off
  with the current image first, which removes them:

  1. Set `ENABLE_KEYCLOAK=false` in `var.local.env`, run
     `docker compose up -d` with the current images and wait for the line
     `Keycloak sign-in: off` in the log of gromox-core.
  2. Stop the Keycloak containers and remove the line
     `COMPOSE_PROFILES=keycloak` from `.env` (step 2 of
     [Switching the sign-in off](#switching-the-sign-in-off)). If you also
     go back to compose files from before the bundled Keycloak
     (`git checkout <commit>`), take the service `keycloak-db` out of
     `docker-compose.override.yml` as well and keep the block: those files
     do not define the service, and as long as the override file names it,
     `docker compose` commands stop with a message such as
     `service "keycloak-db" has neither an image nor a build context specified: invalid compose project`.
     Put the block back when you return to the current files and switch the
     sign-in on again.
  3. Go back as described under [Going back](#going-back).

  If the older image was started without these steps, nothing is lost: the
  password form works, and after the next update the sign-in is active again
  at once, because the marker is still there. The read-only database account
  of Keycloak stays in the gromox database in both cases; step 4 of
  [Switching the sign-in off](#switching-the-sign-in-off) removes it.

### Resetting Keycloak

`docker compose down -v` removes all data of the installation, see
[Resetting everything](#resetting-everything). To start over with an empty
Keycloak database and keep the mail system, remove the two Keycloak
containers and the volume of the Keycloak database, then let Docker Compose
create them again (the profile must be active):

```bash
docker compose stop gromox-keycloak keycloak-db
docker rm gromox-keycloak keycloak-db
docker volume rm grommunio_keycloak_mysql_data
docker compose up -d
```

This is also the way out when a first start of Keycloak was killed while it
created its database schema; the log of `gromox-keycloak` then names the
database as `half-made`.

Keycloak sets up a new realm with a new signing key. Users, passwords and
mailboxes are not touched: they are in grommunio. What existed only in
Keycloak is gone: second factors, sessions and settings made in the
administration console. If the sign-in was activated before, gromox-core
does not accept the new key by itself: run `keycloak-accept-key` as
described under [A new signing key](#a-new-signing-key).

### Troubleshooting the sign-in

Start with the log of gromox-core and the state of the containers:

```bash
docker compose logs gromox-core | grep -E "Keycloak|keycloak-watch"
docker compose ps
docker compose logs gromox-keycloak | grep -E "ERROR|WARNING"
```

The last command also shows lines of Keycloak itself. A line with
`type="INTROSPECT_TOKEN_ERROR"` and `error="invalid_token"` is expected:
Keycloak writes one each time gromox-core asks whether it accepts the client
of grommunio Web. Two lines of that type with
`error="invalid_client_credentials"` and `error="invalid_client"` mean that
Keycloak refused the client or its secret; gromox-core reports that in its
own log as well. At every start Keycloak also writes lines with `WARN` about
deprecated options, among them several about a client `grommunio-setup-...`
of the realm `master`: they report no fault, and the command does not show
them.

When gromox-core cannot use the value of a Keycloak variable, it logs a line
with `ERROR:` or `WARNING:` that says what is wrong and goes on with its
start.

#### The line of a start

At every start gromox-core ends what it does for Keycloak with a line about
the state of the sign-in. It carries `configure:` in front, and `ERROR:`
where it reports a fault:

| Line | State |
|------|-------|
| `Keycloak sign-in: off` | `ENABLE_KEYCLOAK=false`: grommunio Web uses its password form |
| `Keycloak sign-in is off, grommunio Web uses password login` | The settings cannot be used, and the sign-in was never activated. An `ERROR:` line before it names the variable |
| `Keycloak sign-in: not active yet: <cause>; grommunio Web uses password login` | Not activated yet, see [grommunio Web still shows its password form](#grommunio-web-still-shows-its-password-form) |
| `Keycloak sign-in: active (server https://<FQDN>/auth/, realm grommunio)` | Activated, and gromox-core holds the signing key of the realm |
| `Keycloak sign-in: activated, waiting for a key from http://gromox-keycloak:9080/auth/realms/grommunio` | Activated, but gromox-core holds no signing key and Keycloak did not answer during the start. Nobody can sign in to grommunio Web until `keycloak-watch` has fetched the key; it then logs `signing key of realm grommunio stored (<fingerprint>): grommunio Web signs in through https://<FQDN>/auth/` |
| `Keycloak sign-in: activated, but a directory is in the place of /etc/gromox/keycloak.json or /etc/gromox/bearer_pubkey: nobody can sign in to grommunio Web until it is removed` | Remove the directory and restart gromox-core |
| `Keycloak sign-in: /etc/gromox/keycloak.json exists, but the sign-in could not be recorded as activated (see the ERROR line above): grommunio Web accepts no password while that file exists` | `keycloak.json` is in place without the activation marker `/etc/gromox/keycloak.active`: `keycloak-watch` could not create the marker, or could not do its part of the start. An `ERROR:` line of `keycloak-watch` before it names the cause. Remove that cause and restart gromox-core |
| `ERROR: Keycloak sign-in: the settings cannot be used. ...` | Activated, and the settings can no longer be used, see [grommunio Web shows "Sign-in is not available"](#grommunio-web-shows-sign-in-is-not-available) |
| `ERROR: Keycloak sign-in: off, but ... could not be removed. ...` | See [Switching the sign-in off](#switching-the-sign-in-off) |
| `ERROR: Keycloak sign-in: could not write /run/gromox-keycloak/settings.json`, followed by what that means for grommunio Web | gromox-core could not hand its settings to `keycloak-watch`, which is not started then. Restart gromox-core |

#### grommunio Web still shows its password form

The sign-in is not activated yet. The last line with
`Keycloak sign-in: not active yet:` names the cause:

| Cause in the line | What it means and what to do |
|-------------------|------------------------------|
| `<n> mailboxes authenticate against LDAP, which the bundled Keycloak does not ask (see the ERROR line of the start of the container)` | See [Mailboxes that authenticate against LDAP](#mailboxes-that-authenticate-against-ldap) |
| `the mailboxes that authenticate against LDAP could not be counted when the container started, and KEYCLOAK_LDAP_USERS=allow is not set` | The gromox database did not answer the count when gromox-core started. Restart gromox-core once the database answers, see [Mailboxes that authenticate against LDAP](#mailboxes-that-authenticate-against-ldap) |
| `the account of Keycloak on the grommunio database could not be set up or checked when gromox-core started (see the ERROR lines of the start of the container); gromox-core has to be started once more` | The start of gromox-core could neither create the read-only account of Keycloak nor find it in place. Its `ERROR` lines say why, see [The read-only account of Keycloak](#the-read-only-account-of-keycloak). Remove the cause and start gromox-core again |
| `KEYCLOAK_GROMOX_MYSQL_USER holds a name that gromox-core refused for the account of Keycloak (see the ERROR line of the start of the container)` | The variable names an account that is used for something else, see [The read-only account of Keycloak](#the-read-only-account-of-keycloak). Remove the variable from `var.local.env`, or name an account that nothing else uses, and run `docker compose up -d` |
| `Could not fetch bearer public key from http://gromox-keycloak:9080/auth/realms/grommunio: (6) Could not resolve host: gromox-keycloak` | The Keycloak container is not running: it was not created because the profile is not active, or it is stopped. Put `COMPOSE_PROFILES=keycloak` into `.env` and run `docker compose up -d` |
| `... (7) Failed to connect to gromox-keycloak:9080 ...`, `... HTTP 503, Keycloak is starting` or `... HTTP 404, realm grommunio does not exist (yet)` | The Keycloak container runs, and Keycloak is still starting or setting up its realm. If the line stays, look at `docker compose ps` and at the log of `gromox-keycloak` |
| `... the answer is not the document of realm grommunio with an RSA key of at least 2048 bit`, `... redirect to <address> (HTTP <code>); KEYCLOAK_URL has to be the address the server answers under` or `... HTTP <code>` with another code | Something answers under the name `gromox-keycloak` on the Docker network, but not with the realm that gromox-core asks for. Look at the log of `gromox-keycloak`; `docker compose up -d` recreates both containers with the values of `var.local.env` |
| `Keycloak answers at ...; its public address ... and the client of grommunio Web are checked with the next look` | Nothing is wrong: the next look follows 15 seconds later |
| `https://<FQDN>/auth/ is not reachable from inside gromox-core (<reason>); grommunio Web's sign-in needs it` | With the reason `(6) Could not resolve host`, the name `FQDN` is not known inside the container: it must resolve there. With another reason about the connection, the name leads to an address at which the web server of the mail system does not answer for the container. In both cases gromox-core activates the sign-in by itself once the address answers. With a reason that names the certificate, the container does not trust the certificate of the web server, see [Limits](#limits); correct the certificate and restart gromox-core |
| `https://<FQDN>/auth/ answers HTTP <code> for the discovery document of realm grommunio from inside gromox-core; grommunio Web's sign-in needs it` | The name leads to another web server, or to a reverse proxy that does not pass `/auth/` on to gromox-core. Or the web server of gromox-core does not serve `/auth/`: the start then logged `ERROR: the web server does not accept the configuration for Keycloak` with the reason, or `ERROR: could not write the web server files for Keycloak: https://<FQDN>/auth/ is not served` |
| `the discovery document at https://<FQDN>/auth/realms/grommunio names the issuer '<issuer>', not https://<FQDN>/auth/realms/grommunio` | Keycloak was started for another public address than gromox-core: `FQDN` or `KEYCLOAK_URL` was changed, and `gromox-keycloak` still runs with the old value. `docker compose up -d` recreates it |
| `the key list of realm grommunio under the public address https://<FQDN>/auth/ does not name the signing key (<fingerprint>) that Keycloak presents inside the container network, at http://gromox-keycloak:9080/auth/realms/grommunio. Most likely the public address does not lead to the Keycloak of this installation. ...` | Another Keycloak answers under the public address. The rest of the line says what to do: remove `KEYCLOAK_URL`, `KEYCLOAK_REALM` and `KEYCLOAK_CLIENT_ID` from `var.local.env` if they are left from a server operated elsewhere (see [Switching the sign-in on](#switching-the-sign-in-on)) and run `docker compose up -d`; otherwise `KEYCLOAK_URL` has to be the address under which browsers reach this installation, and it has to lead there from inside gromox-core as well |
| `the key list of realm grommunio under the public address https://<FQDN>/auth/ cannot be read from inside gromox-core (<reason>); it shows whether that address is the Keycloak of this installation`, `the key list ... cannot be compared with the signing key of Keycloak (more than 32 keys, or an RSA key without its certificate)` or `the signing key of realm grommunio changed or could not be read once more while the key list under the public address https://<FQDN>/auth/ was compared with it` | gromox-core could not complete the comparison of the key list with this look and tries again 15 seconds later. If the line stays, it names what is in the way: the reason of a failed request, or a key list that gromox-core cannot compare |
| `could not write /etc/gromox/bearer_pubkey: /etc/gromox/bearer_pubkey is a directory`, `could not write /etc/gromox/bearer_pubkey: /etc/gromox/bearer_pubkey.origin is a directory` or `could not write /etc/gromox/keycloak.json: /etc/gromox/keycloak.json is a directory` | A directory is in the place of a file that the sign-in needs. Remove it; gromox-core tries again with its next look. Without the part after the second colon, the file could not be written for another reason |
| `could not read the client id and secret from /run/gromox-keycloak/settings.json` | The settings that the start of gromox-core left for `keycloak-watch` cannot be read. Restart gromox-core |
| `Keycloak does not accept client '<client>' with the configured secret (HTTP 401): the realm is not set up completely yet, or KEYCLOAK_CLIENT_SECRET is not the secret of that client` | The realm setup has not finished (log of `gromox-keycloak`), or the two containers were started with different values. `docker compose up -d` recreates both with the value of `var.local.env`. After a refusal gromox-core asks again five minutes later |
| `the token introspection of realm grommunio at https://<FQDN>/auth/ answers HTTP <code> to client '<client>'` | Keycloak answers the question about the client with neither yes nor no. Look at the log of `gromox-keycloak` |
| `the look at Keycloak was not completed in the time the start of the container may spend on it; keycloak-watch goes on with it` | Nothing is wrong yet: the start of gromox-core spends only a few seconds on Keycloak. `keycloak-watch` looks again a few seconds later and logs what it finds |
| `keycloak-watch has not looked at Keycloak yet` | The start of gromox-core could not look at Keycloak; an `ERROR` line of `keycloak-watch` before it says why |

If the log has `Keycloak sign-in is off, grommunio Web uses password login`
instead, the settings cannot be used. An `ERROR:` line before it names the
variable, for example
`ERROR: KEYCLOAK_CLIENT_SECRET is not set (ENABLE_KEYCLOAK=bundled needs one of at least 32 characters, for example from: openssl rand -hex 32)`.

#### The read-only account of Keycloak

Keycloak reads the users, and has their passwords verified, with an account
of its own on the gromox database (`KEYCLOAK_GROMOX_MYSQL_USER`, default
`grokeycloak_ro`). gromox-core creates the account when it starts, as
database root, and at no other time. Without the account the sign-in is not
activated. Where the sign-in is activated already, it stays so, and nobody
can sign in through Keycloak until the account is in place. What the start
of gromox-core logs about the account:

* `ERROR: could not create or update the account grokeycloak_ro (KEYCLOAK_GROMOX_MYSQL_USER) of Keycloak on database grommunio as root@gromox-db (<reason>).`
  The statements did not run. The reason is the `ERROR` line of the database
  client or `no answer within three seconds`. The line goes on
  `If the account is in place already, with the password Keycloak has for it (KEYCLOAK_GROMOX_MYSQL_PASS), nothing is lost; otherwise nobody can sign in through Keycloak until it is`
  and ends with the ten statements that create the account, for a database
  administrator where gromox-core cannot run them. Check that
  `MYSQL_ROOT_PASS` in `var.local.env` is the root password of `gromox-db`
  and run `docker compose up -d`.
* `ERROR: the account grokeycloak_ro (KEYCLOAK_GROMOX_MYSQL_USER) of Keycloak on database grommunio needs MYSQL_ROOT_PASS (to create it) and KEYCLOAK_GROMOX_MYSQL_PASS (its password); one of them is empty.`
  Set both in `var.local.env` and run `docker compose up -d`.
* `the account grokeycloak_ro is in place all the same: it reads its tables in database grommunio with KEYCLOAK_GROMOX_MYSQL_PASS, and Keycloak can verify passwords with it`
  can follow one of the two lines above: the account works although the
  statements did not run, for example because an earlier start created it.
  Nothing has to be done then.
* `ERROR: Keycloak sign-in stays off: the account grokeycloak_ro of Keycloak is not complete, because a table it has to read does not exist in database grommunio yet. gromox creates the tables of a newer version while it starts: restart gromox-core once its services are up, and that start completes the account`.
  Seen after an update from an older image with `ENABLE_KEYCLOAK=bundled`
  switched on in the same step. `docker restart gromox-core` completes the
  account, and the sign-in is activated about half a minute later.
* `ERROR: Keycloak sign-in stays off: the account grokeycloak_ro of Keycloak on database grommunio could not be set up or checked (see the ERROR above). gromox-core does both only when it starts: restart gromox-core once the cause is removed`
  closes the lines above when the account could neither be created nor found
  in place.
* `ERROR: Keycloak sign-in stays off: KEYCLOAK_GROMOX_MYSQL_USER names <name>, <reason>. gromox-core sets the password of the account that variable names at every start, so it has to be an account that nothing but the bundled Keycloak uses (default: grokeycloak_ro). Nothing was sent to the database, <name> is as it was`.
  The name is refused. The reason is one of
  `the administrator of the database server` (the name `root`),
  `an account of the database server itself`,
  `the account of gromox (MYSQL_USER)`,
  `the account that <X>_MYSQL_USER names on the same database server` (the
  account of Chat, Files, Office, the archive or Keycloak's own database,
  where that database is on the server of `MYSQL_HOST`) and
  `a name that begins or ends with a blank or holds a control character, which the database server may take for another account`.
  Remove the variable from `var.local.env`, or name an account that nothing
  else uses, and run `docker compose up -d`.
* `WARNING: the account <name> of Keycloak has more rights on the database server ...`:
  see [Security](#security).

On an installation whose sign-in is activated already, the lines that begin
with `ERROR: Keycloak sign-in stays off: ` come without these words, and the
line about an account that could not be set up or checked ends
`unless the account is in place already, restart gromox-core once the cause is removed`.

The Keycloak container looks for the account when it starts. While the
account is missing, its log has
`WARNING: account grokeycloak_ro cannot read database grommunio on gromox-db`
with the message of the database; the container needs no restart once
gromox-core has created the account.

#### A sign-in ends at a 502 or 504 page

The web server of gromox-core does not reach Keycloak and answers with its
own error page: the Keycloak container is stopped, still starting, or was
not started because the profile is missing (`docker compose ps`;
`docker compose up -d` with `COMPOSE_PROFILES=keycloak` in `.env`).
gromox-core logs

```
keycloak-watch: ERROR: Keycloak does not answer at http://gromox-keycloak:9080/auth/realms/grommunio; nobody can sign in to grommunio Web until it is back, and users who are signed in lose their session when its token is due for renewal (within five minutes with the token lifetime Keycloak sets by default). Password login needs ENABLE_KEYCLOAK=false and a restart of gromox-core.
```

with the cause in brackets, and
`Keycloak answers again at http://gromox-keycloak:9080/auth/realms/grommunio`
when it is back. Meanwhile a new sign-in is not possible, and mail clients
are not affected. A user who is signed in is signed out within five
minutes: grommunio Web renews its sign-in with Keycloak about every five
minutes, and when that fails, the page reports "Session expired" and leads
to the same error page. When Keycloak is back, the user opens
`https://<FQDN>/web/` again and is signed in without a password while
Keycloak still has the session; otherwise Keycloak asks for the password.

#### A sign-in goes round in circles

The browser is sent back and forth between grommunio Web and Keycloak and
ends not signed in, in the end at an error page of the browser about too
many redirects (Chrome: `ERR_TOO_MANY_REDIRECTS`). Keycloak has signed the
user in, or still has a session of the user, and gromox refuses the token:

* gromox-core does not hold the signing key of the realm. Either the realm
  presents a new key and no longer lists the stored one: the log of
  gromox-core has an `ERROR` line with `presents a new signing key`, see
  [A new signing key](#a-new-signing-key). Or the key of the realm was
  rotated less than about a minute ago, and gromox-core has not taken the
  new key over yet: its log has a line with `a key rotation` when it has;
  sign in again then.
* The mailbox was suspended while the browser still has a session in
  Keycloak. A new sign-in is refused by Keycloak
  ("Invalid username or password.").
* The account exists in Keycloak and has no mailbox, for example an account
  that was created by hand in the realm.

A mailbox that does not have the *Web* privilege, so that the user may not
use grommunio Web, is sent back and forth in the same way, but the browser
does not end at an error page: the page of grommunio Web is loaded again and
again for as long as the tab stays open. Close the tab. Granting the
privilege does not stop an open tab.

#### Keycloak refuses the sign-in

* "Invalid username or password.": the password is wrong, the user name is
  not the primary address of the mailbox, or the mailbox is suspended.
* "Invalid parameter: redirect_uri": `FQDN` was changed and `gromox-keycloak`
  still runs with the old name. `docker compose up -d` recreates it.
  gromox-core reports this state when it looks at the public address (after
  its start, right after an outage of Keycloak and once an hour):

  ```
  keycloak-watch: WARNING: the discovery document at https://<FQDN>/auth/realms/grommunio names the issuer '<issuer>', not https://<FQDN>/auth/realms/grommunio. Keycloak was started for another public address and refuses the sign-in of grommunio Web until gromox-keycloak is recreated with the settings of gromox-core (docker compose up -d)
  ```

  When it is over, the log has
  `the discovery document at https://<FQDN>/auth/realms/grommunio names that address as its issuer again`.
* Every sign-in ends with an error message of Keycloak, also with the right
  password, for example "Unexpected error when handling authentication
  request to identity provider.": Keycloak cannot read the users, because its
  read-only account on the gromox database is missing or has another
  password. The start of gromox-core then logged an `ERROR` line about the
  account, see
  [The read-only account of Keycloak](#the-read-only-account-of-keycloak).
* HTTP 429: the request limit of the login pages, see [Limits](#limits).

#### A sign-in does not complete

The sign-in is activated, Keycloak runs, and users still do not get into
grommunio Web. After the activation `keycloak-watch` asks Keycloak about the
client of grommunio Web when it starts, after an outage of Keycloak and
after a new key, and then again until Keycloak accepts the client: five
minutes after a refusal, with its next look otherwise. It looks at the
public address (the issuer and the key list) after a start of gromox-core,
right after an outage of Keycloak and once an hour. What is wrong then is a
line of `keycloak-watch`, written once and again after an hour for as long
as it lasts. The first three lines below come from the question about the
client and end with
`A sign-in to grommunio Web does not complete until this is corrected`:

* `WARNING: https://<FQDN>/auth/ is not reachable from inside gromox-core (<reason>); grommunio Web's sign-in needs it`:
  the name does not resolve inside the container, or the certificate of the
  web server does not name it, for example after a change of `FQDN` with an
  own certificate (`SSL_INSTALL_TYPE=3`). Provide a certificate for the new
  name and restart gromox-core, see [Limits](#limits).
* `WARNING: Keycloak does not accept client '<client>' with the configured secret (HTTP 401): the realm is not set up completely yet, or KEYCLOAK_CLIENT_SECRET is not the secret of that client`:
  gromox-core and `gromox-keycloak` were started with different values of
  `KEYCLOAK_CLIENT_SECRET`. `docker compose up -d` recreates both with the
  value of `var.local.env`. When Keycloak accepts the client again, the log
  has `Keycloak accepts client '<client>'`.
* `WARNING: the token introspection of realm grommunio at https://<FQDN>/auth/ answers HTTP <code> to client '<client>'`:
  the question about the client got neither a yes nor a no. Look at the log
  of `gromox-keycloak`, and at where `https://<FQDN>/auth/` leads from inside
  gromox-core.
* `WARNING: the key list of realm grommunio under the public address https://<FQDN>/auth/ does not name the signing key (<fingerprint>) that Keycloak presents inside the container network, at http://gromox-keycloak:9080/auth/realms/grommunio. Most likely the public address does not lead to the Keycloak of this installation, and then nobody can complete a sign-in to grommunio Web. ...`:
  another Keycloak answers under the public address. The rest of the line
  says what to do: remove `KEYCLOAK_URL`, `KEYCLOAK_REALM` and
  `KEYCLOAK_CLIENT_ID` from `var.local.env` if they are left from a server
  operated elsewhere (see
  [Switching the sign-in on](#switching-the-sign-in-on)) and run
  `docker compose up -d`; otherwise `KEYCLOAK_URL` has to be the address
  under which browsers reach this installation, and it has to lead there
  from inside gromox-core as well. When it is over, the log has
  `the key list of realm grommunio under the public address https://<FQDN>/auth/ names the signing key of Keycloak again`.
* `WARNING: the discovery document at https://<FQDN>/auth/realms/grommunio names the issuer '<issuer>', ...`:
  see [Keycloak refuses the sign-in](#keycloak-refuses-the-sign-in).
* `ERROR: could not write /etc/gromox/bearer_pubkey` or
  `ERROR: could not write /etc/gromox/keycloak.json`, with
  `: <path> is a directory` at the end when a directory is in the place of
  the file: gromox-core cannot put a file of the sign-in in place. Remove
  the directory, or what keeps the file from being written, and restart
  gromox-core.

#### grommunio Web shows "Sign-in is not available"

The complete text is "Sign-in is not available: the Keycloak configuration
cannot be loaded. Please contact your administrator." The sign-in was
activated, and the settings can no longer be used, for example because a
variable was removed. A browser that was signed in before gets this page as
well, not its mailbox. The start of gromox-core logs an `ERROR:` line that
names the variable and then

```
configure: ERROR: Keycloak sign-in: the settings cannot be used. grommunio Web accepts no password, and nobody can sign in to it until they are corrected. Password login needs ENABLE_KEYCLOAK=false and a restart of gromox-core.
```

Correct the variable and run `docker compose up -d`: the sign-in is back by
itself.

#### The Keycloak container does not become healthy

`docker compose logs gromox-keycloak` names the cause. A setting that cannot
be used, or a missing database password, ends the start of this container
with an `ERROR` line; correct it and run `docker compose up -d`. Two such
lines:
`ERROR: KEYCLOAK_CLIENT_SECRET must not contain a plus sign or a percent sign: Keycloak does not take them as written from grommunio Web (for example: openssl rand -hex 32)`
and
`ERROR: KEYCLOAK_MYSQL_DB names the database of gromox (it equals MYSQL_DB, and KEYCLOAK_MYSQL_HOST names the server of MYSQL_HOST): Keycloak needs a database of its own`.
If the image
of `gromox-keycloak` cannot be pulled because its tag is not found, the tag
in `GROMMUNIO_TAG` does not exist for this image, see
[docs/REGISTRY.md](docs/REGISTRY.md). For the other messages of the
container see
[gromox-keycloak/README.md](gromox-keycloak/README.md) ("Health"), and
[Resetting Keycloak](#resetting-keycloak) for a database that the log calls
`half-made`.

## Single sign-on with a Keycloak server operated elsewhere

With `ENABLE_KEYCLOAK=true`, grommunio Web signs in through a Keycloak server
that you operate yourself, outside this deployment. You set up the realm,
its users and the client in that server. As with the bundled Keycloak, only
the browser sign-in of grommunio Web changes: mail clients keep the mailbox
password, and a second factor in Keycloak protects the browser sign-in only.

### Settings

Set these variables in `var.local.env` and run `docker compose up -d`:

```
ENABLE_KEYCLOAK=true
KEYCLOAK_URL=https://sso.example.com/
KEYCLOAK_REALM=<realm>
KEYCLOAK_CLIENT_ID=<client>
KEYCLOAK_CLIENT_SECRET=<secret of the client>
```

`KEYCLOAK_URL`, `KEYCLOAK_REALM` and `KEYCLOAK_CLIENT_ID` must be set.
`KEYCLOAK_CLIENT_SECRET` is the secret that the server has for the client;
leave it empty only when the client of grommunio Web is a public client,
which has no secret. `KEYCLOAK_URL` is the address
below which the server serves `/realms/<realm>`, with `http://` or
`https://` (for a server with the relative path `/auth`:
`https://sso.example.com/auth/`). gromox-core must reach that address and,
with `https://`, trust the certificate of the server. If the client does not
exist yet, leave `KEYCLOAK_CLIENT_SECRET` empty and set it after
the import of the client (see below): until the server accepts the client,
grommunio Web keeps its password login. The profile `keycloak` is not needed
in this mode; if it is active, the Keycloak container of this project runs
unused and says so in its log.

Two things about the characters of the values. Keycloak does not take a plus
sign or a percent sign in the secret, and a plus sign, a percent sign or a
colon in the id of the client, as grommunio Web sends them: use a client
whose id and secret have none of these characters. gromox-core does not
refuse such a value; it names it as a possible cause when the server does
not accept the client. And `KEYCLOAK_REALM` may be written in another
spelling than the server gives the realm, for example in another case, as
long as the server answers for it; write the name as the server does all
the same.

### What the realm has to provide

* The realm authenticates the users of grommunio, and the claim `email` of
  its tokens is the address of the user's mailbox.
* gromox opens the mailbox whose address, alias or alternative name equals
  that claim, and it accepts every token of the realm. Use a realm of its
  own for the mail system, in which users cannot register themselves and
  cannot change their e-mail address, and in which no identity provider
  supplies unverified addresses. Whoever can administer that realm can sign
  in as any user.
* A client for grommunio Web. gromox-core writes its definition to
  `/etc/gromox/oidc-import.json` while `ENABLE_KEYCLOAK=true` is set and
  `KEYCLOAK_URL`, `KEYCLOAK_REALM` and `KEYCLOAK_CLIENT_ID` are usable (the
  secret can still be empty at that point):

  ```bash
  docker exec gromox-core cat /etc/gromox/oidc-import.json > oidc-import.json
  ```

  The file defines a confidential client with the name of
  `KEYCLOAK_CLIENT_ID`: authorization code flow only, the one redirect URI
  `https://<FQDN>/web`, no web origins, the client itself as audience of its
  tokens, and the default client scopes `basic` and `email`. It holds no
  secret. Import it in the administration console of your Keycloak server
  (*Clients* → *Import client*), copy the secret of the new client into
  `KEYCLOAK_CLIENT_SECRET` and run `docker compose up -d`.

### What gromox-core does

* **At every start** it checks the settings. A missing `KEYCLOAK_URL`,
  `KEYCLOAK_REALM` or `KEYCLOAK_CLIENT_ID` and a malformed value
  are logged, one line each, for example
  `ERROR: KEYCLOAK_URL is not set (ENABLE_KEYCLOAK=true needs the URL of the Keycloak server)`.
  An installation whose sign-in was never activated then keeps the password
  login of grommunio Web; an activated one shows "Sign-in is not available"
  until the settings are corrected.
* **Activation.** grommunio Web keeps its password form until the server
  answers with the realm and its signing key and accepts the client: with
  its secret, or without one where `KEYCLOAK_CLIENT_SECRET` is empty and the
  client is a public client. gromox-core then logs
  `Keycloak sign-in activated: grommunio Web signs in through <KEYCLOAK_URL> (realm <realm>, signing key <fingerprint>) and accepts no password from now on. The way back is ENABLE_KEYCLOAK=false and a restart of gromox-core.`
  As with the bundled Keycloak, the activation is remembered, and from then
  on grommunio Web accepts no password, also while the server is down. Until
  then the cause is in a line
  `Keycloak sign-in: not active yet: <cause>; grommunio Web uses password login`,
  see the table below.
* **The server names itself differently.** Before it activates the sign-in,
  gromox-core compares the address that the server itself gives for the
  realm (the issuer in its discovery document) with `KEYCLOAK_URL` and
  `KEYCLOAK_REALM`. If the two differ, it logs
  `WARNING: the discovery document at <KEYCLOAK_URL>realms/<realm> names the issuer '<issuer>', not <KEYCLOAK_URL>realms/<realm>. grommunio Web does not compare the issuer`
  and activates the sign-in all the same. With a difference in the spelling
  of the host only, for example upper case letters or the port 443 written
  out, users can sign in; write the values as the server does all the same.
  If the issuer is another address, the server publishes the realm elsewhere
  than `KEYCLOAK_URL` says, and a sign-in fails until `KEYCLOAK_URL` is
  corrected.
* **An installation that signed in through Keycloak with an earlier image**
  is taken over as activated at the first start of the new one, and its
  stored key is kept. gromox-core logs
  `grommunio Web signs in through Keycloak already (/etc/gromox/keycloak.json exists): the sign-in counts as activated`
  and
  `the stored signing key is kept: /etc/gromox/keycloak.json names the same server and realm and carries this key`.
* **The signing key.** The program `keycloak-watch` reads the key from the
  realm document (`<KEYCLOAK_URL>realms/<realm>`) once a minute. Where the
  server does not serve that document, the key list of the realm is used
  instead, provided that it names exactly one RS256 signing key. A new key
  is taken over without a restart of gromox-core:
  `realm <realm> has a new signing key (<old> -> <new>): /etc/gromox/bearer_pubkey replaced. Users who are signed in to grommunio Web see "Session expired" with their next click and sign in again; loading the page anew instead signs them in without a password while Keycloak still has their session`.
* **The server does not answer.** After the activation gromox-core logs
  `ERROR: Keycloak does not answer at <KEYCLOAK_URL>realms/<realm>; nobody can sign in to grommunio Web until it is back, and users who are signed in lose their session when its token is due for renewal (within five minutes with the token lifetime Keycloak sets by default). Password login needs ENABLE_KEYCLOAK=false and a restart of gromox-core.`
  with the cause in brackets, also at a start of gromox-core (the waiting
  time of the bundled Keycloak does not apply), and
  `Keycloak answers again at <KEYCLOAK_URL>realms/<realm>` when the server is
  back. Meanwhile nobody can sign in to grommunio Web, and a user who is
  signed in loses the session when its token is due for renewal, as with
  the bundled Keycloak. Mail clients are not affected.
* **The client is not accepted.** After the activation gromox-core logs
  `WARNING: Keycloak does not accept client '<client>' with the configured secret (HTTP 401): the realm is not set up completely yet, or KEYCLOAK_CLIENT_SECRET is not the secret of that client. A sign-in to grommunio Web does not complete until this is corrected`.
  gromox-core asks the server about the client when it starts, after an
  outage of the server, after a new key and one hour after the server last
  accepted the client. A secret that was changed in the server, or a client
  that was removed or disabled there, therefore shows in the log of
  gromox-core within about an hour, without a restart. The server writes a
  line to its own log for each of these questions. After a refusal
  gromox-core asks again every five minutes and logs
  `Keycloak accepts client '<client>'` when the server accepts the client
  again. When you change the secret of the client in the server, set the new
  value in `KEYCLOAK_CLIENT_SECRET` and run `docker compose up -d`.

The causes that the line `Keycloak sign-in: not active yet:` names with a
server operated elsewhere. After the activation the same texts about the
client follow `WARNING:`:

| Cause in the line | What it means and what to do |
|-------------------|------------------------------|
| `Could not fetch bearer public key from <KEYCLOAK_URL>realms/<realm>: <reason>` | The server did not answer with the realm and a usable signing key. The reason is the message of the failed connection, `HTTP 404, realm <realm> does not exist (yet)`, `HTTP 503, Keycloak is starting`, `HTTP <code>` with another code, `redirect to <address> (HTTP <code>); KEYCLOAK_URL has to be the address the server answers under` or `the answer is not the document of realm <realm> with an RSA key of at least 2048 bit`. Check `KEYCLOAK_URL` and `KEYCLOAK_REALM`, and that gromox-core reaches the server and trusts its certificate |
| The same, with `; the key list of the realm names <n> RS256 signing keys, not exactly one` or `; the RS256 key of the key list of the realm is not usable either` at its end | The server does not serve the realm document, and its key list does not say which key signs: gromox-core needs the realm document, or a key list with exactly one usable RS256 signing key |
| `Keycloak does not accept client '<client>' with the configured secret (HTTP 401): the realm is not set up completely yet, or KEYCLOAK_CLIENT_SECRET is not the secret of that client` | The server does not know the client, the client is disabled there, or its secret is another one. Set `KEYCLOAK_CLIENT_SECRET` to the secret that the server has for the client and run `docker compose up -d` |
| The same, followed by `KEYCLOAK_CLIENT_SECRET contains a plus sign or a percent sign, which Keycloak does not take as grommunio Web sends them (a plus sign arrives as a blank, a percent sign begins an escape): that can be the cause. Give the client a secret without these two characters` | Do what the line says, in the server and in `KEYCLOAK_CLIENT_SECRET` |
| A refusal with HTTP 401, followed by `KEYCLOAK_CLIENT_ID contains a plus sign, a percent sign or a colon, which Keycloak does not take as grommunio Web sends them: that can be the cause. Use a client whose id has none of these characters` | A client with such an id is never accepted. Use another client |
| `Keycloak does not accept client '<client>' without a secret (HTTP 401): KEYCLOAK_CLIENT_SECRET is empty, which fits only a public client that the realm knows and has enabled` | `KEYCLOAK_CLIENT_SECRET` is empty, and the client is not a public client of the realm: it does not exist yet, it is disabled, or it has a secret. Import the client, or set its secret |
| `Keycloak does not accept client '<client>' with the configured secret at its token address (HTTP 401); its token introspection answers HTTP <code>` | As for a secret that is another one |
| `the token address of realm <realm> at <KEYCLOAK_URL> answers HTTP <code> (<error>) to client '<client>'`, with `; its token introspection answers HTTP <code>` at its end where the client has a secret | The server answered the question about the client with neither yes nor no. Look at the log of the server |
| `<KEYCLOAK_URL> is not reachable from inside gromox-core (<reason>); grommunio Web's sign-in needs it` | The request about the client failed; the reason is the message of the failed connection |

The other causes (a file that cannot be written, the settings of
`keycloak-watch`, a look that is not completed yet) are those of the bundled
Keycloak, see
[grommunio Web still shows its password form](#grommunio-web-still-shows-its-password-form).

### Switching it off

Set `ENABLE_KEYCLOAK=false` in `var.local.env` and run `docker compose up -d`.
gromox-core logs `Keycloak sign-in: off`, grommunio Web shows its password
form again, and gromox-core removes what the sign-in wrote. If it cannot
remove `/etc/gromox/keycloak.json` or the signing key, it logs an `ERROR`
line, see [Switching the sign-in off](#switching-the-sign-in-off).

One file can stay: on an installation that used `ENABLE_KEYCLOAK=true` with
an image from before `keycloak-watch` existed and is switched off before a
newer image ever ran with the sign-in on, `/etc/gromox/bearer_pubkey` is
left in place, as the earlier images left it. Nothing marks that file as
written by the sign-in, and a key that was put there by other means must not
disappear. As long as the file exists, gromox can accept tokens that are
signed with this key. To remove it:

```bash
docker exec gromox-core rm /etc/gromox/bearer_pubkey
```

### Helm chart

The Helm chart supports this mode with `features.keycloak.*` and the Secret
key `KEYCLOAK_CLIENT_SECRET`, see
[charts/grommunio/README.md](charts/grommunio/README.md). It does not contain
the bundled Keycloak.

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

The program `keycloak-watch` does not get into this state: supervisord
starts it again for as long as it takes, waiting one second longer after
every start that ends at once, and the health check of the container does
not count it (the variable `HEALTHCHECK_OPTIONAL` of the image names it).
`docker exec gromox-core supervisorctl restart keycloak-watch` starts it at
once.

### Files or Archive show a 502

The gromox-core nginx proxies `/files`, `/office` and `/archive` to the other containers; check that they are healthy (`docker compose ps`) and that `ENABLE_FILES`/`ENABLE_OFFICE`/`ENABLE_ARCHIVE` match in all containers (they share the same env files).

### Chat not starting

Chat only starts if `ENABLE_CHAT=true` and `CHAT_CONFIG` points to an existing config file:

```bash
docker exec gromox-core ls -la /etc/grommunio-chat/config.json
docker exec gromox-core supervisorctl status grommunio-chat
```

### Sign-in through Keycloak

For the bundled Keycloak see
[Troubleshooting the sign-in](#troubleshooting-the-sign-in): grommunio Web
still shows its password form, a sign-in goes round in circles or ends at a
502 page, and the log lines about mailboxes that authenticate against LDAP,
about the read-only account of Keycloak and about a new signing key. For a
Keycloak server operated elsewhere see
[Single sign-on with a Keycloak server operated elsewhere](#single-sign-on-with-a-keycloak-server-operated-elsewhere).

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
├── common/                         # Shared by the images: helpers, SSL setup, health check, certificate watch, check of the Keycloak settings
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
│   ├── scripts/keycloak-watch.sh   # Sign-in through Keycloak: activation, signing key (supervised program)
│   ├── scripts/keycloak-accept-key # Accepts the signing key of a replaced Keycloak database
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
├── gromox-keycloak/                # Optional: Keycloak for single sign-on (profile "keycloak")
│   ├── Dockerfile
│   ├── README.md                   # The image: start, variables, realm setup, health check
│   ├── sysusers.conf
│   ├── build.conf                  # Build options of Keycloak
│   ├── docker-entrypoint.sh        # Startup: settings → configuration files → DB wait → realm setup → Keycloak
│   ├── realm-setup.sh              # Realm settings, applied on every start
│   └── healthcheck.sh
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
3. **configure.sh** (re)generates all configuration derived from the environment: nginx listeners and location blocks, postfix, gromox `*.cfg`, admin-api/admin-web configuration, PHP, cron jobs, the sign-in through Keycloak
4. **supervisord** starts as PID 1 and manages all long-running services

`gromox-keycloak` (profile `keycloak`) starts differently and has no supervisord: its entrypoint checks the settings, writes the configuration of Keycloak, waits for its database, starts Keycloak and applies the realm settings (see [gromox-keycloak/README.md](gromox-keycloak/README.md)). gromox-core does not wait for it: its program `keycloak-watch` switches grommunio Web over to Keycloak once Keycloak answers and the other conditions hold (see [Until the sign-in is activated](#until-the-sign-in-is-activated)).

## Maintainer

- [Grommunio Team](https://github.com/grommunio)
- [Open Circle](https://github.com/open-circle-ltd)
