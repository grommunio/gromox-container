# gromox-keycloak Container

Docker image with [Keycloak](https://www.keycloak.org/) as grommunio packages it (`grommunio-keycloak`: Keycloak, the grommunio user federation and the grommunio login theme), based on openSUSE Leap 16.1. It is the optional server behind single sign-on for grommunio Web. For how to switch the feature on, see the main [README.md](../README.md).

The container runs one service and keeps no state: everything Keycloak stores is in its own MariaDB database. Users and passwords stay in grommunio. Keycloak reads the users from the gromox database with a read-only account and verifies passwords through the PAM module of gromox (`pam_gromox.so`, part of the `gromox` package, which is installed for this module only; no gromox service runs here).

## How it is started

As the Compose service `gromox-keycloak` of the profile `keycloak`, together with its database `keycloak-db`. No port is published. gromox-core reaches the container on the container network:

| Port | Protocol | Purpose |
|------|----------|---------|
| 9080 | HTTP | Keycloak below `/auth`. Only gromox-core is meant to reach it; its web server publishes the parts of it that a sign-in needs. The port answers plain HTTP and trusts the forwarding headers of every peer, so it must never be published. |
| 9000 | HTTP | Health (`/auth/health/ready`, `/auth/health/live`) and metrics (`/auth/metrics`), without authentication. |

## Startup flow

```
docker-entrypoint.sh
  ├── environment            (keeps the variables listed below, drops everything else)
  ├── settings               (defaults and checks; an invalid setting ends the start with an ERROR line)
  ├── checks                 (identity, writable paths)
  ├── configuration files    (written on every start into /run/gromox-keycloak)
  ├── wait for ${KEYCLOAK_MYSQL_HOST}   (up to DB_WAIT_SECONDS, then exit 1)
  ├── look at ${MYSQL_HOST}  (the read-only account; only a WARNING when it cannot read its tables yet)
  ├── kc.sh bootstrap-admin  (creates or updates the database schema; service account for the realm setup of this start)
  ├── realm-setup.sh --loop  (background: applies the realm settings, then deletes that account)
  └── exec catatonit -- kc.sh start --optimized   (as groauth:gromox, with an environment without secrets)
```

The first start on an empty database creates the schema of Keycloak and takes about twice as long as later starts: in the order of 35 to 45 seconds instead of 15 to 20 until the container is healthy, where the container has two processor cores or more to itself. With one core it takes about a minute, with half a core more than two. The first start after an update of the image that brings a newer Keycloak updates the schema in the same step.

`docker stop` ends the container within a few seconds, with one exception: Keycloak completes the step that creates or updates its database schema before it follows a stop request, so a stop during the first start can take as long as the rest of that step. The step takes about half a minute with two processor cores or more, 40 seconds with one core and more than a minute with half a core. Give the container that time with room to spare (`stop_grace_period` in a Compose file, `--stop-timeout` of `docker run`; the examples below allow 180 seconds, and Docker's own default of 10 seconds is too short on any host). A running server stops within two seconds whatever the value. If it is killed while the schema is being created, the database can be left half-made, so that no later start can complete it (the log says so): remove the volume of `keycloak-db` (it holds nothing at that point) and start again.

The same step updates the schema of a database that is in use, after an update of the image that brings a newer Keycloak. A kill at that moment can leave the database in a state that no start accepts, and by then it holds your realm: make a backup of `keycloak-db` before such an update, and do not stop the container while the last line of its log says `creating the service account for the realm setup`.

Keycloak is built for its build options (`build.conf`) when the image is built and started with `--optimized`. A build option is therefore not a run-time setting.

## Environment variables

The container gets the same env files as the other containers. The entrypoint keeps only the variables below and drops everything else, including every `KC_*`, `KC_DB_*`, `JAVA_*` and `QUARKUS_*` variable: Keycloak is configured by the files the entrypoint writes, not by the environment.

| Variable | Default | Meaning |
|----------|---------|---------|
| `ENABLE_KEYCLOAK` | `false` | `bundled`: this server is used; the realm is set up. `false` or `true`: the server starts unused, without a realm for grommunio, and logs a WARNING. Anything else ends the start. |
| `FQDN` | | Name of the mail system; default of `KEYCLOAK_URL`. |
| `KEYCLOAK_URL` | `https://FQDN/auth/` | Public URL of Keycloak: `https://<name>/auth/`, no port. |
| `KEYCLOAK_REALM` | `grommunio` | Realm. Letters, digits, `_`, `-`; not `master`. Upper and lower case count: a name that differs from an existing realm in case only is refused by the realm setup. |
| `KEYCLOAK_CLIENT_ID` | `grommunio` | Client of grommunio Web. Letters, digits, `.`, `_`, `-`; not the name of a client that Keycloak creates in every realm (`account`, `admin-cli`, ...). A change of upper and lower case only renames the client. |
| `KEYCLOAK_CLIENT_SECRET` | | Secret of that client: at least 32 characters, none of them a plus sign or a percent sign (Keycloak does not take these two as grommunio Web sends them), for example from `openssl rand -hex 32`. Required. |
| `KEYCLOAK_HOST` | `gromox-keycloak` | Name under which gromox-core reaches this container. Not used here, but checked as gromox-core checks it: a value that is not a host name ends the start. |
| `KEYCLOAK_MYSQL_HOST` / `_USER` / `_PASS` / `_DB` | `keycloak-db` / `grokeycloak` / none / `grokeycloak` | Keycloak's own database; it must not be the gromox database (`MYSQL_DB` on the server of `MYSQL_HOST`), with which the container refuses to start. The password is required. |
| `MYSQL_HOST` / `MYSQL_DB` | `gromox-db` / `grommunio` | The gromox database. |
| `KEYCLOAK_GROMOX_MYSQL_USER` / `_PASS` | `grokeycloak_ro` / none | Read-only account on the gromox database. gromox-core creates it. The password is required. |
| `KEYCLOAK_ADMIN_CONSOLE` | `false` | `true`: keep a permanent administrator for the administration console (gromox-core publishes the console on the admin port). |
| `KEYCLOAK_ADMIN_USER` / `KEYCLOAK_ADMIN_PASS` | `admin` / none | That administrator. The password needs at least 16 characters and must not be a default value of `var.env`; otherwise the console stays off and an ERROR is logged at every start. |
| `ADMIN_URL` | `https://FQDN:8443` | Where a browser reaches the admin port (for the console). |
| `KEYCLOAK_HEAP` | Keycloak's default (`-Xms64m -Xmx512m`) | Memory options of Java, for example `-Xms128m -Xmx1g`. Nothing but memory options is accepted. With the default the container takes about 600 MiB. |
| `TIMEZONE` | UTC | Time zone of the log. |
| `DB_WAIT_SECONDS` | `120` | How long the start waits for Keycloak's database. |

`MYSQL_PASS`, `MYSQL_ROOT_PASS` and the passwords of the other containers are not used and are dropped with the rest.

Names and passwords of the two database accounts may hold any printable character, also quotes, backslashes, `$`, `#`, `=`, `%`, blanks inside and characters beyond ASCII. Not possible, and refused at start with an ERROR line: control characters (tab, line break), a blank at the beginning or at the end, and text that is not valid UTF-8. How a value has to be written in an env file is a matter of Docker Compose (see the comment at the top of `var.env`).

## Writable paths

Everything else in the image is read at run time only, so the root file system can be read-only.

| Path | Content |
|------|---------|
| `/run/gromox-keycloak` | Configuration files of this start (`keycloak.conf`, `grommunio.properties`, `mysql_adaptor.cfg`, `gromox.cfg`, mode 0640) and the marker of the realm setup. The fixed paths below `/etc/grommunio-keycloak` and `/etc/gromox` are links into it. Emptied on every start. |
| `/opt/grommunio-keycloak/data` | Keycloak's transaction log and temporary data. |
| `/tmp` | Temporary files of Java. |

None of them needs to allow program execution (`noexec` is fine) and none needs to outlive the container: use a tmpfs for each. Do not mount anything over `/etc/grommunio-keycloak` or `/etc/gromox`.

## Start modes

**As root** (what the Compose file does). The entrypoint writes the configuration as root, then drops to `groauth:gromox` (495:490) for everything of Keycloak. It needs the capabilities `CHOWN`, `SETUID` and `SETGID` and no others:

```
docker run --read-only --stop-timeout 180 \
  --tmpfs /run/gromox-keycloak --tmpfs /opt/grommunio-keycloak/data:uid=495,gid=490,mode=0750 --tmpfs /tmp \
  --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges ...
```

**As the Keycloak user**, without any capability:

```
docker run --user 495:490 --read-only --stop-timeout 180 \
  --tmpfs /run/gromox-keycloak:uid=495,gid=490,mode=0750 \
  --tmpfs /opt/grommunio-keycloak/data:uid=495,gid=490,mode=0750 --tmpfs /tmp \
  --cap-drop ALL --security-opt no-new-privileges ...
```

In both modes the entrypoint must be the first process of the container. Do not put an init process in front of it (`init: true`, `docker run --init`): it would keep the environment of the container, passwords included, for as long as the container runs, and in a container that starts as root with the capabilities above it could not pass a stop request on to Keycloak (the stop would end in a kill). The entrypoint replaces itself with `catatonit`, which reaps and forwards signals.

## Health

```bash
docker exec gromox-keycloak /home/healthcheck.sh            # ready AND the realm setup of this start has succeeded
docker exec gromox-keycloak /home/healthcheck.sh --ready    # Keycloak is initialised and reaches its database
docker exec gromox-keycloak /home/healthcheck.sh --live     # the process answers, whatever the database does
```

A failed check prints one line that names it. "Not healthy" while `--ready` succeeds means that the realm setup has not succeeded yet; the container log names the cause, and the setup is repeated every 15 seconds. One cause does not go away by itself: `cannot log in to realm master (HTTP 401 ...)` means that Keycloak no longer knows the service account of this start (somebody removed it, or a later start on the same database did). Start the container again.

## Realm setup

`realm-setup.sh` asserts the realm settings on every start of the container, through the administration API on `127.0.0.1:9080`. It logs one `CHANGED:` line per change, with the old and the new value, and a final count; a start that finds everything in place logs `0 change(s)`. Its access is a service account in realm `master` (`grommunio-setup-<start time>-<random>`) that the entrypoint creates for this start and that the setup deletes when it is done, together with what an interrupted start may have left behind. Keycloak logs a WARN line about this temporary account for every step of the setup, about ten per start (`Client 'grommunio-setup-...' ... has 'Full scope allowed' switch enabled`); they are expected.

When the setup has to create the realm, it logs a WARNING: the realm then has a new signing key, and unless this is the first start, the Keycloak database was lost. A changed `KEYCLOAK_REALM` has the same effect: a new realm is created, and the realm of the former name stays as it is (enabled, with its client and with what Keycloak stored for its users) until an administrator removes it.

### What is enforced

These settings are put back at every start. A change made in the administration console holds until then.

| Where | What |
|-------|------|
| Realm | Enabled. No self-registration, no password reset and no change of the user name through Keycloak. Addresses have to be verified (`verifyEmail`; users of grommunio always count as verified). No "remember me". Brute force detection on, never with a permanent lock. `sslRequired=external`. Organizations and SCIM off. |
| User profile | Given name and surname are not required. User name, address and names can be edited by administrators only. No attributes beyond the ones of the profile. |
| Required actions | `UPDATE_PASSWORD`, `UPDATE_EMAIL`, `UPDATE_PROFILE`, `VERIFY_PROFILE` and `delete_account` are disabled: passwords, addresses and names live in grommunio. `VERIFY_EMAIL`, `CONFIGURE_TOTP` and the WebAuthn actions are left alone, so a second factor can be required. |
| User federation `grommunio` | Exists and is enabled. The cache policy is never `NO_CACHE` (replaced by `MAX_LIFESPAN`, 10 minutes); every other policy is kept. The component is never deleted: what Keycloak stores for the users (second factors) would go with it. |
| Default roles | Without `offline_access`. |
| Client of grommunio Web | Confidential, authorization code flow only, redirect URI exactly `https://<name>/web`, no web origins, no post-logout redirect URIs, access tokens of 300 seconds, default client scope `basic`, no optional client scopes, the secret of `KEYCLOAK_CLIENT_SECRET`, and two protocol mappers: the client as audience, and the claim `email` (see below). |
| Other clients | `admin-cli` without direct access grants. `account` and `account-console` disabled: Keycloak's account console is not available (its address answers 404). `security-admin-console` disabled: the realm has no administrators of its own, it is administered from realm `master`, whose administration console is another client. A client that the setup created under an earlier `KEYCLOAK_CLIENT_ID` is disabled, not deleted. |
| Realm `master` | Brute force detection on, never with a permanent lock; no self-registration. The administration console: see below. |

While the client `account` is disabled, Keycloak adds a client named `_system` to the realm at the first sign-out and logs one WARN line about it (`Client 'account' not available. Creating system client '_system' for system operations`). Keycloak uses it for its own sign-out page. It is a confidential client without redirect URIs, client scopes, direct access grants or a service account, so nobody can sign in through it; the setup leaves it alone.

### What is set once

Applied only when the setup creates the realm, and yours to change afterwards: the thresholds of the brute force detection (10 failures; a lock of 60 seconds that grows to 5 minutes at most), the login theme `grommunio`, and the cache lifetime of the user federation (10 minutes). The session lifetimes are Keycloak's defaults (30 minutes without activity, 10 hours at most); while the realm exceeds them, the setup logs a WARNING at every start.

### The realm is for the users of grommunio only

gromox opens the mailbox that a token of this realm names in its claim `email`, whichever client of the realm the token was issued for, and it accepts the primary address, an alias and an alternative name of a mailbox there. The client of grommunio Web takes this claim from the **user name** of the account, not from its address field. For a user of grommunio the user name is the primary address of the mailbox, and nobody can change it in Keycloak; an address field, in contrast, can be written in Keycloak. Through this client, an account of another origin whose address is somebody's alias therefore gets a token that names its own user name, and gromox opens no mailbox for it. A client with the client scope `email` takes the claim from the address field instead. `account`, `account-console` and `security-admin-console`, which Keycloak creates in every realm, are public clients with that scope: this is why the setup disables them. A client that is added by hand gets that scope by default.

What remains: an account whose user name is the address, an alias or an alternative name of a mailbox opens that mailbox. Keycloak refuses to create an account under the primary address of a mailbox, but it does not know aliases and alternative names. So whoever can create accounts in this realm can open mailboxes. That the realm verifies addresses does not change this: the claim is the user name, which nothing verifies, and an account without an address signs in without any verification. Do not create accounts by hand in it, and do not add clients, identity providers or other user storage; the setup logs a WARNING at every start while the realm has an identity provider or another user storage. An account of the realm without a mailbox cannot use grommunio Web (the browser is sent back and forth between grommunio Web and Keycloak).

A mailbox that is suspended in grommunio is closed at once: gromox refuses its password (also on the login page of Keycloak) and every token that names it, so a session of grommunio Web ends with its next request. Keycloak itself does not learn of the suspension. The user federation reports the user as enabled, so a session that Keycloak has for the user stays until it ends on its own (30 minutes without activity, 10 hours at most), and Keycloak keeps issuing tokens for it, which gromox refuses. To end such a session at once, sign the user out in the administration console. A changed name of a user reaches Keycloak when the cached user expires, 10 minutes later at most.

### Administration console

With `KEYCLOAK_ADMIN_CONSOLE=true` the setup keeps an administrator named `KEYCLOAK_ADMIN_USER` in realm `master`, with the role `admin`, and sets the realm attribute `frontendUrl` to `<ADMIN_URL>/auth`, so that the pages of realm `master` use the address of the admin port. Whoever signs in with this account can sign in as every user of the mail system.

The password of `KEYCLOAK_ADMIN_PASS` is written at every start (the log says `console administrator <name>: password applied`). A password that was changed in the console is replaced at the next start: change it in the environment. If Keycloak refuses the password (a password policy of realm `master`), an ERROR is logged at every start and the account keeps the password it has.

The account that the setup created carries the role `managed-by-realm-setup`. With `KEYCLOAK_ADMIN_CONSOLE=false`, or with console settings that the container does not accept (for example a password of fewer than 16 characters; the log has an ERROR line for each), the setup disables that account and removes `frontendUrl`; with another `KEYCLOAK_ADMIN_USER` it disables the account of the former name. An account of that name which existed before is taken over, not replaced: it is enabled if it was disabled, gets the role `admin` and the password, and it is not disabled later. One kind of account is treated as the setup's own: an account of that name that is disabled and has no password, which is what a start leaves behind that ended while it created the account.

## Operations

```bash
# Log of the entrypoint, the realm setup and Keycloak
docker logs gromox-keycloak

# What the entrypoint wrote (the files hold passwords)
docker exec gromox-keycloak ls -l /run/gromox-keycloak

# Recovery: a temporary administrator of realm master, when no other administrator can sign in.
# Keycloak asks for the password twice. The command starts a second Java process for about ten
# seconds (about 500 MiB of memory on top). Delete the account when it is no longer needed.
docker exec -it -u 495:490 gromox-keycloak \
  /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/opt/grommunio-keycloak LANG=C.UTF-8 \
  /opt/grommunio-keycloak/bin/kc.sh --config-file /etc/grommunio-keycloak/keycloak.conf \
  bootstrap-admin user --optimized --http-management-port=9001 --username recovery
```

The realm setup does not touch an account created this way, unless it has the name of `KEYCLOAK_ADMIN_USER` while the administration console is on (it then gets that password). To use it, the administration console has to be reachable (`KEYCLOAK_ADMIN_CONSOLE=true`).
