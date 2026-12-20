# Upgrading

A release has two versions, and `helm upgrade` changes either of them:

* The **chart version** (`--version`) describes the Kubernetes objects. A
  chart version belongs to one grommunio release, its `appVersion`
  (`2026.06.3` for chart 0.3.0), and runs the images of that release.
* The **image build**. The images of a release are rebuilt daily with the
  current packages and operating system updates. Every build has a tag of its
  own, `<appVersion>-<build>` (for example `2026.06.3-202612190110`; the
  build id is the UTC time of the build), and the release tag `<appVersion>`
  moves to the newest build. The MariaDB image is tagged `11.8` and
  `11.8-<build>` in the same way. The four images of one build carry the same
  build id.

The image tag of a chart version is the release tag of its `appVersion`. When
the next grommunio release is published, the tag of the previous release gets
no more rebuilds and may be removed later; a new chart version with the new
`appVersion` follows. A release that stays on the earlier chart version gets
no newer builds from then on, and nothing in the cluster reports that:
`helm test` still passes.
`helm show chart oci://container.grommunio.com/community/charts/grommunio`
prints the newest chart version and its `appVersion`.

Chart versioning: MINOR for a new grommunio release (`appVersion`) or new
values, MAJOR for breaking values changes; breaking changes are listed below.
A new image build needs no new chart version.

## Routine upgrade

```bash
# 1. dump the databases and wait for the dump (needs backup.enabled: true)
job=pre-upgrade-$(date +%s)
kubectl -n grommunio create job --from=cronjob/grommunio-backup "$job"
kubectl -n grommunio wait --for=condition=complete --timeout=30m "job/$job"

# 2. a new chart version, another image build (next section), or both
helm upgrade grommunio oci://container.grommunio.com/community/charts/grommunio --version <version> \
  -n grommunio -f my-values.yaml --wait --timeout 25m

# 3. check
helm test grommunio -n grommunio
```

`helm list -n grommunio` shows the chart version in use. The dump holds the
five databases; the mailboxes are files on the PVC `data-grommunio-core-0`.
Snapshot the volumes as well for a complete restore point (BACKUP.md). The
dump that `backup.initialDump` adds to every upgrade runs while the new pods
start: it is not a backup of the state before the upgrade.

The CronJob `grommunio-backup` exists only with `backup.enabled: true`, and
the default is `false`. If the release has no dumps yet, enable them first
(BACKUP.md) or dump the databases with your own tooling. To enable them, run
a separate `helm upgrade` with the chart version in use and no other change
of the values. Do not upgrade without a dump and snapshots of the volumes:
they are the way back.

## Updating the images

`helm upgrade` replaces a pod only when its pod template has changed. With
the same chart version and the same values it changes nothing and restarts
nothing, also when the registry has a newer build under the same tag. A
restarted pod does not reliably get the newer build either: with the default
`pullPolicy: IfNotPresent` a node keeps the build it pulled first, and a node
that does not have the image yet pulls the build the tag points to at that
time. With the default values the build therefore depends on the node and on
the time of the pull, and the pods of a release can run different builds.
Choose one of the following two ways.

### Pinning a build (recommended)

`global.imageBuild` selects one build for all four images (core, archive,
office, MariaDB): the chart then uses the tags `<appVersion>-<build>` and
`11.8-<build>`. The newest build of a release is the one its release tag
points to. Read the build id from the image labels, and check that the
registry has all four images of that build:

```bash
skopeo inspect --format '{{index .Labels "com.grommunio.build"}}' \
  docker://container.grommunio.com/community/gromox-core:2026.06.3
# prints the build id: 12 digits, the UTC time of the build

build=<build id>
for image in community/gromox-core:2026.06.3 community/gromox-archive:2026.06.3 \
             community/gromox-office:2026.06.3 community/mariadb:11.8; do
  skopeo inspect --format "{{.Digest}} $image-$build" docker://container.grommunio.com/$image-$build
done
```

Put the build id that the first command prints in place of `<build id>`. The
loop prints one line per image. Do not use a build for which it reports
an image as not found: a build can lack an image, use the previous build
then. Nothing else checks the build id. A StatefulSet stops its pod before
the new image is pulled, so a build that cannot be pulled stops the pods
until the value is corrected (see "Stuck rollouts"). The `db-sync` hook
catches that for the MariaDB image only: it runs this image before any pod
is replaced. When the image cannot be pulled, the hook does not complete,
and the upgrade fails without replacing a pod as soon as the time limit of
the hook (`dbSync.waitSeconds` plus five minutes) or the `--timeout` of helm
has passed. The hook is not part of a release with `dbSync.enabled: false`
or with an external database that the chart does not manage, and it catches
nothing when the MariaDB image has a tag or digest of its own.

With the supported edition the three gromox images are under `supported/`
instead of `community/` (`skopeo login container.grommunio.com` first).

```yaml
# my-values.yaml
global:
  imageBuild: "<build id>"
```

Then run the routine upgrade, with the chart version in use or a new one.
Every pod runs exactly this build on every node, and
`helm get values grommunio -n grommunio` shows the build in use.
`helm rollback` returns to the build of the previous revision if that
revision named a build as well (see "Rollback").

The registry removes old builds after a while. When a pinned build is gone, a
pod that is scheduled to a node without the image cannot start
(`ImagePullBackOff`), and there is no way back to that build. Move to a
current build regularly, or copy the builds you run into a registry of your
own (`skopeo copy --all`, then `global.imageRegistry`).

An image with its own `image.<component>.tag` or `image.<component>.digest`
is not affected by `global.imageBuild`; the notes that `helm install` and
`helm upgrade` print name such an image.

### Following the release tag

Leave `global.imageBuild` empty and let every pod start pull the build the
release tag names at that moment:

```yaml
# my-values.yaml
image:
  core:    { pullPolicy: Always }
  archive: { pullPolicy: Always }
  office:  { pullPolicy: Always }
  mariadb: { pullPolicy: Always }
```

To move to the current build, restart the pods:

```bash
kubectl -n grommunio rollout restart statefulset -l app.kubernetes.io/instance=grommunio
```

With `Always` a pod cannot start while the registry is unreachable, a pod
that starts again for any other reason (a crash, a node drain, an eviction)
moves to the newest build as well, at a time you did not choose and without
a backup, and `helm rollback` does not bring back an older build. The release
tag moves only until the next grommunio release is published (see the top of
this document).

### Which build is running

```bash
kubectl -n grommunio get pods -l app.kubernetes.io/instance=grommunio \
  -o custom-columns='POD:.metadata.name,IMAGE:.spec.containers[0].image,IMAGE-ID:.status.containerStatuses[0].imageID'
```

`IMAGE-ID` is the digest of the image the pod runs. Its label
`org.opencontainers.image.version` names the build:

```bash
skopeo inspect --format '{{index .Labels "org.opencontainers.image.version"}}' \
  docker://container.grommunio.com/community/gromox-core@sha256:<digest>
# prints the build tag: 2026.06.3-<build>
```

### MariaDB

The bundled MariaDB image (`community/mariadb`, the official MariaDB 11.8
image with the current operating system updates) is rebuilt together with
the other images and updated in the same two ways. A new build restarts the
database pod; the applications are without their database until it is Ready
again. Within MariaDB 11.8 a newer build does not run `mariadb-upgrade`.

## What happens during an upgrade

1. `pre-upgrade` hook `db-sync` makes sure the database users exist and carry
   the passwords of the chart Secret (bundled MariaDB, or external database with
   `externalDatabase.manage=true`). It never fails the upgrade on a database
   outage (`dbSync.waitSeconds`).
2. Each StatefulSet replaces its single pod when its template changed (image
   reference, environment, Secret checksum). A new chart version replaces
   only the pods whose template it changes; a rebuilt image under an unchanged
   tag replaces none. Downtime per pod: core 1-3 minutes, archive and office
   about a minute.
3. On start the containers re-apply their configuration from the environment
   (`configure.sh`) and bring the data up to date with the software of the
   image:
   * gromox: the Information Store (`gromox-istore`, with
     `schema_upgrade=host:<fqdn>`) upgrades the schema of the user database.
     A mailbox is upgraded when it is opened for the first time and is not
     available during that time.
   * Chat: the server migrates its database when it starts. The files of the
     web client on the chat volume are replaced by those of the image on
     every start; plugins are kept.
   * Files: `occ upgrade` runs before the services of the office pod start
     and counts against `office.probes.startup` (20 minutes by default). When
     it fails, the log says `ERROR: grommunio Files upgrade failed` with the
     cause and the pod becomes Ready all the same; Files does not work until
     the upgrade succeeds, which is tried again on every start.
   * Archive: schema changes of the archive package are applied to the
     existing database in the background, after the services have started.
     The pod is Ready without waiting for them. A change that rebuilds
     tables can take minutes on a large archive. A rebuild needs free space
     of about the size of the table on the volume of the archive database
     (`data-grommunio-mariadb-0` with the bundled MariaDB); without it the
     upgrade fails with `The table ... is full`. The upgrade gives up after
     two minutes of waiting for a lock that another transaction holds on a
     table; a schema change that another run of the upgrade still executes
     is waited for until it is done. A run that failed or was interrupted is
     repeated on the next start, and a run on a current schema changes
     nothing. Its log lines contain `schema-upgrade:`.
   * MariaDB: `MARIADB_AUTO_UPGRADE` upgrades the system tables when the
     MariaDB release series changes.

`helm test` reports a Files instance that needs a database upgrade or is in
maintenance mode, and a chat web client that refers to scripts the image does
not have. A `maintenance.clearDbs: true` that was left in the values does
nothing on an initialised deployment, but would drop the core database if
the pod were ever started with an empty config volume: the core container
warns about it on every start. Remove it.

## Stuck rollouts

A StatefulSet does not replace a pod that is not Ready (for example an image
that cannot be pulled). Fix the values, `helm upgrade`, then delete the broken
pod once:

```bash
kubectl -n grommunio delete pod grommunio-mariadb-0
```

## Rollback

Before a rollback to a revision of chart 0.2.0, read the last paragraph of
this section and its two items. Such a rollback can start a `gromox-core`
build older than `2026.11-202612172017`, which needs two commands directly
afterwards: until they have run, no mailbox can be opened.

`helm rollback grommunio <revision> -n grommunio --wait --timeout 25m`
restores the objects of that revision: chart version, configuration and
image references. It brings an earlier image back only when that revision
named a build (`global.imageBuild`, a build tag or a digest) and the build is
still in the registry or on the node. A revision that used the release tag
has no build to go back to: the tag names the newest build, and a node keeps
the one it has.

The data does not roll back. After an upgrade

* the gromox user database and every mailbox that has been opened since have
  the schema of the newer software,
* grommunio Files does not run on data of a newer Files version, not even
  of a newer patch level: the log of the office pod then says
  `ERROR: grommunio Files cannot start` with the message of Files
  ("Downgrading ... is not supported"), and nothing is changed. A build
  with a `2026.11-` build tag logs
  `WARNING: Files database <name> is populated but config.php is missing: not re-installing to avoid data loss. Restore /var/lib/grommunio-files/config/config.php or drop the database.`
  instead; the file is in place: do not drop the database,
* schema changes of the archive database stay, and so does an upgrade of the
  MariaDB system tables,
* a build with a `2026.11-` build tag does not replace the web client of
  grommunio Chat on the volume, so the volume keeps the client of the newer
  build. If that client differs from the one in the older build, the chat web
  interface does not load. `helm test` reports this only for a revision of
  chart 0.3.0 or later: the test of chart 0.2.0 does not check the web
  client.

To go back across such a change, the databases have to be restored from the
dump taken before the upgrade and the volumes from their snapshots before
the previous images start. BACKUP.md describes this for a new installation
("Restore into a new cluster"); plan and test the way back for your storage
before you upgrade. Everything that happened after the dump and the
snapshots is lost by that. A StatefulSet does not replace a pod that is not
Ready: after the rollback delete a failing pod once (see "Stuck rollouts").

Two groups of earlier `gromox-core` builds need a correction after they have
been started on volumes that a newer build has used. A rollback to a revision
of chart 0.2.0 runs such a build on a node that still has it under the tag
`2026.11` ("Which build is running" shows the build of a pod):

* A build older than `2026.11-202612172017` has no `gromox-istore` service
  (`kubectl -n grommunio exec grommunio-core-0 -- ls /etc/supervisor.d/`
  then lists no `gromox-istore.conf`), but finds the setting of the newer
  image in its configuration and then serves no mailbox: a login works, and
  no mailbox can be opened. Mail that arrives in this state is accepted and
  not delivered; it stays in `/var/lib/gromox/queue/save`, also after the
  following commands. Directly after starting such a build run
  `kubectl -n grommunio exec grommunio-core-0 -- sed -i 's/^istore_standalone=.*/istore_standalone=0/' /etc/gromox/gromox.cfg`
  and restart the pod (`kubectl -n grommunio delete pod grommunio-core-0`).
* A build from `2026.11-202612172017` on that still carries a `2026.11-`
  build tag has the numeric IDs of the accounts `grodav` and `grosync` the
  other way round than all other builds, and cannot write the files that
  those have left in `/var/lib/grommunio-dav`. After starting it run
  `kubectl -n grommunio exec grommunio-core-0 -- chown -R grodav:grodav /var/lib/grommunio-dav`.

## Changing storage

StatefulSet `volumeClaimTemplates` are immutable: changing
`persistence.*.size`, `storageClass`, `annotations` or switching to
`existingClaim` on a running release makes `helm upgrade` fail with
"updates to statefulset spec for fields other than ... are forbidden".

* **Grow a volume** (StorageClass with `allowVolumeExpansion`):
  ```bash
  kubectl -n grommunio patch pvc data-grommunio-core-0 -p '{"spec":{"resources":{"requests":{"storage":"100Gi"}}}}'
  ```
  then set the same size in your values and run
  `kubectl -n grommunio delete statefulset grommunio-core --cascade=orphan` followed by
  `helm upgrade` (the pod and the PVC survive; the StatefulSet is re-created with the new template).
* **Change storageClass / move to existingClaim**: same `--cascade=orphan` procedure;
  the data itself has to be copied or restored by you (see BACKUP.md).

## Changing passwords

Set the new values in `secrets.values` (or in your `existingSecret`) and run
`helm upgrade`. `db-sync` updates the database users before the pods restart,
so expect connection errors during the rollout. With `existingSecret` the chart
cannot see the change: bump `secrets.existingSecretVersion` in the same
upgrade (or `kubectl -n grommunio rollout restart statefulset -l app.kubernetes.io/instance=grommunio`).

The grommunio admin password is applied by the core container only when
`maintenance.forceReconfig=true` is set for one upgrade (it re-runs the
one-time initialisation, as in docker-compose). Chat and Files admin passwords
of already created accounts are not changed by the chart. The bundled MariaDB
root password cannot be rotated through the chart; change it with
`ALTER USER` and update the Secret `grommunio-mariadb` by hand.

## Rotating the self-signed certificate

The chart re-issues the server certificate from the stored CA automatically
when `tls.extraDnsNames`/`fqdn` change or when it expires within 30 days
(checked on every `helm upgrade`). To force a new certificate:

```bash
kubectl -n grommunio delete secret grommunio-tls
helm upgrade grommunio ... -f my-values.yaml
```

To rotate the CA as well (clients must re-import `ca.crt`):

```bash
kubectl -n grommunio delete secret grommunio-ca grommunio-tls
helm upgrade grommunio ... -f my-values.yaml
```

## Breaking changes

* **0.3.0**:
  * The image tags name the grommunio release: `appVersion` is `2026.06.3`,
    and the chart uses the tag `2026.06.3` or, with `global.imageBuild`,
    `2026.06.3-<build>`. The tag `2026.11` of chart 0.2.0 did not name a
    release. It is deprecated, follows `2026.06` for existing installations
    and will stop moving with a later release. Remove the
    `image.<component>.tag` and `image.<component>.digest` values that you
    set with chart 0.2.0, for all four images (`core`, `archive`, `office`,
    `mariadb`), and pin a build with `global.imageBuild` instead; keep a
    value that names an image of your own. A tag or digest that is set is
    used as written, and `global.imageBuild` does not apply to that image.
    Unlike `2026.11`, the tag `2026.06.3` gets no more rebuilds when the next
    grommunio release is published (see the top of this document).
  * `image.mariadb.tag` is empty by default and stands for `11.8` or, with
    `global.imageBuild`, `11.8-<build>`. When `image.mariadb.repository`
    names another MariaDB image, set `image.mariadb.tag` as well: a tag given
    there is used as written.
  * Remove `image.mariadb.tag: "11.8"` from a values file that was written
    from the values of chart 0.2.0, and do not upgrade from 0.2.0 with
    `--reuse-values`. Both keep the default of 0.2.0 as a tag of its own:
    `global.imageBuild` then pins three images and MariaDB stays on the
    moving tag. Pass your values with `-f`, or use
    `--reset-then-reuse-values` (Helm 3.14 or later).
  * New values: `global.imageBuild` and `grommunio.messageSizeLimit` (the
    largest message postfix accepts; the default of 36 MiB is the one of the
    image).
  * The schema refuses keys it does not know below `image.<component>`
    (they were ignored before) and a `secrets.values.ADMIN_PASS` with fewer
    than 6 characters (the admin API rejects it).
  * The Keycloak server and grommunio-auth are no longer part of the
    `gromox-core` image. The web server routes that came with them are gone
    as well: `/auth/` and the routes of the gromox-http OIDC bridge
    (`/adfs/`, `/oidc/`, `/common/v2.0/.well-known/openid-configuration`).
    The images never configured that bridge; if you configured it yourself,
    mount a file with these three locations into
    `/etc/grommunio-common/nginx/locations.d/` (`core.extraVolumes` and
    `core.extraVolumeMounts` with a `subPath`). `features.keycloak` connects
    to a Keycloak server that you run, as before. The Keycloak container
    that the docker-compose deployment can run (`ENABLE_KEYCLOAK=bundled`)
    is not part of the chart.
  * With `features.keycloak.enabled: true`, an installation needs no change
    for the upgrade: the first start of a `gromox-core` build that has the
    program `keycloak-watch` takes it over as it is, and grommunio Web keeps
    signing in through Keycloak. That includes a client without a secret (a
    public client: no `KEYCLOAK_CLIENT_SECRET` in the Secret, or an empty
    one). What the image does differently from then on: that program asks
    the Keycloak server for its signing key once a minute, so a new key no
    longer needs a restart of the core pod; the key is read from
    the realm document (`<url>realms/<realm>`), and `features.keycloak.url`
    works with and without a slash at its end; once an hour the program asks
    the server whether it still accepts the client of grommunio Web, and
    logs a `WARNING:` line when it does not; a missing
    `features.keycloak.url`, `realm` or `clientId` and a malformed value are
    logged as an `ERROR:` line; an installation that never signed in
    through Keycloak keeps the password login of grommunio Web until the
    server answers and accepts the client; and once the sign-in is
    activated, grommunio Web accepts no password until
    `features.keycloak.enabled` is `false` again, also while the Keycloak
    server does not answer. See the README of the image repository, "Single
    sign-on with a Keycloak server operated elsewhere".
  * The MariaDB image has no package manager any more, and its `/bin/sh` is
    bash instead of dash. To add packages, build an image from the official
    `docker.io/library/mariadb:11.8` and name it in `image.mariadb.registry`,
    `repository` and `tag`.
  * The core pod sets the sysctl `net.ipv4.ip_unprivileged_port_start` to
    `0` (SECURITY.md, "Pods").
  * `helm test` also checks that the pods have IPv6 enabled (README,
    "Requirements"), that the chat web client is complete and that Files
    needs no database upgrade. The test pod runs on the node of the core
    pod.
* **0.2.0**: images come from `container.grommunio.com` by default
  (`global.imageRegistry`), the repository is derived from the new
  `global.edition` (`image.<component>.repository: ""`) and MariaDB from the
  `community/mariadb` image. To keep pulling from another registry, set
  `global.imageRegistry` and the `image.*.repository` values explicitly.
