#!/bin/bash
# Build, sign and push the images of this repository.
#
#   tools/publish-images.sh [-c community|supported] [-t TAG] [-b BUILD_ID]
#                           [-r REGISTRY] [-s STAGING_PROJECT] [-n] [--latest]
#                           [--alias TAG=LINE]... [--strict] [--refs FILE]
#                           [--no-sign] [--no-cache] [component...]
#
#   community  packages from download.grommunio.com/community (public project)
#   supported  packages from download.grommunio.com/supported (private project);
#              needs SUPPORTED_CREDENTIALS=<file> in zypper credentials format:
#                username=<subscription user>
#                password=<subscription password>
#              The file is passed as a BuildKit secret and never stored in an image.
#
# Components: core archive office (gromox-<c>/); mariadb (mariadb/) and
# keycloak (gromox-keycloak/) only when named.
# Tags (RELEASE, YYYY.MM.N, and SERIES are read from the built image):
#   <RELEASE>-<BUILD_ID>  one build, never moves        2026.06.3-202612190110
#   <RELEASE>, <LINE>     newest build of release, line 2026.06.3, 2026.06
#   mariadb               <SERIES>-<BUILD_ID>, <SERIES> 11.8-202612190110, 11.8
#   latest                newest build, only with --latest
#
#   -t TAG            tags named by hand: <TAG>-<BUILD_ID> and <TAG>
#   -b BUILD_ID       default: UTC date and time, YYYYMMDDhhmm
#   -r REGISTRY       default: container.grommunio.com
#   -n                build only, push nothing
#   --alias TAG=LINE  TAG moves together with the line tag LINE
#   --strict          exit status 3 when the chart's appVersion is not RELEASE
#   --refs FILE       append "<repository>:<tag> <digest>" per published tag
#   --no-cache        rebuild every layer: picks up updated packages
# A build tag that exists is not replaced. Exit status 1: failed (the last
# line says whether moving tags were changed), 2: wrong usage or a missing
# requirement, nothing was built.
# Log in first: docker login <REGISTRY> (account with push rights).
#
# Signing: every image is signed by digest with cosign (COSIGN_KEY=<private key
# file or KMS URI>, COSIGN_PASSWORD=<key password>) before the moving tags
# point at it. Pushing without COSIGN_KEY is refused unless --no-sign is given.
#
# Staging (-s, Harbor only): for registries that refuse unsigned images, the
# image is pushed and signed as STAGING_PROJECT/<channel>/gromox-<component>
# and then copied into the channel project by Harbor (the copy carries the
# signature and moves the tags in one step). Needs HARBOR_USER/HARBOR_PASSWORD
# for the Harbor API.
set -euo pipefail
cd "$(dirname "$0")/.."

REGISTRY=${REGISTRY:-container.grommunio.com}
CHANNEL=${CHANNEL:-community}
TAG=${TAG:-}
# BUILD, not BUILD_ID: the commands started here keep BUILD_ID of the
# environment (a CI system that sets it finds the processes of a build by it)
BUILD=${BUILD_ID:-$(date -u +%Y%m%d%H%M)}
STAGING=${STAGING:-}
REFS=${PUBLISHED_REFS:-}
BUILD_TIMEOUT=${BUILD_TIMEOUT:-3600}
PUSH_TIMEOUT=${PUSH_TIMEOUT:-1800}
PUSH=1
LATEST=0
SIGN=1
STRICT=0
CACHE=()
ALIASES=()
while [ $# -gt 0 ]; do
  case "$1" in
    -c|-t|-b|-r|-s|--refs|--alias) [ $# -ge 2 ] || { echo "option $1 needs a value" >&2; exit 2; } ;;
  esac
  case "$1" in
    -c) CHANNEL=$2; shift 2 ;;
    -t) TAG=$2; shift 2 ;;
    -b) BUILD=$2; shift 2 ;;
    -r) REGISTRY=$2; shift 2 ;;
    -s) STAGING=$2; shift 2 ;;
    -n) PUSH=0; shift ;;
    --latest) LATEST=1; shift ;;
    --strict) STRICT=1; shift ;;
    --refs) REFS=$2; shift 2 ;;
    --alias) ALIASES+=("$2"); shift 2 ;;
    --no-sign) SIGN=0; shift ;;
    --no-cache) CACHE=(--no-cache); shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed -n 's/^# \{0,1\}//p'; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
if [ $# -gt 0 ]; then COMPONENTS=("$@"); else COMPONENTS=(core archive office); fi

case "$CHANNEL" in
  community) SECRET=() ;;
  supported)
    [ -r "${SUPPORTED_CREDENTIALS:-}" ] || { echo "CHANNEL=supported needs SUPPORTED_CREDENTIALS=<zypper credentials file>" >&2; exit 2; }
    SECRET=(--secret "id=grommunio_repo,src=${SUPPORTED_CREDENTIALS}") ;;
  *) echo "channel must be community or supported" >&2; exit 2 ;;
esac
# component -> image directory (= repository name)
image_dir() {
  if [ -f "gromox-$1/Dockerfile" ]; then echo "gromox-$1"
  elif [ -f "$1/Dockerfile" ]; then echo "$1"
  fi
}
for c in "${COMPONENTS[@]}"; do
  [ -n "$(image_dir "$c")" ] || { echo "unknown component ${c}" >&2; exit 2; }
done
TAG_RE='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
[[ $BUILD =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "BUILD_ID '${BUILD}' cannot be part of a tag" >&2; exit 2; }
[ -z "$TAG" ] || [[ $TAG =~ $TAG_RE ]] || { echo "'${TAG}' (-t) is not a valid tag" >&2; exit 2; }
# An alias must not be a name that means something else here: a build tag
# never moves, a release tag names one release, latest and build-* are set here.
if [ ${#ALIASES[@]} -gt 0 ] && [ -n "$TAG" ]; then
  echo "--alias cannot be used together with -t: with -t the tags are named by hand" >&2; exit 2
fi
for a in "${ALIASES[@]}"; do
  alias=${a%%=*}
  line=${a#*=}
  if [ "$alias" = "$a" ] || ! [[ $alias =~ $TAG_RE ]] || ! [[ $line =~ ^[0-9]{4}\.[0-9]{2}$ ]]; then
    echo "--alias '${a}' is not TAG=LINE: a tag, and the release line (YYYY.MM) it follows, for example --alias 2026.11=2026.06" >&2; exit 2
  fi
  if [[ $alias =~ -[0-9]{8,}$ ]] || [[ $alias =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]+$ ]] || [[ $alias == build-* ]] || [ "$alias" = latest ]; then
    echo "--alias '${a}': '${alias}' has the form of a build tag or of a release tag, or is a tag this script sets itself (latest, build-*)" >&2; exit 2
  fi
done
# --foreground (GNU coreutils): the command keeps the terminal and Ctrl-C
if timeout --foreground -k 60 1 true 2>/dev/null; then LIMIT=(timeout --foreground -k 60)
elif timeout -k 60 1 true 2>/dev/null; then LIMIT=(timeout -k 60)
elif timeout 1 true 2>/dev/null; then LIMIT=(timeout)
else echo "timeout not found" >&2; exit 2
fi
if [ "$PUSH" = 1 ]; then
  docker buildx version >/dev/null 2>&1 || { echo "pushing needs docker buildx (registry queries)" >&2; exit 2; }
  case "$(docker buildx imagetools create --help 2>/dev/null || :)" in
    *--prefer-index*) ;;
    *) echo "pushing needs docker buildx 0.15 or newer (imagetools create --prefer-index)" >&2; exit 2 ;;
  esac
fi
if [ "$PUSH" = 1 ] && [ "$SIGN" = 1 ]; then
  [ -n "${COSIGN_KEY:-}" ] || { echo "pushing needs COSIGN_KEY (cosign private key) or --no-sign" >&2; exit 2; }
  command -v cosign >/dev/null || { echo "cosign not found" >&2; exit 2; }
fi
if [ "$PUSH" = 1 ] && [ -n "$STAGING" ]; then
  [ -n "${HARBOR_USER:-}" ] && [ -n "${HARBOR_PASSWORD:-}" ] || { echo "-s needs HARBOR_USER and HARBOR_PASSWORD" >&2; exit 2; }
  command -v curl >/dev/null || { echo "curl not found (needed with -s)" >&2; exit 2; }
fi

RELEASE_FILE=/usr/share/gromox-container/release
RELEASE_RE='^[0-9]{4}\.[0-9]{2}\.[0-9]+$'
# appVersion of the chart, with or without quotes or a comment behind it
CHART_RELEASE=$(sed -n '/^appVersion:[[:space:]]*/{s///p;q;}' charts/grommunio/Chart.yaml 2>/dev/null |
  sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/" || :)

# Every failure ends with status 1: a command that fails under "set -e" may
# return any status, and 2 and 3 have a meaning of their own here.
STATUS=
STAGE=build
WORK=
TMP=
MOVED=()
on_exit() {
  local rc=$?
  trap '' TERM HUP INT
  [ -z "$WORK" ] || docker image rm "$WORK" > /dev/null 2>&1 || :
  [ -z "$TMP" ] || rm -rf "$TMP"
  if [ "$rc" != 0 ] && [ "$rc" != "$STATUS" ]; then
    rc=1
    case "$STAGE" in
      build) echo "!!! failed: nothing was pushed" >&2 ;;
      push) echo "!!! failed: the moving tags of the published images are unchanged" >&2 ;;
      move) echo "!!! failed while the moving tags were changed (complete for: ${MOVED[*]:-none}); the tags of the other images are partly or not moved. Run again to publish a complete set" >&2 ;;
    esac
  fi
  exit "$rc"
}
trap on_exit EXIT
trap 'echo "stopped by a signal" >&2; exit 143' TERM
trap 'echo "stopped by a signal" >&2; exit 129' HUP
trap 'echo "stopped by a signal" >&2; exit 130' INT
fail() { echo "$*" >&2; exit 1; }

limit() {
  local seconds=$1 rc=0
  shift
  "${LIMIT[@]}" "$seconds" "$@" || rc=$?
  case "$rc" in
    124) echo "timed out after ${seconds} s: $1 ${2:-}" >&2 ;;
    137) echo "killed (time limit ${seconds} s): $1 ${2:-}" >&2 ;;
  esac
  return "$rc"
}

label() {
  docker image inspect --format "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null || :
}

# first line of a file in a built image ("" when the file does not exist)
image_file() {
  local out rc=0
  out=$(docker run --rm --network none --entrypoint /bin/cat "$1" "$2" 2>/dev/null) || rc=$?
  [ "$rc" -lt 125 ] || { echo "cannot start a container from $1 (docker run: status ${rc})" >&2; return 1; }
  printf '%s\n' "${out%%$'\n'*}"
}

image_packages() {
  { docker run --rm --network none --entrypoint /bin/rpm "$1" -qa --qf '%{NAME}=%{VERSION}-%{RELEASE}\n' 'grommunio-*' 'gromox*' 2>/dev/null || :; } |
    LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'
}

layers() {
  docker image inspect --format '{{json .RootFS.Layers}}' "$1"
}

registry_digest() {
  local d
  d=$(limit 120 docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$1") || { echo "cannot read $1 from the registry" >&2; return 1; }
  [[ $d =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "no manifest digest for $1" >&2; return 1; }
  printf '%s\n' "$d"
}

# retag <repository>@<digest> <repository>:<tag>. The registry sets the tag,
# nothing comes from the local image store: it can only name what was signed.
# --prefer-index=false: without it buildx wraps a manifest that is not an
# image index into a new index, which has another digest and no signature.
retag() {
  local out
  out=$(limit 120 docker buildx imagetools create --prefer-index=false --tag "$2" "$1" 2>&1) ||
    { printf '%s\n' "$out" >&2; echo "cannot set the tag $2" >&2; return 1; }
}

# Harbor: copy repo@digest from the staging repository into the channel project.
# The credentials reach curl on stdin, not on its command line. The status
# comes as the last line of its output: curl would truncate an output file
# such as /dev/stderr, and with it a log file that stderr is redirected to.
promote() {
  local repo=$1 digest=$2 out code body
  out=$(printf 'user = "%s"\n' "$(printf '%s:%s' "$HARBOR_USER" "$HARBOR_PASSWORD" | sed 's/[\\"]/\\&/g')" |
    curl -sS --config - --connect-timeout 10 --max-time 300 -w '\n%{http_code}' -X POST \
      "https://${REGISTRY}/api/v2.0/projects/${CHANNEL}/repositories/${repo}/artifacts?from=${STAGING}/${CHANNEL}/${repo}@${digest}") || :
  case "$out" in
    *$'\n'*) code=${out##*$'\n'}; body=${out%$'\n'*} ;;
    *) code=; body=$out ;;
  esac
  [ "$code" != 201 ] || return 0
  [ -z "$body" ] || printf '%s\n' "${body%$'\n'}" >&2
  echo "promote ${repo}@${digest} failed: HTTP ${code:-none}" >&2
  return 1
}

# the signatures are checked with the public half of COSIGN_KEY
if [ "$PUSH" = 1 ] && [ "$SIGN" = 1 ]; then
  TMP=$(mktemp -d)
  cosign public-key --timeout 5m --key "$COSIGN_KEY" > "$TMP/cosign.pub" ||
    { STATUS=2; echo "cannot read the public key of COSIGN_KEY (wrong COSIGN_PASSWORD?)" >&2; exit 2; }
fi
if [ "$PUSH" = 1 ] && [ -n "$REFS" ]; then
  : >> "$REFS" || { STATUS=2; echo "cannot write to ${REFS} (--refs)" >&2; exit 2; }
fi

REVISION=$(git rev-parse HEAD 2>/dev/null || echo unknown)
CREATED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
declare -A TARGET FINAL BUILDTAG LABELVER MOVING DIGEST DESCRIPTION
DESCRIPTION=(
  [gromox-core]="grommunio groupware core: Gromox, Postfix, nginx, Admin API and UI, grommunio Web, Sync, DAV, antispam, chat"
  [gromox-archive]="grommunio Archive"
  [gromox-office]="grommunio Files and grommunio Office"
  [mariadb]="MariaDB for grommunio: official image with current security updates, without its package manager"
  [gromox-keycloak]="Keycloak with the grommunio user federation, for optional single sign-on"
)
GROMMUNIO_RELEASE=

# 1. build every component, read its release from the image, label it
for c in "${COMPONENTS[@]}"; do
  repo=$(image_dir "$c")
  final="${REGISTRY}/${CHANNEL}/${repo}"
  target=$final
  [ -z "$STAGING" ] || target="${REGISTRY}/${STAGING}/${CHANNEL}/${repo}"
  work="${target}:build-${BUILD}"
  echo ">>> building ${final} (${CHANNEL}, build ${BUILD})"
  # GROMMUNIO_BUILD is for a Dockerfile that records the build id in the
  # image. Both builds get the same value: it cannot make their layers differ.
  build=(--build-arg "GROMMUNIO_CHANNEL=${CHANNEL}" "${SECRET[@]}" --build-arg "GROMMUNIO_BUILD=${BUILD}" -f "${repo}/Dockerfile")
  WORK=$work
  limit "$BUILD_TIMEOUT" docker build --pull "${CACHE[@]}" "${build[@]}" -t "$work" .

  labels=()
  if [ "$repo" = mariadb ]; then
    # 1:11.8.10+maria~ubu2404 -> 11.8.10; the tags name the series (11.8)
    found=$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$work" |
      sed -n 's/^MARIADB_VERSION=\([0-9]*:\)\{0,1\}\([0-9][0-9.]*[0-9]\).*/\2/p')
    series=$(printf '%s\n' "$found" | sed -n 's/^\([0-9]*\.[0-9]*\).*/\1/p')
    release=${TAG:-$series}
    [ -n "$release" ] || fail "${repo}: no MARIADB_VERSION in the image; name the tag with -t"
    if [ -n "$TAG" ] && [ -n "$series" ] && [ "$TAG" != "$series" ]; then
      echo "!!! ${repo} contains MariaDB ${found} and is tagged ${TAG} as requested with -t" >&2
    fi
    version="${found:-$release}-${BUILD}"
    moving=("$release")
    base=$(sed -n 's/^ARG MARIADB_IMAGE=//p' mariadb/Dockerfile)
  else
    found=$(image_file "$work" "$RELEASE_FILE")
    if [ -n "$TAG" ]; then
      if [ "$found" != "$TAG" ]; then
        echo "!!! ${repo} contains grommunio ${found:-(no release recorded)} and is tagged ${TAG} as requested with -t" >&2
      fi
      release=$TAG
      moving=("$release")
    else
      [ -n "$found" ] ||
        fail "${repo}: ${RELEASE_FILE} is missing or empty in the built image (no grommunio-release package in the package repository?); name the tag with -t to publish all the same"
      [[ $found =~ $RELEASE_RE ]] ||
        fail "${repo}: '${found}' in ${RELEASE_FILE} is not a grommunio release (YYYY.MM.N)"
      [ -z "$GROMMUNIO_RELEASE" ] || [ "$found" = "$GROMMUNIO_RELEASE" ] ||
        fail "${repo} contains grommunio ${found}, the images built before it contain ${GROMMUNIO_RELEASE}: the package repository changed during this run; run again"
      GROMMUNIO_RELEASE=$found
      release=$found
      line=${release%.*}
      moving=("$release" "$line")
      for a in "${ALIASES[@]}"; do
        [ "${a#*=}" = "$line" ] || continue
        case " ${moving[*]} " in *" ${a%%=*} "*) ;; *) moving+=("${a%%=*}") ;; esac
      done
    fi
    version="${release}-${BUILD}"
    if [[ $found =~ $RELEASE_RE ]]; then labels+=("com.grommunio.release=${found}"); fi
    packages=$(image_packages "$work")
    [ -z "$packages" ] || labels+=("com.grommunio.packages=${packages}")
    base=$(label "$work" org.opensuse.reference)
  fi
  [ "$LATEST" = 0 ] || moving+=(latest)
  buildtag="${release}-${BUILD}"
  [ "${target}:${buildtag}" != "$work" ] || fail "the tag ${buildtag} is used for the first build; choose another -t"

  labels+=(
    "org.opencontainers.image.title=${repo}"
    "org.opencontainers.image.description=${DESCRIPTION[$repo]:-$repo}"
    "org.opencontainers.image.version=${version}"
    "org.opencontainers.image.revision=${REVISION}"
    "org.opencontainers.image.created=${CREATED}"
    "org.opencontainers.image.source=https://github.com/grommunio/gromox-container"
    "org.opencontainers.image.url=https://grommunio.com/"
    "org.opencontainers.image.documentation=https://docs.grommunio.com/admin/container_registry/"
    "org.opencontainers.image.vendor=grommunio GmbH"
    "com.grommunio.build=${BUILD}"
  )
  [ -z "$base" ] || labels+=("org.opencontainers.image.base.name=${base}")
  # The release is known only from the built image: build once more with the
  # labels. Every step comes from the build cache, so the layers stay the same.
  # --pull again, or a stale local copy of the base image would be used here.
  args=()
  for l in "${labels[@]}"; do args+=(--label "$l"); done
  echo ">>> labelling ${target}:${buildtag} (second build, from the build cache)"
  limit "$BUILD_TIMEOUT" docker build --pull "${build[@]}" "${args[@]}" -t "${target}:${buildtag}" .
  if ! { first=$(layers "$work") && second=$(layers "${target}:${buildtag}") && [ -n "$first" ] && [ "$first" = "$second" ]; }; then
    docker image rm "${target}:${buildtag}" > /dev/null 2>&1 || :
    fail "${repo}: the labelled build has other layers than the first build (the base image tag moved between the two builds, or build cache of the first build is gone: a prune command ran, or the garbage collection of the builder removed it, see its limits for cache size and free disk space in \"docker buildx inspect\"); run again, and free disk space if it happens again"
  fi
  docker image rm "$work" > /dev/null
  WORK=

  TARGET[$c]=$target
  FINAL[$c]=$final
  BUILDTAG[$c]=$buildtag
  LABELVER[$c]=$version
  MOVING[$c]="${moving[*]}"
  echo ">>> built ${target}:${buildtag} (moving tags: ${moving[*]})"
done

if [ "$PUSH" = 1 ]; then
  # A build tag never moves: refuse a build id that is published already.
  # Only "not found" for this very tag means that it is not published.
  for c in "${COMPONENTS[@]}"; do
    ref="${FINAL[$c]}:${BUILDTAG[$c]}"
    if out=$(limit 120 docker buildx imagetools inspect "$ref" 2>&1); then
      fail "${ref} is published already, and a build tag never moves: use another build id (-b)"
    fi
    case "$out" in
      *"${ref}: not found"*) ;;
      *) printf '%s\n' "$out" >&2; fail "cannot tell whether ${ref} is published already" ;;
    esac
  done

  # 2. push each build under its build tag, sign the digest, check the signature
  STAGE=push
  for c in "${COMPONENTS[@]}"; do
    target=${TARGET[$c]}
    buildtag=${BUILDTAG[$c]}
    limit "$PUSH_TIMEOUT" docker push "${target}:${buildtag}"
    digest=$(registry_digest "${target}:${buildtag}")
    if [ "$SIGN" = 1 ]; then
      echo ">>> signing ${target}@${digest}"
      # Sign with the name the image is pulled by: podman and CRI-O
      # (containers/image) reject a signature that names the staging repository.
      identity=()
      [ -z "$STAGING" ] || identity=(--sign-container-identity "${FINAL[$c]}")
      cosign sign --yes --recursive --timeout 5m --key "$COSIGN_KEY" "${identity[@]}" \
        -a "org.opencontainers.image.version=${LABELVER[$c]}" \
        -a "com.grommunio.channel=${CHANNEL}" \
        "${target}@${digest}"
      cosign verify --timeout 5m --key "$TMP/cosign.pub" "${target}@${digest}" > /dev/null ||
        fail "the signature of ${target}@${digest} cannot be verified"
    fi
    DIGEST[$c]=$digest
  done

  # 3. every build is pushed, signed and checked: move the other tags
  [ -n "$STAGING" ] || STAGE=move
  for c in "${COMPONENTS[@]}"; do
    target=${TARGET[$c]}
    digest=${DIGEST[$c]}
    read -r -a moving <<< "${MOVING[$c]}"
    for t in "${moving[@]}"; do
      retag "${target}@${digest}" "${target}:${t}"
      got=$(registry_digest "${target}:${t}")
      [ "$got" = "$digest" ] || fail "${target}:${t} is ${got} in the registry, not the signed ${digest}"
    done
    [ -n "$STAGING" ] || MOVED+=("${FINAL[$c]##*/}")
  done
  # Harbor copies image, signatures and tags into the channel project
  if [ -n "$STAGING" ]; then
    STAGE=move
    for c in "${COMPONENTS[@]}"; do
      echo ">>> promoting ${TARGET[$c]}@${DIGEST[$c]} to ${FINAL[$c]}"
      promote "${FINAL[$c]##*/}" "${DIGEST[$c]}"
      MOVED+=("${FINAL[$c]##*/}")
    done
    for c in "${COMPONENTS[@]}"; do
      read -r -a moving <<< "${MOVING[$c]}"
      for t in "${BUILDTAG[$c]}" "${moving[@]}"; do
        got=$(registry_digest "${FINAL[$c]}:${t}")
        [ "$got" = "${DIGEST[$c]}" ] || fail "${FINAL[$c]}:${t} is ${got} after the promotion, not ${DIGEST[$c]}"
      done
    done
  fi

  for c in "${COMPONENTS[@]}"; do
    read -r -a moving <<< "${MOVING[$c]}"
    if [ -n "$REFS" ]; then
      for t in "${BUILDTAG[$c]}" "${moving[@]}"; do echo "${FINAL[$c]}:${t} ${DIGEST[$c]}"; done >> "$REFS"
    fi
    echo ">>> tags ${FINAL[$c]}: ${BUILDTAG[$c]} ${moving[*]}"
    echo ">>> published ${FINAL[$c]}:${BUILDTAG[$c]} ${DIGEST[$c]}"
  done
  echo ">>> done: ${CHANNEL} ${BUILDTAG[${COMPONENTS[-1]}]}"
else
  echo ">>> done (not pushed): ${CHANNEL} ${BUILDTAG[${COMPONENTS[-1]}]}"
fi

# the Helm chart deploys one release: say when it is not the one of the images
if [ -n "$GROMMUNIO_RELEASE" ] && [ "$GROMMUNIO_RELEASE" != "$CHART_RELEASE" ]; then
  echo "!!! the images are grommunio ${GROMMUNIO_RELEASE}, charts/grommunio/Chart.yaml has appVersion ${CHART_RELEASE:-(none)}." >&2
  echo "!!! The chart needs a new version with appVersion ${GROMMUNIO_RELEASE} (also in artifacthub.io/images)" >&2
  echo "!!! to deploy this release; tools/publish-chart.sh publishes it." >&2
  if [ "$STRICT" = 1 ]; then STATUS=3; exit 3; fi
fi
