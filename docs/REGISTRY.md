# Container registry: container.grommunio.com

grommunio publishes the images and the Helm chart on
`https://container.grommunio.com`.

| Path | Access | Content |
|---|---|---|
| `community/gromox-{core,archive,office}` | public, no login | built from the grommunio community packages |
| `community/mariadb` | public | official `docker.io/library/mariadb:11.8` with current security updates, reduced to what MariaDB needs at run time (`mariadb/Dockerfile`); used by the Helm chart |
| `community/charts/grommunio` | public | Helm chart (OCI) |
| `supported/gromox-{core,archive,office}` | grommunio subscription credentials | built from the grommunio supported packages |

## Tags

`gromox-core`, `gromox-archive` and `gromox-office` are tagged with the
grommunio release they contain and with their build:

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
| `2026.11` | | the same image as `2026.06` | deprecated, see below |

`community/mariadb` is tagged `11.8` (newest build) and `11.8-<build>`.
The registry removes old builds after a while.

Which tag to use:

* `<line>` to stay on a release line: the next pull brings its newest build.
* `<release>` to stay on one release and still get its rebuilds. When the
  next grommunio release is published, the tag of the previous release gets
  no more rebuilds and may be removed later.
* `<release>-<build>`, or the digest, to pin one build, for example to test a
  build before it is rolled out. Copy a build that you need for longer into
  your own registry (see [Pulling](#pulling)).
* `latest` moves on to the next release line as soon as it is published; do
  not use it for an installation that is updated unattended.

`2026.11` was the tag of the first published images and is the image tag of
Helm chart 0.2.0. It did not name a grommunio release and is deprecated. It
follows `2026.06` for existing installations and will stop moving with a
later release; a tag that no longer moves may be removed later. Use `2026.06`
or `2026.06.3` instead.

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
cosign verify --key cosign.pub container.grommunio.com/community/charts/grommunio:0.2.0
```

Signatures are also recorded in the public Sigstore transparency log
(Rekor). In Kubernetes, admission controllers such as Kyverno
(`verifyImages`) or the Sigstore policy-controller can enforce the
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
(see `charts/grommunio/README.md`). For docker-compose replace the image
names in `docker-compose.yml`.

For air-gapped environments copy the images into your own registry
(`skopeo copy --all docker://container.grommunio.com/... docker://registry.example.com/...`)
and set `global.imageRegistry`.

## Building the images yourself

`tools/publish-images.sh` builds images for one channel and pushes them to a
registry of your choice. Its components are the three gromox images `core`,
`archive` and `office` (the default) and `mariadb`:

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

`--alias <tag>=<line>` names a further tag of the three gromox images that is
moved together with the line tag, for example `--alias 2026.11=2026.06`. The
option may be given more than once; without it no such tag is set.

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
