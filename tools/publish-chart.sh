#!/bin/bash
# Package, push and sign the Helm chart.
#
#   tools/publish-chart.sh [-r REGISTRY] [-p PROJECT] [-s STAGING_PROJECT] [-v VERSION]
#                          [-n] [--force] [--refs FILE] [--no-sign] [--no-image-check]
#
# Pushes oci://<REGISTRY>/<PROJECT>/charts/grommunio:<VERSION> (default
# container.grommunio.com, community, version from Chart.yaml) and signs it
# by digest with cosign (COSIGN_KEY, COSIGN_PASSWORD). cosign uses the docker
# credentials: docker login <REGISTRY> and helm registry login <REGISTRY>.
# A version is published once, from a commit, and after the gromox images of
# its appVersion (editions: IMAGE_EDITIONS, default "community").
#   -v VERSION        must equal "version" in Chart.yaml (CI passes the git tag)
#   -n                run the checks and package the chart, push nothing
#   --force           replace a version that is already in PROJECT
#   --no-image-check  do not check the images or artifacthub.io/images
#   --refs FILE       append "<repository>:<version> <digest>" of the chart
#
# With -s (Harbor only) the chart is pushed and signed in STAGING_PROJECT and
# then copied into PROJECT together with its signature (HARBOR_USER,
# HARBOR_PASSWORD), for registries that refuse unsigned artifacts.
# Exit status: 0 done, 1 failed, 2 usage or a check refused, 3 already published
set -euo pipefail
cd "$(dirname "$0")/.."

REGISTRY=${REGISTRY:-container.grommunio.com}
PROJECT=${PROJECT:-community}
STAGING=${STAGING:-}
VERSION=${VERSION:-}
REFS=${PUBLISHED_REFS:-}
SIGN=1
PUSH=1
FORCE=0
CHECK=1
while [ $# -gt 0 ]; do
  case "$1" in
    -r|-p|-s|-v|--refs) [ $# -ge 2 ] || { echo "option $1 needs a value" >&2; exit 2; } ;;
  esac
  case "$1" in
    -r) REGISTRY=$2; shift 2 ;;
    -p) PROJECT=$2; shift 2 ;;
    -s) STAGING=$2; shift 2 ;;
    -v) VERSION=$2; shift 2 ;;
    -n) PUSH=0; shift ;;
    --force) FORCE=1; shift ;;
    --refs) REFS=$2; shift 2 ;;
    --no-sign) SIGN=0; shift ;;
    --no-image-check) CHECK=0; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed -n 's/^# \{0,1\}//p'; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
command -v helm >/dev/null || { echo "helm not found" >&2; exit 2; }
if [ "$CHECK" = 1 ]; then
  command -v docker >/dev/null || { echo "docker not found (needed for the image check; --no-image-check skips it)" >&2; exit 2; }
fi
if [ "$PUSH" = 1 ] && [ "$SIGN" = 1 ]; then
  [ -n "${COSIGN_KEY:-}" ] || { echo "needs COSIGN_KEY or --no-sign" >&2; exit 2; }
  command -v cosign >/dev/null || { echo "cosign not found" >&2; exit 2; }
fi
if [ "$PUSH" = 1 ] && [ -n "$STAGING" ]; then
  [ -n "${HARBOR_USER:-}" ] && [ -n "${HARBOR_PASSWORD:-}" ] || { echo "-s needs HARBOR_USER and HARBOR_PASSWORD" >&2; exit 2; }
  command -v curl >/dev/null || { echo "curl not found (needed with -s)" >&2; exit 2; }
fi
# --foreground (GNU coreutils): the command keeps the terminal and Ctrl-C
if timeout --foreground -k 60 1 true 2>/dev/null; then LIMIT=(timeout --foreground -k 60)
elif timeout -k 60 1 true 2>/dev/null; then LIMIT=(timeout -k 60)
elif timeout 1 true 2>/dev/null; then LIMIT=(timeout)
else echo "timeout not found" >&2; exit 2
fi

# Every failure ends with status 1: a command that fails under "set -e" may
# return any status, and 2 and 3 have a meaning of their own here.
STATUS=
STAGE=check
tmp=
chart_version=
on_exit() {
  local rc=$?
  trap '' TERM HUP INT
  [ -z "$tmp" ] || rm -rf "$tmp"
  if [ "$rc" != 0 ] && [ "$rc" != "$STATUS" ]; then
    rc=1
    case "$STAGE" in
      check) echo "!!! failed: nothing was pushed" >&2 ;;
      staging) echo "!!! failed: ${REGISTRY}/${PROJECT} is unchanged" >&2 ;;
      copy) echo "!!! failed while chart ${chart_version} was copied into ${REGISTRY}/${PROJECT}: it may be there or not. Run again: a version that is then reported as already published was copied" >&2 ;;
      push) echo "!!! failed while chart ${chart_version} was pushed to ${REGISTRY}/${PROJECT}: it may be there, without a signature. Run again: --force replaces a version that is then reported as already published" >&2 ;;
      unsigned) echo "!!! failed: chart ${chart_version} is in ${REGISTRY}/${PROJECT} without a signature that was checked. Run again with --force to replace it" >&2 ;;
      published) echo "!!! failed after chart ${chart_version} was published in ${REGISTRY}/${PROJECT}" >&2 ;;
    esac
  fi
  exit "$rc"
}
trap on_exit EXIT
trap 'echo "stopped by a signal" >&2; exit 143' TERM
trap 'echo "stopped by a signal" >&2; exit 129' HUP
trap 'echo "stopped by a signal" >&2; exit 130' INT
stop() { STATUS=$1; shift; echo "$*" >&2; exit "$STATUS"; }

# fields as helm reads them: quoting and comments in Chart.yaml do not matter
meta=$(helm show chart charts/grommunio) || stop 2 "helm cannot read charts/grommunio"
unquote() { sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"; }
field() { printf '%s\n' "$meta" | sed -n "/^$1: */{s///p;q;}" | unquote; }
chart_version=$(field version)
appversion=$(field appVersion)
[ -n "$chart_version" ] || stop 2 "no version in charts/grommunio/Chart.yaml"
[ -z "$VERSION" ] || [ "$VERSION" = "$chart_version" ] ||
  stop 2 "version ${VERSION} was asked for (-v), charts/grommunio/Chart.yaml has ${chart_version}: change the version there"

# A published version is never replaced: it is installed and signed already.
if [ "$FORCE" = 0 ]; then
  if out=$("${LIMIT[@]}" 120 helm show chart "oci://${REGISTRY}/${PROJECT}/charts/grommunio" --version "$chart_version" 2>&1); then
    stop 3 "chart ${chart_version} is already published in ${REGISTRY}/${PROJECT}: raise version in charts/grommunio/Chart.yaml (--force replaces the published one)"
  fi
  # only "not found" for this very version means that it is not published
  case "$out" in
    *"/charts/grommunio:${chart_version}: not found"*) ;;
    *) printf '%s\n' "$out" >&2; echo "cannot tell whether chart ${chart_version} is already published in ${REGISTRY}/${PROJECT}" >&2; exit 1 ;;
  esac
fi
[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = true ] ||
  stop 2 "this is not a git checkout that git can read: the chart is published from a commit"
# --untracked-files: do not depend on the user's status.showUntrackedFiles
dirty=$(git status --porcelain --untracked-files=normal -- charts/grommunio) ||
  stop 2 "git status failed: cannot tell whether charts/grommunio has uncommitted changes"
[ -z "$dirty" ] || stop 2 "charts/grommunio has uncommitted changes: commit them before the chart is published"
# helm also packages a file that git ignores: such a file is in no commit
ignored=$(git status --porcelain --untracked-files=normal --ignored -- charts/grommunio) ||
  stop 2 "git status failed: cannot tell whether charts/grommunio has files that git ignores"
[ -z "$ignored" ] ||
  stop 2 "charts/grommunio has files that are in no commit because git ignores them: remove them before the chart is published ($(printf '%s\n' "$ignored" | sed 's/^!! //' | tr '\n' ' ' | sed 's/ $//'))"
if [ "$CHECK" = 1 ]; then
  [ -n "$appversion" ] || stop 2 "no appVersion in charts/grommunio/Chart.yaml"
  # Only the lines "image: <reference>" of the annotation are read below: a
  # gromox image on any other line would pass unchecked, so that is refused.
  unread=$(printf '%s\n' "$meta" | grep -v '^ *image: ' | grep -c '/gromox-[a-z]*[:@]' || :)
  [ "$unread" = 0 ] ||
    stop 2 "artifacthub.io/images in charts/grommunio/Chart.yaml cannot be checked: write it as a block (|) with a line \"image: <reference>\" for every image; no line may end in a blank or contain a tab"
  stale=
  while IFS= read -r image; do
    case "$image" in
      */gromox-*:"$appversion") ;;
      */gromox-*) stale="${stale:+${stale} }${image}" ;;
    esac
  done < <(printf '%s\n' "$meta" | sed -n 's/^ *image: *//p' | sed 's/[[:space:]]#.*$//' | unquote)
  [ -z "$stale" ] || stop 2 "artifacthub.io/images in charts/grommunio/Chart.yaml does not name appVersion ${appversion}: ${stale}"
  for edition in ${IMAGE_EDITIONS:-community}; do
    for image in gromox-core gromox-archive gromox-office; do
      "${LIMIT[@]}" 120 docker manifest inspect "${REGISTRY}/${edition}/${image}:${appversion}" > /dev/null 2>&1 ||
        stop 2 "cannot find ${REGISTRY}/${edition}/${image}:${appversion} (not published yet, or no pull access): publish the images of grommunio ${appversion} first (tools/publish-images.sh), or use --no-image-check"
    done
  done
fi

tmp=$(mktemp -d)
helm package charts/grommunio -d "$tmp" > /dev/null
pkg=$(ls "$tmp"/grommunio-*.tgz)
if [ "$PUSH" = 0 ]; then
  echo ">>> not pushed (-n): chart ${chart_version} can be published to ${REGISTRY}/${PROJECT}"
  exit 0
fi
if [ "$SIGN" = 1 ]; then
  # read here: a wrong key or password shows before anything is pushed
  cosign public-key --timeout 5m --key "$COSIGN_KEY" > "$tmp/cosign.pub" ||
    stop 2 "cannot read the public key of COSIGN_KEY (wrong COSIGN_PASSWORD?)"
fi
[ -z "$REFS" ] || : >> "$REFS" || stop 2 "cannot write to ${REFS} (--refs)"

target="${REGISTRY}/${STAGING:-$PROJECT}/charts"
if [ -n "$STAGING" ]; then STAGE=staging; else STAGE=push; fi
out=$("${LIMIT[@]}" 600 helm push "$pkg" "oci://${target}" 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
printf '%s\n' "$out"
digest=$(printf '%s\n' "$out" | sed -n 's/^Digest: \(sha256:[0-9a-f]\{64\}\)$/\1/p')
[ -n "$digest" ] || { echo "no digest in the helm push output" >&2; exit 1; }

if [ "$SIGN" = 1 ]; then
  [ -n "$STAGING" ] || STAGE=unsigned
  # sign with the name the chart is pulled by, not the staging repository
  identity=()
  [ -z "$STAGING" ] || identity=(--sign-container-identity "${REGISTRY}/${PROJECT}/charts/grommunio")
  cosign sign --yes --timeout 5m --key "$COSIGN_KEY" "${identity[@]}" "${target}/grommunio@${digest}"
  cosign verify --timeout 5m --key "$tmp/cosign.pub" "${target}/grommunio@${digest}" > /dev/null ||
    { echo "the signature of ${target}/grommunio@${digest} cannot be verified" >&2; exit 1; }
fi
if [ -n "$STAGING" ]; then
  # The credentials reach curl on stdin, not on its command line. The status
  # comes as the last line of its output: curl would truncate an output file
  # such as /dev/stderr, and with it a log file that stderr is redirected to.
  STAGE=copy
  out=$(printf 'user = "%s"\n' "$(printf '%s:%s' "$HARBOR_USER" "$HARBOR_PASSWORD" | sed 's/[\\"]/\\&/g')" |
    curl -sS --config - --connect-timeout 10 --max-time 300 -w '\n%{http_code}' -X POST \
      "https://${REGISTRY}/api/v2.0/projects/${PROJECT}/repositories/charts%252Fgrommunio/artifacts?from=${STAGING}/charts/grommunio@${digest}") || :
  case "$out" in
    *$'\n'*) code=${out##*$'\n'}; body=${out%$'\n'*} ;;
    *) code=; body=$out ;;
  esac
  if [ "$code" != 201 ]; then
    [ -z "$body" ] || printf '%s\n' "${body%$'\n'}" >&2
    echo "promote failed: HTTP ${code:-none}" >&2
    exit 1
  fi
fi
STAGE=published
[ -z "$REFS" ] || echo "${REGISTRY}/${PROJECT}/charts/grommunio:${chart_version} ${digest}" >> "$REFS"
echo ">>> published oci://${REGISTRY}/${PROJECT}/charts/grommunio ${digest}"
