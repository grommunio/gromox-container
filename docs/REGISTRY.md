# Container registry: container.grommunio.com

grommunio publishes the images and the Helm chart on
`https://container.grommunio.com`.

| Path | Access | Content |
|---|---|---|
| `community/gromox-{core,archive,office}` | public, no login | built from the grommunio community packages |
| `community/gromox-keycloak` | public, no login | Keycloak for the optional single sign-on of the Docker Compose deployment (Compose profile `keycloak`), built from the grommunio community packages. Not used by the Helm chart |
| `community/mariadb` | public | official `docker.io/library/mariadb:11.8` with current security updates, reduced to what MariaDB needs at run time (`mariadb/Dockerfile`); used by the Helm chart and by `docker-compose.registry.yml` |
| `community/charts/grommunio` | public | Helm chart (OCI) |
| `supported/gromox-{core,archive,office}` | grommunio subscription credentials | built from the grommunio supported packages |
| `supported/gromox-keycloak` | grommunio subscription credentials | the Keycloak image, built from the grommunio supported packages |

## Tags

`gromox-core`, `gromox-archive`, `gromox-office` and `gromox-keycloak` are
tagged with the grommunio release they contain and with their build:

* release: the version of the `grommunio-release` package in the package
  repository the image was built from, for example `2026.06.3`. Its first two
  fields (`2026.06`) are the release line.
* build: the UTC time at which the image was built (`YYYYMMDDhhmm`). Images
  are rebuilt daily, so a release has many builds; they differ in base OS
  updates and package fixes.

| Tag | Example | Image | Moves |
|---|---|---|---|
| `<release>-<build>` | `2026.06.3-202612190110` | one build | never |
| `<release>` | `2026.06.3` | newest build of that release | with every build, until the next release is published |
| `<line>` | `2026.06` | newest build of the release line | with every build, also on to the next release of the line (`2026.06.4`), not to the next line |
| `latest` | | newest build of the newest release | with every build |
| `2026.11` | | the same image as `2026.06`; not for `gromox-keycloak` | deprecated, see below |

`community/mariadb` is tagged `11.8` (newest build) and `11.8-<build>`.
The registry removes old builds after a while.

Which tag to use:

* `<line>` to stay on a release line: the next pull brings its newest build.
* `<release>` to stay on one release and still get its rebuilds. When the
  next grommunio release is published, the tag of the previous release gets
  no more rebuilds and may be removed later. The Helm chart uses this tag
  (`appVersion`); a new chart version with the new `appVersion` follows a new
  release.
* `<release>-<build>`, or the digest, to pin one build, for example to test a
  build before it is rolled out. Copy a build that you need for longer into
  your own registry (see [Pulling](#pulling)).
* `latest` moves on to the next release line as soon as it is published; do
  not use it for an installation that is updated unattended.

`2026.11` was the tag of the first published images and is the image tag of
Helm chart 0.2.0. It did not name a grommunio release and is deprecated. It
follows `2026.06` for existing installations and will stop moving with a
later release; a tag that no longer moves may be removed later. Use `2026.06`
or `2026.06.3` instead, in Kubernetes chart 0.3.0 or later.

`gromox-keycloak` has the tags of the table except `2026.11`: it was never
published under that tag and does not get it. An installation that still
sets `GROMMUNIO_TAG=2026.11` has to change to `2026.06` or to another tag of
the table before it switches the Compose profile `keycloak` on; otherwise
Docker Compose asks for `gromox-keycloak:2026.11`, which does not exist.

`gromox-keycloak` is built after the three other images, with the same build
id. It is an optional image: when its build fails, the three others are
published all the same, so a build can lack it (see
[Docker Compose](#docker-compose) for how to check a build).

To see which build a moving tag points at, read the label
`org.opencontainers.image.version` of the image:

```bash
docker pull container.grommunio.com/community/gromox-core:2026.06
docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' \
  container.grommunio.com/community/gromox-core:2026.06
# prints the build tag: 2026.06.3-<build>

# without pulling
skopeo inspect --format '{{index .Labels "org.opencontainers.image.version"}}' \
  docker://container.grommunio.com/community/gromox-core:2026.06
```

The label `com.grommunio.release` holds the release, `com.grommunio.build`
the build and `com.grommunio.packages` the versions of the grommunio packages
in the image. For `community/mariadb` the version label names the MariaDB
server and the build (`11.8.10-202612190110`).

Images are scanned for known vulnerabilities after upload. Fixes for findings
in third-party components that are bundled in the application packages arrive
as package updates with the rebuilds. For the Ubuntu packages of the MariaDB
image the scanner also lists vulnerabilities for which no update is
available; for openSUSE packages it does not.

## Signatures

All images, the MariaDB image and the Helm chart are signed with
[cosign](https://docs.sigstore.dev/cosign/). The registry refuses to serve
unsigned images. The public key is [`cosign.pub`](../cosign.pub) in this
repository:

```
ECDSA P-256, SHA-256 fingerprint (DER):
fbc44512234982ede455c69a7386db363bde9c73975016bbbc0794a3515c590f
```

Verify before use (cosign 2.x or 3.x):

```bash
cosign verify --key cosign.pub container.grommunio.com/community/gromox-core:2026.06.3
cosign verify --key cosign.pub container.grommunio.com/community/charts/grommunio:0.3.0
```

Signatures are also recorded in the public Sigstore transparency log
(Rekor). In Kubernetes, admission controllers such as Kyverno
(`ImageValidatingPolicy`) or the Sigstore policy-controller can enforce the
signature with the same key.

## Pulling

```bash
# community: no login
docker pull container.grommunio.com/community/gromox-core:2026.06.3
helm install grommunio oci://container.grommunio.com/community/charts/grommunio -f values.yaml

# supported: log in with your grommunio subscription credentials
# (the same as for the supported package repositories)
docker login container.grommunio.com -u '<subscription user>'
docker pull container.grommunio.com/supported/gromox-core:2026.06.3
```

In the Helm chart select the channel with `global.edition` and pass the
credentials with `global.imageCredentials` or `global.imagePullSecrets`
(see `charts/grommunio/README.md`). For Docker Compose see the next section.

For air-gapped environments copy the images into your own registry
(`skopeo copy --all docker://container.grommunio.com/... docker://registry.example.com/...`)
and set `global.imageRegistry` (Docker Compose: `GROMMUNIO_REGISTRY`).

## Docker Compose

`docker-compose.yml` builds the three images locally, and with the Compose
profile `keycloak` the image `gromox-keycloak` as well.
`docker-compose.registry.yml` replaces the builds by the published images and
takes the database services (five, with the profile six) from
`community/mariadb` instead of `mariadb:11` of Docker Hub. Name both files in
`.env` (git-ignored) in the directory of `docker-compose.yml`, followed by
`docker-compose.override.yml`:

```
COMPOSE_FILE=docker-compose.yml:docker-compose.registry.yml:docker-compose.override.yml
```

The bundled Keycloak (see
[Single sign-on with the bundled Keycloak](../README.md#single-sign-on-with-the-bundled-keycloak)
in the README) is switched on with a second line in `.env`:

```
COMPOSE_PROFILES=keycloak
```

With it Docker Compose also uses `<edition>/gromox-keycloak` with the tag in
`GROMMUNIO_TAG`, and `community/mariadb` for the service `keycloak-db`.
Without the line the two services are not part of the deployment, and their
images are not pulled.

Once `COMPOSE_FILE` is set, Docker Compose reads exactly the files named
there: an override file that is not listed is ignored without a message, and
a listed file that is missing is an error. Create the override file if you
have none:

```bash
[ -e docker-compose.override.yml ] || echo 'services: {}' > docker-compose.override.yml
```

Run every `docker compose` command in this directory and without `-f`:
otherwise the `COMPOSE_FILE` line is not used and Compose builds the images
locally. `docker compose config --images` shows the images that will be used.
`docker-compose.registry.yml` uses `!reset` and needs Docker Compose v2.24 or
newer, the same as `docker-compose.yml`.

| Variable in `.env` | Default | Meaning |
|---|---|---|
| `GROMMUNIO_REGISTRY` | `container.grommunio.com` | registry to pull from, for example your own copy with the same paths (`<edition>/gromox-<component>`, `community/mariadb`) |
| `GROMMUNIO_EDITION` | `community` | `supported` after `docker login container.grommunio.com` |
| `GROMMUNIO_TAG` | `2026.06` | tag of `gromox-core`, `gromox-archive` and `gromox-office`, and with the profile `keycloak` of `gromox-keycloak`: one tag for all of them, see [Tags](#tags) |
| `GROMMUNIO_MARIADB_TAG` | `11.8` | tag of `community/mariadb`: `11.8` or `11.8-<build>` |

Write `GROMMUNIO_TAG=2026.06` into `.env` to stay on this line when the
default changes with a later version of the file.

```bash
docker compose pull     # the newest build of these tags
docker compose up -d    # recreates the containers whose image changed
```

The backup that belongs to an update, and how to go back to an earlier build,
are described under [Updating](../README.md#updating) in the README. To stay
on one build, set `GROMMUNIO_TAG` to `<release>-<build>` and
`GROMMUNIO_MARIADB_TAG` to `11.8-<build>`; the images of one build carry the
same build id. Read the build id of the newest build from the image label
`com.grommunio.build`, put it in place of `<build id>`, and check first that
the tag exists for every image you use:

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

The loop prints one line per image, or an error for an image that the build
does not have. A build can lack an image, for example the MariaDB image: use
the previous build then. With the bundled Keycloak, add
`community/gromox-keycloak:2026.06.3` to the list of the loop: `GROMMUNIO_TAG`
is the tag of that image as well, and a build can lack it. Use a build that
has every image you use. With the supported edition the gromox images are
under `supported/` instead of `community/`
(`skopeo login container.grommunio.com` first).

An existing installation keeps its data when it changes from local builds to
the published images. A database that was last run by an older MariaDB
release series than 11.8 is upgraded on the first start
(`MARIADB_AUTO_UPGRADE`) and cannot be used by the older series afterwards.
If you replaced the `build:` sections in `docker-compose.yml` by image names
by hand, move your other edits (database passwords, ports) into
`docker-compose.override.yml` first, see
[Configure](../README.md#1-configure) in the README, then undo the edit
(`git checkout -- docker-compose.yml`) and use the file above: `git pull`
aborts when a tracked file that it would update has local changes.

## Building the images yourself

`tools/publish-images.sh` builds images for one channel and pushes them to a
registry of your choice. Its components are the three gromox images `core`,
`archive` and `office` (the default), `mariadb` and `keycloak` (the image
`gromox-keycloak`); the last two are built only when they are named:

```bash
COSIGN_KEY=my-cosign.key COSIGN_PASSWORD=... \
  tools/publish-images.sh -r registry.example.com -c community core archive office mariadb
tools/publish-images.sh -r registry.example.com --no-sign   # push without signing
tools/publish-images.sh -n -c community                     # build only, no push
```

Pushed images are signed with your own cosign key
(`cosign generate-key-pair --output-key-prefix my-cosign`); grommunio's
signing key is not part of this repository. Give the key pair a name of its
own as shown: without the prefix cosign writes `cosign.key` and `cosign.pub`
and replaces the `cosign.pub` of this repository, grommunio's public key,
without asking. Each image is pushed under its unique build tag, signed by
digest, and only then tagged `<release>` and `<line>` (and `latest` with
`--latest`), so the moving tags never point at an unsigned image. The release
is not configured anywhere: the Dockerfiles record it in
`/usr/share/gromox-container/release`, and the script reads it from the built
images (`-t <tag>` names the tags by hand instead). `mariadb` is tagged
`<series>-<build>` and `<series>` (`11.8`), read from the MariaDB server in
the image; the components of one run carry the same build id.

When one component of a run does not build, nothing of that run is pushed.
Build `keycloak` in a run of its own where the optional image must not hold
back the others, and give both runs the same build id (`-b`), so that the
images belong to one build:

```bash
export COSIGN_KEY=my-cosign.key COSIGN_PASSWORD=...
build=$(date -u +%Y%m%d%H%M)
tools/publish-images.sh -r registry.example.com -c community -b "$build" core archive office mariadb
tools/publish-images.sh -r registry.example.com -c community -b "$build" keycloak
```

`--alias <tag>=<line>` names a further tag that is moved together with the
line tag, for example `--alias 2026.11=2026.06`. Every image of the run that
carries a grommunio release gets it (`core`, `archive`, `office` and
`keycloak`, not `mariadb`). To keep a tag for the images that were published
under it, give the option in the run that builds them and leave it out of
the run that builds `keycloak`. The option may be given more than once;
without it no such tag is set.

The script needs docker with BuildKit and the `timeout` command; for pushing
also docker buildx 0.15 or newer, cosign (unless `--no-sign`) and, with `-s`,
curl. All options are described at the head of the script.

Registries that refuse unsigned images (Harbor with cosign enforcement) need
a staging project without enforcement: `-s staging` pushes and signs as
`staging/<channel>/gromox-<component>`, then Harbor copies image, signature
and tags into the channel project
(`HARBOR_USER`/`HARBOR_PASSWORD` for the API). `tools/publish-chart.sh` does
the same for the Helm chart.

Supported builds need grommunio subscription credentials in zypper
credentials format, passed as a BuildKit secret (never stored in an image):

```bash
printf 'username=%s\npassword=%s\n' "$USER" "$PASS" > supported.credentials
SUPPORTED_CREDENTIALS=$PWD/supported.credentials tools/publish-images.sh -r registry.example.com -c supported
```
