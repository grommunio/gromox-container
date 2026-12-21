# gromox-core Container

Docker image for the core [grommunio](https://grommunio.com/) groupware services, based on openSUSE Leap 16.1 with supervisord.

## Services

| Service | Binary | Port (internal) | Description |
|---------|--------|-----------------|-------------|
| nginx | `/usr/sbin/nginx` | 8081, 8443, 8080, 9443 | Reverse proxy for all web services |
| postfix | `/usr/lib/postfix/bin/master` | 2525, 2587, 2465 | Mail transport agent |
| gromox-http | `/usr/libexec/gromox/http` | 10080, 10443 | HTTP/MAPI/AutoDiscover |
| gromox-imap | `/usr/libexec/gromox/imap` | 2143, 2993 | IMAP |
| gromox-pop3 | `/usr/libexec/gromox/pop3` | 2110, 2995 | POP3 |
| gromox-delivery | `/usr/libexec/gromox/delivery` | | Local mail delivery |
| gromox-delivery-queue | `/usr/libexec/gromox/delivery-queue` | 24 | Delivery queue (internal) |
| gromox-zcore | `/usr/libexec/gromox/zcore` | | MAPI core services |
| gromox-istore | `/usr/libexec/gromox/istore` | 5000 | Information store (exmdb, internal) |
| gromox-midb | `/usr/libexec/gromox/midb` | | Message index database |
| gromox-event | `/usr/libexec/gromox/event` | | Event notifications |
| grommunio-admin-api | `/usr/sbin/uwsgi` | unix socket | Admin REST API (runs as grommunio:nginx) |
| grommunio-antispam | `/usr/bin/rspamd` | 11332-11334 | Spam filtering |
| grommunio-chat | `/usr/bin/grommunio-chat` | 8065 | Mattermost messaging (optional) |
| php-fpm | `/usr/sbin/php-fpm` | unix sockets | PHP FastCGI |
| redis | `/usr/sbin/redis-server` | 6379 | Cache |
| saslauthd | `/usr/sbin/saslauthd` | unix socket | SMTP auth |
| crond | `/usr/sbin/cron` | | Cron scheduler |

`supervisorctl status` also lists the program `keycloak-watch`. It belongs to
the sign-in of grommunio Web through Keycloak, runs only with
`ENABLE_KEYCLOAK=true` or `bundled` and is shown as `STOPPED` otherwise. The
health check of the container does not count it in either case, see
[Keycloak sign-in](#keycloak-sign-in).

## Port Mapping (host:container)

| Host | Container | Service |
|------|-----------|---------|
| 25 | 2525 | SMTP |
| 80 | 8081 | HTTP redirect / Let's Encrypt |
| 443 | 8443 | HTTPS (webmail, sync, DAV, files, office, archive) |
| 465 | 2465 | SMTPS |
| 587 | 2587 | Submission |
| 993 | 2993 | IMAPS |
| 995 | 2995 | POP3S |
| 143 | 2143 | IMAP (STARTTLS) |
| 110 | 2110 | POP3 (STARTTLS) |
| 8443 | 9443 | Admin Web UI |

## Startup Flow

```
docker-entrypoint.sh
  ├── environment defaults, timezone
  ├── runtime directories    (systemd-tmpfiles --create: /run/gromox, /run/grommunio, /run/php-fpm, ...)
  ├── wait for ${MYSQL_HOST}
  ├── scripts/db.sh          (once: create gromox database schema)
  ├── entrypoint.sh          (once: certificate, admin password, chat database + admin account)
  ├── configure.sh           (every start: nginx, postfix, gromox *.cfg, admin-api, PHP, cron, keycloak, chat web client)
  │                          runs before entrypoint.sh and again after it on the first start
  └── exec supervisord       (PID 1)
```

"Once" is controlled by the marker files `/etc/gromox/.setup/{db_done,entry_done}`
on the `gromox_config` volume; `FORCE_RECONFIG=true` removes `entry_done` (the
database initialisation is never repeated automatically; `CLEAR_DBS` only
applies while `db_done` is absent, i.e. on a fresh `gromox_config` volume).

## Scheduled jobs (cron)

| Schedule | Job |
|----------|-----|
| `INDEX_SCHEDULE` (default every 15 min) | `grommunio-index -Aq` as groindex:groweb (webmail full-text search indexes) |
| every 15 min | grommunio-web session cleanup |
| daily 03:30 | `gromox-mbop` purge of soft-deleted items and orphaned data files |
| daily 04:40 | `grommunio-spam-run.sh` (rspamd learning) |
| every 12 h | `certbot renew` (only with `SSL_INSTALL_TYPE=2`) |

## Keycloak sign-in

`ENABLE_KEYCLOAK` selects how users sign in to grommunio Web. Only this
browser sign-in changes: the image writes no setting of gromox, of grommunio
Sync or of a mail protocol for it, so mail clients keep the mailbox password.
How to use the feature is described in the main README:
[Single sign-on with the bundled Keycloak](../README.md#single-sign-on-with-the-bundled-keycloak)
and
[Single sign-on with a Keycloak server operated elsewhere](../README.md#single-sign-on-with-a-keycloak-server-operated-elsewhere).
What `configure.sh` does at every start:

| `ENABLE_KEYCLOAK` | At every start |
|-------------------|----------------|
| `false` (default) | grommunio Web uses its password login. What the sign-in wrote is removed (the files below), `keycloak-watch` is not started, and the log says `Keycloak sign-in: off`. A file `/etc/gromox/bearer_pubkey` that the sign-in did not write is left as it is. When `/etc/gromox/keycloak.json` or the signing key of the sign-in cannot be removed, the log has a line that begins with `ERROR: Keycloak sign-in: off, but`: while `keycloak.json` exists, grommunio Web accepts no password, and while `bearer_pubkey` exists, gromox accepts the tokens that Keycloak signs |
| `true` | Sign-in through a Keycloak server that is operated elsewhere (`KEYCLOAK_URL`, `KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID`, and `KEYCLOAK_CLIENT_SECRET` unless the client is a public client). The settings are checked, the client definition `/etc/gromox/oidc-import.json` is written for that server, the server is looked at once, and `keycloak-watch` is started |
| `bundled` | Sign-in through the Keycloak container of this project (`KEYCLOAK_HOST`, port 9080). The settings are checked, the mailboxes that authenticate against LDAP are counted, the read-only account of Keycloak on the gromox database is created or updated as database root (`MYSQL_ROOT_PASS`), the web server files are written that publish below `/auth/` what a sign-in needs (with `KEYCLOAK_ADMIN_CONSOLE=true` also the administration console, on the admin port), Keycloak is looked at once, and `keycloak-watch` is started. A name in `KEYCLOAK_GROMOX_MYSQL_USER` that is in use for something else is refused before anything is sent to the database, and rights of the account beyond reading its eight tables are reported with a `WARNING`. With `SSL_INSTALL_TYPE=0`, a certificate of the built-in CA that does not name `FQDN` is issued again; the certificate and the key that were in place come back when that fails |

Nothing of this ends the start of the container. A setting that cannot be
used is logged as an `ERROR:` line, and the look at Keycloak is limited to a
few seconds: gromox-core never waits for Keycloak.

With `true` and `bundled`, grommunio Web keeps its password login until the
sign-in is activated: Keycloak answers with the signing key of the realm and
accepts the client (with its secret, or with `true` a public client without
one). With `bundled`, in addition, no mailbox authenticates against LDAP (or
`KEYCLOAK_LDAP_USERS=allow` is set), the read-only account of Keycloak on
the gromox database is in place, and the public address
`https://<FQDN>/auth/` answers from inside this container with a discovery
document of the realm that names `https://<FQDN>/auth/realms/<realm>` as the
issuer and with a key list that names the signing key of the realm.
The log then has a line with
`keycloak-watch: Keycloak sign-in activated:`. From the activation on
grommunio Web accepts no password until `ENABLE_KEYCLOAK=false`, also while
Keycloak does not answer.

### Files

| File | Content |
|------|---------|
| `/etc/gromox/keycloak.json` | Client settings of grommunio Web. While the file exists, grommunio Web sends browsers to Keycloak and accepts no password |
| `/etc/gromox/bearer_pubkey` | Signing key of the realm: gromox accepts the tokens that are signed with it. `/etc/gromox/bearer_pubkey.origin` notes where the key was fetched from. While the sign-in is switched on and not activated, a start removes a key file that an earlier configuration left and logs `/etc/gromox/bearer_pubkey of an earlier configuration removed`, or `ERROR: /etc/gromox/bearer_pubkey of an earlier configuration could not be removed` |
| `/etc/gromox/keycloak.active` | Marker: the sign-in has been activated |
| `/etc/gromox/keycloak.accept-key` | Fingerprint that `keycloak-accept-key` left, until `keycloak-watch` has dealt with it |
| `/etc/gromox/oidc-import.json` | `true` only: definition of the client of grommunio Web, to import into the Keycloak server. It holds no secret |
| `/run/gromox-keycloak/settings.json` | Settings for `keycloak-watch`, among them the client secret. Written at every start, not on a volume. The other files of that directory are notes of `keycloak-watch`: what it reported last, and when it last asked Keycloak about the client and looked at the public address |
| `/etc/grommunio-common/nginx/locations.d/grommunio-keycloak.conf`, `/etc/grommunio-common/nginx/keycloak-proxy.inc`, `/etc/nginx/conf.d/00-grommunio-keycloak.conf` | `bundled` only: the web server files for `/auth/` |
| `/etc/grommunio-admin-common/nginx.d/grommunio-keycloak.conf` | `bundled` with `KEYCLOAK_ADMIN_CONSOLE=true`: the administration console of Keycloak on the admin port |
| `/etc/grommunio-common/ssl/server-bundle.pem.keep`, `/etc/grommunio-common/ssl/server.key.keep` | `bundled` with `SSL_INSTALL_TYPE=0`: the certificate and the key that were in place, kept while a certificate is issued for a changed `FQDN`. A start puts them back when the start before it was ended half-way |

The files below `/etc/gromox` are on the volume `gromox_config`, so the
activation and the key outlast a new container. A directory in the place of
`keycloak.json`, `bearer_pubkey` or `bearer_pubkey.origin` is left as it is,
and the log names it, for example
`could not write /etc/gromox/keycloak.json: /etc/gromox/keycloak.json is a directory`. A
directory in the place of one of the four web server files is removed with
what it holds, unless something is mounted in it; the log then has
`WARNING: <file> was a directory and has been removed with what it held: it is the place of a web server file of Keycloak`.

### keycloak-watch

The supervised program `keycloak-watch` (`/home/scripts/keycloak-watch.sh`)
looks at Keycloak every 15 seconds until the sign-in is activated, and once a
minute afterwards (every 15 seconds while Keycloak does not answer or
presents a signing key that is not taken over). It activates
the sign-in, takes over a new signing key of the realm and reports a Keycloak
that does not answer. After the activation it asks Keycloak about the client
of grommunio Web when it starts, after an outage of Keycloak and after a new
key, and a server operated elsewhere also one hour after that server last
accepted the client. With `bundled` it looks at the public address (the
issuer that the discovery document names, and the key list) after a start
of the container, right after an outage and once an hour.

The program does not exit because of Keycloak, and the health of the
container does not depend on it. supervisord starts it only with
`ENABLE_KEYCLOAK=true` or `bundled`. It never gives the program up
(`startretries=1000000`): it starts it again for as long as it takes,
waiting one second longer after every start that ends at once. And
`healthcheck.sh` does not count the programs that `HEALTHCHECK_OPTIONAL`
names, which is `keycloak-watch` in this image: one of them that is not
running is printed as `not counted (HEALTHCHECK_OPTIONAL): ...` and does
not change the status.

Its lines carry `keycloak-watch:` after the date and the time and are in the
container log (`docker compose logs gromox-core`); what the running program
writes is also in `/var/log/supervisor-keycloak-watch.log`. A line is written
when its text changes and again after an hour, not at every look.

### keycloak-accept-key

For the bundled Keycloak. When the realm presents a signing key that it did
not have before and no longer lists the stored one, the Keycloak database
was replaced or emptied, or the previous key was removed from the realm or
disabled there. `keycloak-watch` then keeps the stored key, nobody
can sign in to grommunio Web, and the log names the new key and this
command:

```bash
docker exec gromox-core /home/scripts/keycloak-accept-key <fingerprint>
```

`<fingerprint>` stands for the 16 hexadecimal digits that the log line names.
The command leaves the fingerprint in `/etc/gromox/keycloak.accept-key`;
`keycloak-watch` takes exactly that key over with its next look at Keycloak
and removes the file.

| Answer of the command | Exit status |
|-----------------------|-------------|
| `Key <fingerprint> noted. keycloak-watch takes it over with its next look at Keycloak (within 15 seconds) ...`, then `Key <fingerprint> is in use: grommunio Web signs in through Keycloak again.` | 0 |
| `Key <fingerprint> is the stored key already.` | 0 |
| `Not taken over: the realm presents another key than <fingerprint> (docker logs gromox-core names it).` | 1 |
| `Not taken over yet: Keycloak does not answer, or keycloak-watch is not running. The key is taken over once Keycloak presents it (docker logs gromox-core).` | 1 |
| `The sign-in through Keycloak is not activated: there is no stored key to replace.` | 1 |
| `Cannot write /etc/gromox/keycloak.accept-key: it is a directory.` | 1 |
| `Cannot write /etc/gromox/keycloak.accept-key.` | 1 |
| `usage: keycloak-accept-key FINGERPRINT   (the 16 hexadecimal digits that the log of keycloak-watch names)` | 2 |

## Environment Variables

See the main [README.md](../README.md) for the complete environment variable reference.

## Operations

```bash
# Service status
docker exec gromox-core supervisorctl status

# Restart a service
docker exec gromox-core supervisorctl restart nginx

# View logs
docker exec gromox-core cat /var/log/supervisor-nginx.log
docker exec gromox-core tail -f /var/log/supervisor-postfix-err.log

# Re-run the one-time initialisation
docker exec gromox-core rm -f /etc/gromox/.setup/entry_done
docker compose restart gromox-core

# Sign-in through Keycloak: state and messages
docker compose logs gromox-core | grep -E "Keycloak sign-in|keycloak-watch"
docker exec gromox-core supervisorctl status keycloak-watch
```
