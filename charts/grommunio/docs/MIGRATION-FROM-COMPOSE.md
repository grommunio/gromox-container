# Migrating from docker-compose

The containers are the same; the data lives in the same paths. Migration is
a copy of the named volumes into the chart's PVCs plus the database dumps.

## 1. Values

Translate `var.env` / `var.local.env`:

| var.env | values.yaml |
|---|---|
| `FQDN`, `DOMAIN`, `TIMEZONE`, `RELAYHOST`, `MESSAGE_SIZE_LIMIT`, `INDEX_SCHEDULE`, `X500` | `grommunio.*` (`messageSizeLimit` for `MESSAGE_SIZE_LIMIT`) |
| `ISTORE_STANDALONE` and other variables that have no value of their own | `core.extraEnv` (one container) or `grommunio.extraEnv` (all three) |
| `ENABLE_CHAT/FILES/OFFICE/ARCHIVE`, `ARCHIVE_*`, `ENABLE_KEYCLOAK`, `KEYCLOAK_*` | `features.*` (`ENABLE_KEYCLOAK=true` only; for `bundled` see below) |
| `ADMIN_PASS`, `*_ADMIN_PASS`, `*_MYSQL_PASS`, `KEYCLOAK_CLIENT_SECRET` | `secrets.values.*` or `secrets.existingSecret` (use the OLD passwords: they are stored in the databases) |
| `*_MYSQL_HOST/USER/DB` | bundled MariaDB (`externalDatabase.<comp>.database/user` for the names) or `externalDatabase.*` |
| `SSL_INSTALL_TYPE=0/2/3`, `SSL_BUNDLE`, `SSL_KEY` | `tls.mode` (`existingSecret` with your current certificate, or `certManager`) |
| `TRUSTED_PROXIES` | `network.trustedProxyCIDRs` |

Also copy the Office JWT secret so existing Files <-> Office links keep working:
`docker exec gromox-office cat /var/lib/grommunio-office/.jwt_secret` -> `secrets.values.OFFICE_JWT_SECRET`.

`secrets.values.ADMIN_PASS` needs at least 6 characters: the chart refuses a
shorter one, also when it is the old password. Choose a new one in that case
and, after step 6, set it for the `admin` user as well (UPGRADING.md,
"Changing passwords"): `helm test` logs in to the admin API with the value of
the Secret.

The chart contains no Keycloak server: the bundled Keycloak of the
docker-compose deployment (`ENABLE_KEYCLOAK=bundled`, Compose profile
`keycloak`) cannot be taken along as it is. `features.keycloak.enabled` is
`true` or `false` and stands for a Keycloak server that you operate. The
service `keycloak-db`, its volume `keycloak_mysql_data` and the variables
that only the bundled Keycloak uses have no counterpart in the chart. If the
compose installation uses the bundled Keycloak:

1. Switch the sign-in off there before step 2: set `ENABLE_KEYCLOAK=false`
   in `var.local.env` and run `docker compose up -d`. gromox-core then
   removes what the sign-in wrote to `/etc/gromox`, among it the marker of
   the activation, so that step 5 does not copy it, and grommunio Web uses
   its password login again. Its log then has the line
   `Keycloak sign-in: off`. A line that begins with
   `ERROR: Keycloak sign-in: off, but` names a file that gromox-core could
   not remove: remove it before you go on (README of the image repository,
   "Switching the sign-in off").
2. Migrate with `features.keycloak.enabled: false`. Users, passwords and
   mailboxes are in grommunio and are not affected. What existed only in the
   bundled Keycloak is not migrated: second factors, sessions and settings
   made in its administration console.
3. To use single sign-on on Kubernetes, set up a Keycloak server of your own
   and name it in `features.keycloak.*` and
   `secrets.values.KEYCLOAK_CLIENT_SECRET` (README of the image repository,
   "Single sign-on with a Keycloak server operated elsewhere").

## 2. Stop the compose stack and dump the databases

```bash
docker compose stop gromox-core gromox-archive gromox-office
for db in gromox-db chat-db files-db office-db archive-db; do
  docker exec $db sh -c 'mariadb-dump --single-transaction -uroot -p"$MARIADB_ROOT_PASSWORD" "$MARIADB_DATABASE"' > $db.sql \
    && tail -n 1 $db.sql | grep -q '^-- Dump completed' \
    && gzip -f $db.sql || echo "DUMP OF $db FAILED: $db.sql.gz was not written"
done
```

A dump is compressed only when it is complete. A line with `FAILED` names a
database whose dump failed (the incomplete `.sql` file is left, and a
`.sql.gz` file of an earlier run is not replaced): find the cause and repeat
the step before you go on.

## 3. Install the chart, then stop the application pods

```bash
helm install grommunio ... -f my-values.yaml --wait --timeout 25m
kubectl -n grommunio scale statefulset grommunio-core grommunio-archive grommunio-office --replicas=0
```

The first start creates the PVCs and empty databases; their content is replaced below.

## 4. Import the databases

```bash
for db in grommunio grochat grofiles groffice groarchive; do
  zcat <dump for $db>.sql.gz | kubectl -n grommunio exec -i grommunio-mariadb-0 -- \
    sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" '"$db"
done
```

## 5. Copy the volumes

Start a helper pod that mounts the target PVC (the core image works) and
stream each docker volume into the matching path:

| compose volume | PVC | path in the helper pod |
|---|---|---|
| `gromox` | `data-grommunio-core-0` | `/` of the PVC (mounted at `/var/lib/gromox`) |
| `gromox_config` | `config-grommunio-core-0` | `etc-gromox/` |
| `grommunio_admin_config` | `config-grommunio-core-0` | `admin-api-config/` |
| `grommunio_admin_license` | `config-grommunio-core-0` | `license/` |
| `grommunio_chat_config` | `config-grommunio-core-0` | `chat-config/` |
| `grommunio_admin_api` | `state-grommunio-core-0` | `admin-api-data/` |
| `grommunio_antispam` | `state-grommunio-core-0` | `antispam/` |
| `grommunio_dav` | `state-grommunio-core-0` | `dav/` |
| `grommunio_web` | `state-grommunio-core-0` | `web/` |
| `grommunio_chat_data` | `state-grommunio-core-0` | `chat-data/` |
| `redis_data` | `state-grommunio-core-0` | `redis/` |
| `postfix_spool` | `state-grommunio-core-0` | `postfix-spool/` |
| `archive_data` | `data-grommunio-archive-0` | `/` (includes `grommunio-archive.key`) |
| `files_data` | `files-grommunio-office-0` | `/` |

Example for one volume:

```bash
kubectl -n grommunio run copy --image=container.grommunio.com/community/gromox-core:<tag> --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"copy","image":"container.grommunio.com/community/gromox-core:<tag>","command":["sleep","3600"],"volumeMounts":[{"name":"v","mountPath":"/target"}]}],"volumes":[{"name":"v","persistentVolumeClaim":{"claimName":"state-grommunio-core-0"}}]}}'
docker run --rm -v grommunio_grommunio_dav:/src:ro alpine tar -C /src -cf - . \
  | kubectl -n grommunio exec -i copy -- sh -c 'rm -rf /target/dav/* && tar -C /target/dav -xf -'
kubectl -n grommunio delete pod copy
```

`tar` preserves the numeric owners of the files. They fit when the compose
installation runs the same image build as the chart: update it to that build
before step 2. Do not copy `cert_data`, `gromox_letsencrypt`,
`opensuse_data`, `gromox_services` and `office_data` (working data of the
document server, which the chart keeps in an emptyDir; its JWT secret was
taken over in step 1).

## 6. Start

```bash
kubectl -n grommunio scale statefulset grommunio-core grommunio-archive grommunio-office --replicas=1
```

The `.setup` marker files on the config volume skip the one-time
initialisation; `configure.sh` re-applies the Kubernetes specific settings.
Update DNS (A/AAAA/MX) to the new address and run `helm test`.
