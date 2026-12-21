#!/bin/bash
# gromox-keycloak container entrypoint. Starts as root (and drops to
# groauth:gromox, the identity of the packaged systemd unit) or as that user.
# Must be the entrypoint itself, not the child of an init process: PID 1 keeps
# its environment, with the passwords of the installation, for the life of
# the container. Here PID 1 is replaced in step 8.
set -euo pipefail
# PID 1 drops a signal without a handler; on_term below replaces this one
trap 'exit 143' TERM INT

KC_HOME=/opt/grommunio-keycloak
RUN_DIR=/run/gromox-keycloak
# fixed paths; in the image they are links into ${RUN_DIR}
KC_CONF=/etc/grommunio-keycloak/keycloak.conf
KC_PROPS=/etc/grommunio-keycloak/grommunio.properties
GROMOX_DB_CFG=/etc/gromox/mysql_adaptor.cfg
GROMOX_CFG=/etc/gromox/gromox.cfg
SETUP_DONE="${RUN_DIR}/state/realm-setup.done"

# ── 1. environment ────────────────────────────────────────────────
# Only the variables named here stay, unexported: the env files hold every
# container's settings, and KC_*, QUARKUS_*, JAVA_* would configure Keycloak.
for f in $(compgen -A function); do unset -f "${f}"; done
for v in $(compgen -e); do
  case "${v}" in
    TIMEZONE|FQDN|ADMIN_URL|ENABLE_KEYCLOAK|KEYCLOAK_*|MYSQL_HOST|MYSQL_DB|DB_WAIT_SECONDS|GROMMUNIO_BUILD)
      export -n "${v}" ;;
    *)
      unset "${v}" 2>/dev/null || true ;;
  esac
done
export PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="${KC_HOME}" LANG=C.UTF-8
# TZ instead of /etc/localtime: the root file system may be read-only
if [[ "${TIMEZONE:-}" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] && [ -f "/usr/share/zoneinfo/${TIMEZONE}" ]; then
  export TZ="${TIMEZONE}"
elif [ -n "${TIMEZONE:-}" ]; then
  echo "WARNING: TIMEZONE is not a time zone this image knows; the log uses UTC" >&2
fi

. /home/common/helpers
. /home/common/keycloak-settings.sh

log() { logmsg "entrypoint: $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

CHILD=""
RUNAS=()
# signal the child as the Keycloak user too: root may lack the capability
on_term() {
  trap '' TERM INT
  if [ -n "${CHILD}" ]; then
    kill -TERM "${CHILD}" 2>/dev/null || "${RUNAS[@]}" kill -TERM "${CHILD}" 2>/dev/null || true
    wait "${CHILD}" 2>/dev/null || true
  fi
  exit 143
}
trap on_term TERM INT

# run COMMAND...: as a child, so that a stop request does not wait for it
run() {
  local rc=0
  "$@" &
  CHILD=$!
  wait "${CHILD}" || rc=$?
  CHILD=""
  return "${rc}"
}

build="${GROMMUNIO_BUILD:-}"
[[ "${build}" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || build="not recorded"
release=$(head -n 1 /usr/share/gromox-container/release 2>/dev/null || true)
log "gromox-keycloak: grommunio ${release:-release unknown}, build ${build}," \
    "$(head -n 1 /usr/share/gromox-keycloak/packages 2>/dev/null || true)"

# ── 2. settings ───────────────────────────────────────────────────
problems=0
problem() { echo "ERROR: $*" >&2; problems=1; }

# false or true: nothing uses this server, KEYCLOAK_* describes another one or
# nothing. It still starts, so that profile and switch can be set in any order.
SETUP_REALM=true
case "${ENABLE_KEYCLOAK:-}" in
  bundled)
    keycloak_settings || problems=1 ;;
  ""|false|true)
    SETUP_REALM=false
    if [ "${ENABLE_KEYCLOAK:-}" = "true" ]; then
      echo "WARNING: ENABLE_KEYCLOAK=true: gromox-core uses a Keycloak server that is operated elsewhere, not this one. This server runs unused and without a realm for grommunio (the profile keycloak is active)" >&2
    else
      echo "WARNING: ENABLE_KEYCLOAK is not 'bundled': gromox-core does not use this Keycloak server. It runs unused and without a realm for grommunio (the profile keycloak is active)" >&2
    fi
    if keycloak_host_name "${FQDN:-}"; then
      KEYCLOAK_URL="https://${FQDN,,}/auth/"
    else
      problem "FQDN is not set or not a host name (check var.env / var.local.env)"
    fi
    KEYCLOAK_REALM=""
    KEYCLOAK_ADMIN_CONSOLE=false ;;
  *)
    keycloak_settings || true
    exit 1 ;;
esac

MYSQL_HOST="${MYSQL_HOST:-gromox-db}"
MYSQL_DB="${MYSQL_DB:-grommunio}"
KEYCLOAK_MYSQL_HOST="${KEYCLOAK_MYSQL_HOST:-keycloak-db}"
KEYCLOAK_MYSQL_USER="${KEYCLOAK_MYSQL_USER:-grokeycloak}"
KEYCLOAK_MYSQL_DB="${KEYCLOAK_MYSQL_DB:-grokeycloak}"
KEYCLOAK_GROMOX_MYSQL_USER="${KEYCLOAK_GROMOX_MYSQL_USER:-grokeycloak_ro}"
KEYCLOAK_MYSQL_PASS="${KEYCLOAK_MYSQL_PASS:-}"
KEYCLOAK_GROMOX_MYSQL_PASS="${KEYCLOAK_GROMOX_MYSQL_PASS:-}"

for v in KEYCLOAK_MYSQL_PASS KEYCLOAK_GROMOX_MYSQL_PASS; do
  [ -n "${!v}" ] || problem "${v} is not set (check var.env / var.local.env)"
done
# these end up in a JDBC URL and in files with one setting per line
for v in MYSQL_HOST KEYCLOAK_MYSQL_HOST; do
  [[ "${!v}" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]] || problem "${v} is not a host name"
done
for v in MYSQL_DB KEYCLOAK_MYSQL_DB; do
  [[ "${!v}" =~ ^[A-Za-z0-9_-]+$ ]] || problem "${v} may hold letters, digits, underscores and hyphens only"
done
# gromox-core creates its schema only in a database without tables
if [ "${KEYCLOAK_MYSQL_HOST,,}" = "${MYSQL_HOST,,}" ] && [ "${KEYCLOAK_MYSQL_DB}" = "${MYSQL_DB}" ]; then
  problem "KEYCLOAK_MYSQL_DB names the database of gromox (it equals MYSQL_DB, and KEYCLOAK_MYSQL_HOST names the server of MYSQL_HOST): Keycloak needs a database of its own"
fi
# Names and passwords of the two accounts go into three file formats: none
# carries a line break, and the Java side reads text, not bytes.
valid_utf8() { ! printf '%s\n' "$1" | LC_ALL=C.UTF-8 grep -qaxv '.*'; }
for v in KEYCLOAK_MYSQL_USER KEYCLOAK_MYSQL_PASS KEYCLOAK_GROMOX_MYSQL_USER KEYCLOAK_GROMOX_MYSQL_PASS; do
  if [[ "${!v}" =~ [[:cntrl:]] ]]; then
    problem "${v} must not contain control characters (tab, line break)"
  elif ! valid_utf8 "${!v}"; then
    problem "${v} is not valid UTF-8 text"
  fi
  case "${!v}" in
    " "*|*" ") problem "${v} must not begin or end with a blank (the configuration files of Keycloak and gromox cannot hold such a value)" ;;
  esac
done
# becomes part of the Java command line, through a shell: memory options only
if [ -n "${KEYCLOAK_HEAP:-}" ]; then
  if [[ "${KEYCLOAK_HEAP}" =~ [[:cntrl:]] ]]; then
    problem "KEYCLOAK_HEAP must not contain control characters (tab, line break)"
  else
    read -ra words <<< "${KEYCLOAK_HEAP}"
    for word in "${words[@]}"; do
      [[ "${word}" =~ ^-(Xm[snx]|Xss)[0-9]+[kKmMgG]?$ ]] ||
        [[ "${word}" =~ ^-XX:(Max|Min|Initial)RAMPercentage=[0-9]+(\.[0-9]+)?$ ]] ||
        [[ "${word}" =~ ^-XX:(MaxHeapSize|InitialHeapSize|MaxRAM|MetaspaceSize|MaxMetaspaceSize|MaxDirectMemorySize|ReservedCodeCacheSize)=[0-9]+[kKmMgG]?$ ]] ||
        problem "KEYCLOAK_HEAP: '${word//[^[:print:]]/?}' is not a memory option of Java (for example: -Xms64m -Xmx512m)"
    done
    KEYCLOAK_HEAP="${words[*]}"
  fi
fi
[ "${problems}" = 0 ] || exit 1

if [[ ! "${DB_WAIT_SECONDS:-120}" =~ ^[0-9]{1,6}$ ]]; then
  echo "WARNING: DB_WAIT_SECONDS is not a number of seconds; using 120" >&2
  DB_WAIT_SECONDS=120
fi
# The shipped defaults are public knowledge: say so loudly on every start.
for v in KEYCLOAK_MYSQL_PASS KEYCLOAK_GROMOX_MYSQL_PASS; do
  if keycloak_default_password "${!v}"; then
    echo "WARNING: ${v} still has the default value from var.env - change it in var.local.env before exposing this host" >&2
  fi
done

# ── 3. identity and writable paths ────────────────────────────────
if [ "$(id -u)" = 0 ]; then
  RUNAS=(setpriv --reuid=groauth --regid=gromox --init-groups --no-new-privs)
  "${RUNAS[@]}" true 2>/dev/null ||
    die "cannot change to the Keycloak user: a container that starts as root needs the capabilities CHOWN, SETUID and SETGID (or start it as user 495:490)"
fi
if [ "$$" != 1 ] && tr '\0' '\n' 2>/dev/null < /proc/1/environ | grep -q '^KEYCLOAK_MYSQL_PASS='; then
  echo "WARNING: an init process runs in front of the entrypoint (init: true, docker run --init): it keeps the passwords of the env files in its environment, and as root without the capability KILL it cannot pass a stop request on to Keycloak. Start this container without it" >&2
fi
# environment of everything started for Keycloak: nothing but this
KC_ENV=("PATH=${PATH}" "HOME=${HOME}" "LANG=${LANG}")
[ -z "${TZ:-}" ] || KC_ENV+=("TZ=${TZ}")

# without its data directory or /tmp Keycloak does not fail, it hangs
for d in "${KC_HOME}/data" /tmp; do
  "${RUNAS[@]}" test -d "${d}" -a -w "${d}" ||
    die "${d} must be a directory that the Keycloak user (uid 495, gid 490) can write to"
done
# The federation verifies passwords through PAM service grommunioauth.
grep -qs 'pam_gromox\.so' /etc/pam.d/grommunioauth ||
  die "/etc/pam.d/grommunioauth does not name pam_gromox.so: this image cannot verify passwords"
for f in /usr/lib64/security/pam_gromox.so /usr/lib64/gromox-keycloak/libjnidispatch.so; do
  [ -e "${f}" ] || die "${f} is missing: this image cannot verify passwords"
done
# a volume over these directories would put other files where Keycloak reads
for f in "${KC_CONF}" "${KC_PROPS}" "${GROMOX_DB_CFG}" "${GROMOX_CFG}"; do
  [ "$(readlink "${f}" 2>/dev/null || true)" = "${RUN_DIR}/${f##*/}" ] ||
    die "${f} is not the link into ${RUN_DIR} that the image has: do not mount anything over ${f%/*}"
done

# Nothing of the last run is kept (-delete does not follow links). As root no
# step needs more than CHOWN: what belongs to Keycloak is removed as Keycloak.
umask 027
if [ "$(id -u)" = 0 ]; then
  mkdir -p "${RUN_DIR}" 2>/dev/null || true
  chown root:gromox "${RUN_DIR}" 2>/dev/null ||
    die "cannot take over ${RUN_DIR}: a container that starts as root needs the capabilities CHOWN, SETUID and SETGID (or start it as user 495:490) and a writable ${RUN_DIR}"
  chmod 0750 "${RUN_DIR}"
  if [ -d "${RUN_DIR}/state" ]; then "${RUNAS[@]}" find "${RUN_DIR}/state" -mindepth 1 -delete; fi
  find "${RUN_DIR}" -mindepth 1 -delete
  mkdir -m 0755 "${RUN_DIR}/state"
  chown groauth:gromox "${RUN_DIR}/state"
else
  mkdir -p "${RUN_DIR}" 2>/dev/null || true
  if [ ! -d "${RUN_DIR}" ] || [ ! -w "${RUN_DIR}" ]; then
    die "${RUN_DIR} must be a directory that uid $(id -u) can write to when the container does not start as root"
  fi
  find "${RUN_DIR}" -mindepth 1 -delete
  mkdir -m 0755 "${RUN_DIR}/state"
fi

# ── 4. configuration files ────────────────────────────────────────
# Java properties: a backslash escapes, blanks in front of a value are skipped
props_esc() {
  local v="${1//\\/\\\\}"
  case "${v}" in " "*) v="\\${v}" ;; esac
  printf '%s' "${v}"
}
# keycloak.conf (UTF-8) expands ${...}: a dollar sign gets a backslash first
kcconf_esc() { props_esc "${1//\$/\\\$}"; }
# grommunio.properties is ISO 8859-1: beyond ASCII as \uXXXX (UTF-16)
props_esc_u() {
  local v out="" c n i
  v=$(props_esc "$1")
  for ((i = 0; i < ${#v}; i++)); do
    c="${v:i:1}"
    printf -v n '%d' "'${c}"
    if [ "${n}" -lt 128 ]; then
      out+="${c}"
    elif [ "${n}" -lt 65536 ]; then
      printf -v c '\\u%04x' "${n}"
      out+="${c}"
    else
      n=$((n - 65536))
      printf -v c '\\u%04x\\u%04x' $((0xd800 + (n >> 10))) $((0xdc00 + (n & 1023)))
      out+="${c}"
    fi
  done
  printf '%s' "${out}"
}

conf_file() {
  cat > "$1"
  if [ "$(id -u)" = 0 ]; then chown "root:${2:-gromox}" "$1"; fi
  chmod 0640 "$1"
}

{
  echo "# Written by the container entrypoint on every start; do not edit."
  grep -v -e '^#' -e '^[[:space:]]*$' /usr/share/gromox-keycloak/build.conf
  cat <<EOF
db-url-host=$(kcconf_esc "${KEYCLOAK_MYSQL_HOST}")
db-url-port=3306
db-url-database=$(kcconf_esc "${KEYCLOAK_MYSQL_DB}")
db-username=$(kcconf_esc "${KEYCLOAK_MYSQL_USER}")
db-password=$(kcconf_esc "${KEYCLOAK_MYSQL_PASS}")
db-pool-max-size=20
http-enabled=true
http-host=0.0.0.0
http-port=9080
hostname=$(kcconf_esc "${KEYCLOAK_URL%/}")
proxy-headers=xforwarded
cache=local
EOF
  if [ "${KEYCLOAK_ADMIN_CONSOLE}" = "true" ]; then
    echo "hostname-admin=$(kcconf_esc "${KEYCLOAK_ADMIN_URL}")"
  fi
} | conf_file "${KC_CONF}"

# user federation: JDBC access to the gromox database, read-only account
conf_file "${KC_PROPS}" <<EOF
grommunio.db-kind=org.mariadb.jdbc.Driver
grommunio.jdbc-url=jdbc:mariadb://$(props_esc "${MYSQL_HOST}"):3306/$(props_esc "${MYSQL_DB}")
grommunio.username=$(props_esc_u "${KEYCLOAK_GROMOX_MYSQL_USER}")
grommunio.password=$(props_esc_u "${KEYCLOAK_GROMOX_MYSQL_PASS}")
EOF

# pam_gromox.so: the same database and account; this format has no escapes
conf_file "${GROMOX_DB_CFG}" gromoxcf <<EOF
mysql_host=${MYSQL_HOST}
mysql_username=${KEYCLOAK_GROMOX_MYSQL_USER}
mysql_password=${KEYCLOAK_GROMOX_MYSQL_PASS}
mysql_dbname=${MYSQL_DB}
EOF
# pam_gromox handles one login at a time and by default sleeps 1 s after a
# failed one; slowing down guessing is Keycloak's job (brute force detection)
conf_file "${GROMOX_CFG}" gromoxcf <<EOF
auth_fail_delay=0
EOF

# ── 5. databases ──────────────────────────────────────────────────
# Keycloak ends when its database does not answer at start; wait for it.
run wait_for_db "${KEYCLOAK_MYSQL_HOST}" "${KEYCLOAK_MYSQL_USER}" "${KEYCLOAK_MYSQL_PASS}" || exit 1

# only sign-ins need the gromox database, and gromox-core creates the account
gromox_db_look() {
  local msg="" try table sql=""
  for table in users user_properties domains orgs orgparam default_orgparam altnames aliases; do
    sql+="SELECT 1 FROM ${table} LIMIT 0;"
  done
  for try in 1 2 3; do
    [ "${try}" = 1 ] || sleep 2
    if msg=$(MYSQL_PWD="${KEYCLOAK_GROMOX_MYSQL_PASS}" mariadb --connect-timeout=3 -u "${KEYCLOAK_GROMOX_MYSQL_USER}" \
               -h "${MYSQL_HOST}" -D "${MYSQL_DB}" -N -e "${sql}" 2>&1 >/dev/null); then
      return 0
    fi
  done
  echo "WARNING: account ${KEYCLOAK_GROMOX_MYSQL_USER} cannot read database ${MYSQL_DB} on ${MYSQL_HOST} (${msg//$'\n'/ })." \
       "gromox-core creates this account when it starts with ENABLE_KEYCLOAK=bundled; until then nobody can sign in through Keycloak." \
       "This container needs no restart afterwards." >&2
}
if [ "${SETUP_REALM}" = "true" ]; then run gromox_db_look || true; fi

cd "${KC_HOME}"

# ── 6. administration access for the realm setup ──────────────────
# clean_env exports NAME=VALUE lines from stdin: no secret on a command line
CLEAN_ENV='while IFS= read -r line; do export "${line}"; done; exec "$@" < /dev/null'
rnd() { local s; s=$(head -c 96 /dev/urandom | base64 -w0); s=${s//[^A-Za-z0-9]/}; printf '%s' "${s:0:$1}"; }
# Service account in realm master for this start only: random name and secret,
# never derived from a setting. realm-setup.sh reads the start time in the name.
SETUP_CLIENT="grommunio-setup-$(date +%s)-$(rnd 8 | tr '[:upper:]' '[:lower:]')"
SETUP_SECRET=$(rnd 48)
SETUP_LOG="${RUN_DIR}/setup-account.log"
t0=$(date +%s)
log "creating the service account for the realm setup; Keycloak creates or updates its database schema first (about half a minute on an empty database)"
# First command to use the database, so it creates or updates the schema. By
# default only the server may update one: without the migration strategy this
# step fails after an image update. Port 9001: 9000 must not answer a probe yet.
printf '%s\n' "KC_SETUP_SECRET=${SETUP_SECRET}" |
  env -i "${KC_ENV[@]}" "${RUNAS[@]}" /bin/bash -c "${CLEAN_ENV}" clean_env \
    "${KC_HOME}/bin/kc.sh" --config-file "${KC_CONF}" bootstrap-admin service --optimized --no-prompt \
    --http-management-port=9001 --spi-connections-jpa--quarkus--migration-strategy=update \
    --client-id "${SETUP_CLIENT}" --client-secret:env KC_SETUP_SECRET \
    > "${SETUP_LOG}" 2>&1 &
CHILD=$!
rc=0; wait "${CHILD}" || rc=$?
CHILD=""
kcdb_query() {
  MYSQL_PWD="${KEYCLOAK_MYSQL_PASS}" mariadb --connect-timeout=3 -u "${KEYCLOAK_MYSQL_USER}" -h "${KEYCLOAK_MYSQL_HOST}" \
    -D "${KEYCLOAK_MYSQL_DB}" -N -e "$1" 2>/dev/null || true
}
# status 0 even when the account could not be added: require the confirmation
if [ "${rc}" -ne 0 ] || ! grep -q 'KC-SERVICES0078' "${SETUP_LOG}"; then
  grep -v '^[[:space:]]*at ' "${SETUP_LOG}" | tail -n 30 >&2 || true
  # A schema cut off by a kill cannot be completed and holds no realm. Said
  # only when the database answers: one that is away may hold everything.
  if grep -q 'Migration failed for changeset' "${SETUP_LOG}"; then
    realms=$(kcdb_query "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'REALM'")
    if [ "${realms}" = "1" ]; then realms=$(kcdb_query "SELECT COUNT(*) FROM REALM"); fi
    case "${realms}" in
      0)
        echo "ERROR: database ${KEYCLOAK_MYSQL_DB} on ${KEYCLOAK_MYSQL_HOST} is half-made: an earlier start was killed while Keycloak created its schema." \
             "It holds no realm. Empty it (remove the volume of the database container, or drop and create the database) and start again" >&2 ;;
      "")
        echo "ERROR: database ${KEYCLOAK_MYSQL_DB} on ${KEYCLOAK_MYSQL_HOST} does not answer now, so nothing is known about what it holds." \
             "Leave it as it is and start again when it is reachable" >&2 ;;
    esac
  fi
  die "Keycloak could not create the service account for the realm setup in its database ${KEYCLOAK_MYSQL_DB} on ${KEYCLOAK_MYSQL_HOST} (see above)"
fi
rm -f "${SETUP_LOG}"
log "service account for the realm setup created in $(($(date +%s) - t0)) s"

# ── 7. realm setup ────────────────────────────────────────────────
SETUP_ENV=(
  "KEYCLOAK_SETUP_CLIENT_ID=${SETUP_CLIENT}"
  "KEYCLOAK_SETUP_CLIENT_SECRET=${SETUP_SECRET}"
  "KEYCLOAK_SETUP_DONE_FILE=${SETUP_DONE}"
  "KEYCLOAK_SETUP_REALM=${SETUP_REALM}"
)
if [ "${SETUP_REALM}" = "true" ]; then
  SETUP_ENV+=(
    "KEYCLOAK_URL=${KEYCLOAK_URL}"
    "KEYCLOAK_REALM=${KEYCLOAK_REALM}"
    "KEYCLOAK_CLIENT_ID=${KEYCLOAK_CLIENT_ID}"
    "KEYCLOAK_CLIENT_SECRET=${KEYCLOAK_CLIENT_SECRET}"
    "KEYCLOAK_ADMIN_CONSOLE=${KEYCLOAK_ADMIN_CONSOLE}"
  )
  if [ "${KEYCLOAK_ADMIN_CONSOLE}" = "true" ]; then
    SETUP_ENV+=(
      "KEYCLOAK_ADMIN_USER=${KEYCLOAK_ADMIN_USER}"
      "KEYCLOAK_ADMIN_PASS=${KEYCLOAK_ADMIN_PASS}"
      "KEYCLOAK_ADMIN_URL=${KEYCLOAK_ADMIN_URL}"
    )
  fi
fi
# subshell that ends at once: reaped by PID 1 (catatonit), not a child of Java
(
  printf '%s\n' "${SETUP_ENV[@]}" |
    env -i "${KC_ENV[@]}" "${RUNAS[@]}" /bin/bash -c "${CLEAN_ENV}" clean_env /home/realm-setup.sh --loop &
)

# ── 8. Keycloak ───────────────────────────────────────────────────
# JNA finds its native library in the image, no unpacking (see Dockerfile)
KC_ENV+=("JAVA_OPTS_APPEND=-Djna.boot.library.path=/usr/lib64/gromox-keycloak -Djna.nounpack=true")
[ -z "${KEYCLOAK_HEAP:-}" ] || KC_ENV+=("JAVA_OPTS_KC_HEAP=${KEYCLOAK_HEAP}")
# catatonit reaps and forwards signals as PID 1; a running init is left alone
INIT=()
[ "$$" != 1 ] || INIT=(/usr/bin/catatonit --)

if [ "${SETUP_REALM}" = "true" ]; then
  log "starting Keycloak for ${KEYCLOAK_URL} (realm ${KEYCLOAK_REALM})"
else
  log "starting Keycloak for ${KEYCLOAK_URL} (unused, no realm for grommunio)"
fi
exec env -i "${KC_ENV[@]}" "${RUNAS[@]}" "${INIT[@]}" \
  "${KC_HOME}/bin/kc.sh" --config-file "${KC_CONF}" start --optimized
