#!/bin/bash
# Idempotent realm setup of the bundled Keycloak through the admin REST API,
# with curl and jq: no kcadm.sh, no second Java process.
#   (none)   one attempt; status 0 = the realm is in the wanted state
#   --loop   repeat every KEYCLOAK_SETUP_RETRY seconds until one succeeds
# Settings come from the environment only. The entrypoint starts it with a
# service account in realm master made for this start; the first step deletes
# such accounts of earlier starts, the last one its own. Secrets reach curl
# through pipes and jq through its environment: no command line, no file.
set -euo pipefail

SERVER=${KEYCLOAK_SETUP_SERVER:-http://127.0.0.1:9080/auth}
SERVER=${SERVER%/}
if [ -n "${KEYCLOAK_SETUP_HEALTH:-}" ]; then
  HEALTH=${KEYCLOAK_SETUP_HEALTH}
elif [ -n "${KEYCLOAK_SETUP_SERVER:-}" ]; then
  HEALTH=${SERVER}/realms/master
else
  HEALTH=http://127.0.0.1:9000/auth/health/ready
fi
REALM=${KEYCLOAK_REALM:-grommunio}
CLIENT=${KEYCLOAK_CLIENT_ID:-grommunio}
ADMIN_CONSOLE=${KEYCLOAK_ADMIN_CONSOLE:-false}
ADMIN_USER=${KEYCLOAK_ADMIN_USER:-admin}
ADMIN_URL=${KEYCLOAK_ADMIN_URL:-}
WAIT=${KEYCLOAK_SETUP_WAIT:-300}
RETRY=${KEYCLOAK_SETUP_RETRY:-15}
# created after a successful attempt, for the health check
DONE_FILE=${KEYCLOAK_SETUP_DONE_FILE:-}
# holds the note of ensure_realm; the entrypoint empties it at every start
STATE_DIR=${DONE_FILE:+${DONE_FILE%/*}}
STATE_DIR=${STATE_DIR:-/run/gromox-keycloak/state}
SETUP_REALM=${KEYCLOAK_SETUP_REALM:-true}

# Values that are settled once and must not drift.
FEDERATION_PROVIDER=grommunio
FEDERATION_TYPE=org.keycloak.storage.UserStorageProvider
FEDERATION_CACHE_POLICY=MAX_LIFESPAN       # initial value; replaces NO_CACHE
FEDERATION_MAX_LIFESPAN_MS=600000          # initial value: 10 minutes
LOGIN_THEME=grommunio                      # initial value, if the server has it
# Keycloak's defaults for the life of a sign-in; a realm above them is reported
SESSION_IDLE_DEFAULT=1800
SESSION_MAX_DEFAULT=36000
# "basic" brings the claims sub and auth_time. No scope "email" on purpose:
# the claim that names the mailbox comes from a mapper (see ensure_web_client).
WEB_DEFAULT_SCOPES="basic"
WEB_AUDIENCE_MAPPER=grommunio-web-audience
WEB_EMAIL_MAPPER=grommunio-web-email
# Set on the client, not left to the realm: grommunio Web renews its tokens when
# the last renewal is more than 280 s old (a shorter lifetime ends the session
# in between), and gromox accepts a token until it expires, also after sign-out.
WEB_ACCESS_TOKEN_LIFESPAN=300
# Marks what this script created: an attribute of a client, a role for a user
# (the user profile of realm master stores only the attributes it defines)
MARKER=grommunio-realm-setup
MANAGED_ROLE=managed-by-realm-setup
# knows the passwords var.env ships: refused for the console administrator
SETTINGS_LIB=/home/common/keycloak-settings.sh

# The secrets stay shell variables, unexported: no program started here
# inherits them. The jq calls that need one (env.NAME) go through sjq.
KEYCLOAK_SETUP_CLIENT_SECRET=${KEYCLOAK_SETUP_CLIENT_SECRET:-}
KEYCLOAK_CLIENT_SECRET=${KEYCLOAK_CLIENT_SECRET:-}
KEYCLOAK_ADMIN_PASS=${KEYCLOAK_ADMIN_PASS:-}
export -n KEYCLOAK_SETUP_CLIENT_SECRET KEYCLOAK_CLIENT_SECRET KEYCLOAK_ADMIN_PASS
export KEYCLOAK_SETUP_CLIENT_ID=${KEYCLOAK_SETUP_CLIENT_ID:-}
export SETUP_ADMIN_USER=${ADMIN_USER}
sjq() {
  KEYCLOAK_SETUP_CLIENT_SECRET=${KEYCLOAK_SETUP_CLIENT_SECRET} KEYCLOAK_CLIENT_SECRET=${KEYCLOAK_CLIENT_SECRET} \
    KEYCLOAK_ADMIN_PASS=${KEYCLOAK_ADMIN_PASS} jq "$@"
}

# http_proxy, all_proxy must not send the administration token elsewhere
CURL=(curl --noproxy '*')

CHANGES=0
TOKEN=""
TOKEN_TIME=0
TOKEN_TTL=0
HTTP=""
BODY=""
ORIGIN=""
CONSOLE_URL=""

log()  { echo "$(date '+%Y-%m-%d %H:%M:%S') realm-setup: $*"; }
made() { CHANGES=$((CHANGES + 1)); log "CHANGED: $*"; }
warn() { echo "WARNING: $*" >&2; }
err()  { echo "ERROR: $*" >&2; }
die()  { echo "ERROR: realm setup: $*" >&2; exit 1; }
now_ms() { local t=${EPOCHREALTIME}; t=${t/[.,]/}; printf '%s' "$((t / 1000))"; }
# urlencode VALUE (not for secrets: the value is a jq argument)
enc()  { jq -rn --arg v "$1" '$v|@uri'; }
# jb FILTER [jq options]: jq on the last response body; sjb: the same with sjq
jb()   { printf '%s' "${BODY}" | jq "$@"; }
sjb()  { printf '%s' "${BODY}" | sjq "$@"; }
# short, secret-free description of a failed response
why()  { printf '%s' "${BODY}" | jq -r '[.error, .error_description, .errorMessage] | map(select(. != null)) | join(": ")' 2>/dev/null | cut -c1-200; }
# Bytes, whatever the locale, the same check as keycloak_settings: in a UTF-8
# locale the class also takes U+0080 to U+009F and the two would disagree.
has_control() {
  local LC_ALL=C
  [[ "$1" =~ [[:cntrl:]] ]]
}
# characters, whatever the locale: UTF-8 continuation bytes are not counted
nchars() {
  local LC_ALL=C v=$1 cont=$'[\x80-\xbf]'
  v=${v//${cont}/}
  printf '%s' "${#v}"
}

if [ -r "${SETTINGS_LIB}" ]; then
  # shellcheck source=/dev/null
  . "${SETTINGS_LIB}"
fi

# ── HTTP ──────────────────────────────────────────────────────────

# Tokens of realm master live 60 s by default: every step starts with a new
# one (see step), and a step that takes long renews it after half its lifetime.
token() {
  local now out
  now=$(date +%s)
  if [ -n "${TOKEN}" ] && [ $((now - TOKEN_TIME)) -lt "${TOKEN_TTL}" ]; then return 0; fi
  out=$(sjq -rn '"grant_type=client_credentials&client_id=\(env.KEYCLOAK_SETUP_CLIENT_ID|@uri)&client_secret=\(env.KEYCLOAK_SETUP_CLIENT_SECRET|@uri)"' \
    | "${CURL[@]}" -sS --max-time 20 -w '\n%{http_code}' --data @- "${SERVER}/realms/master/protocol/openid-connect/token") \
    || die "token request to ${SERVER} failed"
  HTTP=${out##*$'\n'}
  BODY=${out%$'\n'*}
  if [ "${HTTP}" = "401" ] && [[ "${KEYCLOAK_SETUP_CLIENT_ID}" == "${SETUP_PREFIX}"* ]]; then
    die "setup service account '${KEYCLOAK_SETUP_CLIENT_ID}' cannot log in to realm master (HTTP ${HTTP} $(why)). Keycloak no longer knows the account of this start (removed by hand or by a later start on the same database): start the container again"
  fi
  [ "${HTTP}" = "200" ] || die "setup service account '${KEYCLOAK_SETUP_CLIENT_ID}' cannot log in to realm master (HTTP ${HTTP} $(why))"
  TOKEN=$(jb -r '.access_token // empty')
  [ -n "${TOKEN}" ] || die "token response without access_token"
  TOKEN_TTL=$(jb -r '((.expires_in // 60) / 2) | floor | if . > 120 then 120 elif . < 5 then 5 else . end')
  TOKEN_TIME=${now}
  BODY=""
}

step() {
  TOKEN=""
  "$@"
}

# req METHOD PATH [body]: request body from stdin (DELETE: only with "body").
# Sets HTTP and BODY; no answer at all ends the attempt.
req() {
  token
  req_send "$@" || die "$1 $2: no answer from ${SERVER}"
}

# req_send: with the token that is there; no answer is status 1, HTTP=000
req_send() {
  local method=$1 path=$2 out
  HTTP=000
  BODY=""
  if [ "${method}" = "GET" ] || { [ "${method}" = "DELETE" ] && [ "${3:-}" != "body" ]; }; then
    out=$("${CURL[@]}" -sS --max-time 60 -X "${method}" -H 'Accept: application/json' \
      -K <(printf 'header = "Authorization: Bearer %s"\n' "${TOKEN}") \
      -w '\n%{http_code}' "${SERVER}${path}") || return 1
  else
    out=$("${CURL[@]}" -sS --max-time 60 -X "${method}" -H 'Accept: application/json' -H 'Content-Type: application/json' \
      -K <(printf 'header = "Authorization: Bearer %s"\n' "${TOKEN}") \
      --data-binary @- -w '\n%{http_code}' "${SERVER}${path}") || return 1
  fi
  HTTP=${out##*$'\n'}
  BODY=${out%$'\n'*}
}

expect() {
  local what=$1 s
  shift
  for s in "$@"; do [ "${HTTP}" = "${s}" ] && return 0; done
  die "${what}: HTTP ${HTTP} $(why)"
}

# a starting Keycloak answers 503 and logs a warning: ask its readiness probe
wait_ready() {
  local i code
  for ((i = 0; i < WAIT; i++)); do
    code=$("${CURL[@]}" -s -o /dev/null --max-time 3 -w '%{http_code}' "${HEALTH}" || true)
    [ "${code}" = "200" ] && return 0
    sleep 1
  done
  die "Keycloak is not ready after ${WAIT} s (last status ${code:-none} from ${HEALTH})"
}

# ── comparing and changing ────────────────────────────────────────

# differences OLD NEW [MAP]: one line per top-level value that differs and per
# entry of MAP. Left out by Keycloak = false, "false", "", []; lists unordered.
differences() {
  printf '%s\n%s\n' "$1" "$2" | jq -rs --arg map "${3:-}" '
    def norm: if type == "array" then sort else . end;
    def unset: . == null or . == false or . == "false" or . == "" or . == [];
    def same($a; $b): ($a | norm) == ($b | norm) or (($a | unset) and ($b | unset));
    def show: if . == null then "(not set)" else tojson end;
    .[0] as $o | .[1] as $n
    | (($o + $n) | keys_unsorted[] | select(. != $map) | select(same($o[.]; $n[.]) | not)
        | "\(.) \($o[.] | show) -> \($n[.] | show)"),
      (select($map != "") | (($o[$map] // {}) + ($n[$map] // {})) | keys_unsorted[]
        | select(same($o[$map][.]; $n[$map][.]) | not)
        | "\($map | rtrimstr("s")) \(.) \($o[$map][.] | show) -> \($n[$map][.] | show)")'
}

# put_changed WHAT PATH OLD NEW [MAP]: PUT NEW when it differs, log each change
# with its old and new value: never a secret (see client_lookup)
put_changed() {
  local what=$1 path=$2 old=$3 new=$4 map=${5:-} diff line
  diff=$(differences "${old}" "${new}" "${map}")
  [ -n "${diff}" ] || return 0
  req PUT "${path}" < <(printf '%s' "${new}")
  expect "update ${what}" 204
  while IFS= read -r line; do made "${what}: ${line}"; done <<<"${diff}"
}

# ── the setup account ─────────────────────────────────────────────

# Setup accounts are clients of realm master with this prefix and Keycloak's
# mark of a temporary administrator; nothing else is touched. Of other starts
# only older ones go: a newer one is starting on the same database right now.
SETUP_PREFIX=grommunio-setup-

setup_accounts() {
  req GET "/admin/realms/master/clients?clientId=$(enc "${SETUP_PREFIX}")&search=true&max=1000"
  expect "list the setup accounts" 200
  BODY=$(jb -c --arg p "${SETUP_PREFIX}" '[.[]
    | select((.clientId | startswith($p)) and .attributes.is_temporary_admin == "true")
    | {id, clientId, time: (.clientId | ltrimstr($p) | split("-")[0] | tonumber? // 0)}]')
}

drop_old_setup_accounts() {
  local own_time id cid
  [[ "${KEYCLOAK_SETUP_CLIENT_ID}" =~ ^${SETUP_PREFIX}([0-9]+)- ]] || return 0
  own_time=${BASH_REMATCH[1]}
  setup_accounts
  while read -r id cid; do
    [ -n "${id}" ] || continue
    req DELETE "/admin/realms/master/clients/${id}"
    expect "delete setup account ${cid}" 204 404
    log "setup account ${cid} of an earlier start removed"
  done < <(jb -r --arg own "${KEYCLOAK_SETUP_CLIENT_ID}" --argjson t "${own_time}" \
    '.[] | select(.clientId != $own and .time < $t) | "\(.id) \(.clientId)"')
}

drop_own_setup_account() {
  local id
  [[ "${KEYCLOAK_SETUP_CLIENT_ID}" =~ ^${SETUP_PREFIX}[0-9]+- ]] || return 0
  setup_accounts
  id=$(jb -r --arg own "${KEYCLOAK_SETUP_CLIENT_ID}" '[.[] | select(.clientId == $own)][0].id // empty')
  if [ -z "${id}" ]; then
    log "NOTE: setup account ${KEYCLOAK_SETUP_CLIENT_ID} does not carry Keycloak's mark of a temporary administrator; it is kept"
    return 0
  fi
  # Removes the account every request depends on. If the answer is lost, or an
  # error although the account is gone, every later attempt would fail: so it
  # is settled here, by a login that Keycloak refuses as an unknown client.
  token
  if ! req_send DELETE "/admin/realms/master/clients/${id}" || [ "${HTTP}" != "204" ]; then
    setup_account_gone || die "delete setup account ${KEYCLOAK_SETUP_CLIENT_ID}: HTTP ${HTTP} $(why)"
    log "NOTE: the deletion of setup account ${KEYCLOAK_SETUP_CLIENT_ID} was not confirmed (HTTP ${HTTP}), but Keycloak no longer knows the account"
  fi
  log "setup account ${KEYCLOAK_SETUP_CLIENT_ID} removed"
}

setup_account_gone() {
  local out
  out=$(sjq -rn '"grant_type=client_credentials&client_id=\(env.KEYCLOAK_SETUP_CLIENT_ID|@uri)&client_secret=\(env.KEYCLOAK_SETUP_CLIENT_SECRET|@uri)"' \
    | "${CURL[@]}" -s --max-time 20 -w '\n%{http_code}' --data @- "${SERVER}/realms/master/protocol/openid-connect/token") || return 1
  [ "${out##*$'\n'}" = "401" ] && [ "$(printf '%s' "${out%$'\n'*}" | jq -r '.error // empty' 2>/dev/null)" = "invalid_client" ]
}

# ── realm ─────────────────────────────────────────────────────────

# Enforced at every run. rememberMe: no sign-in outlives the session lifetimes.
# bruteForceProtected: the password check here runs without the delay of gromox;
# permanentLockout would let anybody who knows a user name lock that user out
# for good. verifyEmail is no protection against accounts made in the realm.
REALM_ENFORCED='{
  "enabled": true,
  "registrationAllowed": false,
  "editUsernameAllowed": false,
  "resetPasswordAllowed": false,
  "verifyEmail": true,
  "loginWithEmailAllowed": true,
  "duplicateEmailsAllowed": false,
  "rememberMe": false,
  "bruteForceProtected": true,
  "permanentLockout": false,
  "sslRequired": "external"
}'
# enforced where this Keycloak has the setting: other ways into the realm
REALM_ENFORCED_IF_KNOWN='{
  "organizationsEnabled": false,
  "scimApiEnabled": false
}'
# initial values, applied only when this script creates the realm
REALM_INITIAL='{
  "failureFactor": 10,
  "waitIncrementSeconds": 60,
  "maxFailureWaitSeconds": 300,
  "minimumQuickLoginWaitSeconds": 5,
  "maxDeltaTimeSeconds": 3600
}'

# The request that creates the realm can take effect without its answer
# arriving; the next attempt then finds the realm in place. So the name is
# noted before the request, and the attempt that finds realm and note warns.
ensure_realm() {
  local old new want theme n names created=false note="${STATE_DIR}/new-realm"
  req GET "/admin/realms/${REALM_ENC}"
  if [ "${HTTP}" = "404" ]; then
    # only a theme the server lists: an unknown one logs an error for every page
    req GET "/admin/serverinfo"
    expect "server info" 200
    theme=$(jb -r --arg t "${LOGIN_THEME}" '[.themes.login[]?.name] | if index($t) then $t else "" end')
    want=$(jq -cn --arg r "${REALM}" --arg t "${theme}" --argjson e "${REALM_ENFORCED}" --argjson i "${REALM_INITIAL}" \
      '$e + $i + {realm: $r} + (if $t != "" then {loginTheme: $t} else {} end)')
    if [ -d "${STATE_DIR}" ] && [ -w "${STATE_DIR}" ]; then printf '%s\n' "${REALM}" >"${note}"; fi
    req POST "/admin/realms" < <(printf '%s' "${want}")
    expect "create realm ${REALM}" 201
    created=true
    req GET "/admin/realms/${REALM_ENC}"
  elif [ "${HTTP}" = "200" ] && [ -f "${note}" ] && [ "$(<"${note}")" = "${REALM}" ]; then
    created=true
  fi
  expect "read realm ${REALM}" 200
  if [ "${created}" = "true" ]; then
    rm -f "${note}"
    made "realm ${REALM} created (login theme: $(jb -r '.loginTheme // "the default of the server"'))"
    warn "realm ${REALM} did not exist and was created with a new signing key. If this is not the first start, the Keycloak database was lost: second factors and changes made in Keycloak are gone."
  fi
  old=${BODY}
  REALM_ID=$(jb -r '.id')
  # the lookup ignores case, but the issuer of every token has the stored name
  n=$(jb -r '.realm')
  [ "${n}" = "${REALM}" ] || die "KEYCLOAK_REALM '${REALM}' is the realm '${n}' of this server in another spelling; write it as the server has it"
  # sent back whole with the enforced keys changed, as the admin console does
  new=$(jb -c --argjson e "${REALM_ENFORCED}" --argjson k "${REALM_ENFORCED_IF_KNOWN}" \
    '. as $r | . + $e + ($k | with_entries(select(.key as $key | $r | has($key))))')
  put_changed "realm ${REALM}" "/admin/realms/${REALM_ENC}" "${old}" "${new}"

  n=$(jq -r '.ssoSessionIdleTimeout // 0' <<<"${old}")
  if [ "${n}" -gt "${SESSION_IDLE_DEFAULT}" ]; then
    warn "realm ${REALM}: ssoSessionIdleTimeout is ${n} s, Keycloak's default is ${SESSION_IDLE_DEFAULT} s: a sign-in that is not used stays valid for that long"
  fi
  n=$(jq -r '.ssoSessionMaxLifespan // 0' <<<"${old}")
  if [ "${n}" -gt "${SESSION_MAX_DEFAULT}" ]; then
    warn "realm ${REALM}: ssoSessionMaxLifespan is ${n} s, Keycloak's default is ${SESSION_MAX_DEFAULT} s: a sign-in lasts that long before the password is asked again"
  fi

  req GET "/admin/realms/${REALM_ENC}/identity-provider/instances"
  expect "read identity providers" 200
  names=$(jb -r '[.[].alias] | join(", ")')
  if [ -n "${names}" ]; then
    warn "realm ${REALM} has identity providers (${names}): an account that comes from them gets tokens like a user of grommunio, and gromox opens the mailbox that a token names. The realm is meant for the users of grommunio only"
  fi

  # no offline_access among the default roles: no token outlives the sign-in
  ensure_default_roles "$(jq -r '.defaultRole.id // empty' <<<"${old}")"
}

ensure_default_roles() {
  local id=$1 role
  [ -n "${id}" ] || return 0
  req GET "/admin/realms/${REALM_ENC}/roles-by-id/${id}/composites/realm"
  expect "read the default roles" 200
  role=$(jb -c '[.[] | select(.name == "offline_access")][0] // empty | {id, name}')
  [ -n "${role}" ] || return 0
  req DELETE "/admin/realms/${REALM_ENC}/roles-by-id/${id}/composites" body < <(printf '[%s]' "${role}")
  expect "remove offline_access from the default roles" 204
  made "realm ${REALM}: default role offline_access removed"
}

# ── user profile ──────────────────────────────────────────────────

# Users of grommunio need not have a given name and a surname. Name and
# address come from grommunio: what a user enters in Keycloak is never used.
ensure_user_profile() {
  local old diff line
  req GET "/admin/realms/${REALM_ENC}/users/profile"
  expect "read user profile" 200
  old=${BODY}
  diff=$(jb -r '
    (.attributes[]? | select(.name | IN("username", "email", "firstName", "lastName"))
      | (select(.permissions.edit != ["admin"]) | "attribute \(.name): editable by \(.permissions.edit // [] | join(", ")) -> admin"),
        (select((.name | IN("firstName", "lastName")) and has("required")) | "attribute \(.name): required \(.required | tojson) -> not required")),
    (select((.unmanagedAttributePolicy // "") != "") | "unmanaged attributes: \(.unmanagedAttributePolicy) -> not allowed")')
  [ -n "${diff}" ] || return 0
  req PUT "/admin/realms/${REALM_ENC}/users/profile" < <(printf '%s' "${old}" | jq -c '
    del(.unmanagedAttributePolicy)
    | .attributes |= map(
        if .name | IN("username", "email", "firstName", "lastName") then .permissions.edit = ["admin"] else . end
        | if .name | IN("firstName", "lastName") then del(.required) else . end)')
  expect "update user profile" 200
  while IFS= read -r line; do made "user profile: ${line}"; done <<<"${diff}"
}

# ── required actions ──────────────────────────────────────────────

# The federation cannot store passwords, addresses or names: Keycloak would
# keep its own. VERIFY_EMAIL, CONFIGURE_TOTP and WebAuthn stay (second factor).
REQUIRED_ACTIONS_OFF="UPDATE_PASSWORD UPDATE_EMAIL UPDATE_PROFILE VERIFY_PROFILE delete_account"

ensure_required_actions_off() {
  local alias old
  for alias in ${REQUIRED_ACTIONS_OFF}; do
    req GET "/admin/realms/${REALM_ENC}/authentication/required-actions/${alias}"
    # an action of a feature that this server does not have
    [ "${HTTP}" = "404" ] && continue
    expect "read required action ${alias}" 200
    old=$(jb -r 'select(.enabled == true or .defaultAction == true) | "enabled \(.enabled), set for new users \(.defaultAction)"')
    [ -n "${old}" ] || continue
    req PUT "/admin/realms/${REALM_ENC}/authentication/required-actions/${alias}" \
      < <(jb -c '.enabled = false | .defaultAction = false')
    expect "disable required action ${alias}" 204
    made "required action ${alias}: ${old} -> disabled"
  done
}

# ── user federation ───────────────────────────────────────────────

# Part of every user id ("f:<component id>:<number>", the claim sub): derived
# from the realm name, so the same after a new setup and unique on the server
federation_id() {
  local h
  h=$(printf 'grommunio-user-federation:%s' "${REALM}" | sha256sum)
  printf '%s-%s-4%s-8%s-%s' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
}

# Never deleted: what Keycloak stores for the users (second factors, pending
# actions) would be deleted with it, although the user ids stay the same.
ensure_federation() {
  local id want count old new fid others
  req GET "/admin/realms/${REALM_ENC}/components?type=$(enc "${FEDERATION_TYPE}")"
  expect "read user federation" 200
  others=$(jb -r --arg p "${FEDERATION_PROVIDER}" '[.[] | select(.providerId != $p) | "\(.name) (\(.providerId))"] | join(", ")')
  if [ -n "${others}" ]; then
    warn "realm ${REALM} has user storage components other than ${FEDERATION_PROVIDER}: ${others}. An account that comes from them gets tokens like a user of grommunio, and gromox opens the mailbox that a token names. The realm is meant for the users of grommunio only"
  fi
  count=$(jb -r --arg p "${FEDERATION_PROVIDER}" '[.[] | select(.providerId == $p)] | length')
  id=$(federation_id)
  if [ "${count}" = "0" ]; then
    want=$(jq -cn --arg id "${id}" --arg p "${FEDERATION_PROVIDER}" --arg t "${FEDERATION_TYPE}" --arg parent "${REALM_ID}" \
      --arg cp "${FEDERATION_CACHE_POLICY}" --arg ml "${FEDERATION_MAX_LIFESPAN_MS}" \
      '{id: $id, name: $p, providerId: $p, providerType: $t, parentId: $parent,
        config: {enabled: ["true"], cachePolicy: [$cp], maxLifespan: [$ml]}}')
    req POST "/admin/realms/${REALM_ENC}/components" < <(printf '%s' "${want}")
    expect "create user federation" 201
    made "user federation ${FEDERATION_PROVIDER} created (id ${id}, cache ${FEDERATION_CACHE_POLICY} ${FEDERATION_MAX_LIFESPAN_MS} ms)"
    return 0
  fi
  [ "${count}" = "1" ] || log "NOTE: ${count} user federation components of provider ${FEDERATION_PROVIDER}; only one is expected"
  old=$(jb -c --arg p "${FEDERATION_PROVIDER}" --arg id "${id}" '[.[] | select(.providerId == $p)] | (map(select(.id == $id)) + .)[0]')
  fid=$(jq -r '.id' <<<"${old}")
  [ "${fid}" = "${id}" ] || log "NOTE: user federation has the id ${fid}, not ${id}; it is kept (user ids depend on it)"
  # NO_CACHE is replaced: without the user cache Keycloak takes what its own
  # database holds for a user instead of what grommunio says
  new=$(jq -c --arg cp "${FEDERATION_CACHE_POLICY}" --arg ml "${FEDERATION_MAX_LIFESPAN_MS}" \
    '(if (.config.enabled // ["true"]) != ["true"] then .config.enabled = ["true"] else . end)
     | (if .config.cachePolicy == ["NO_CACHE"] then .config.cachePolicy = [$cp] | .config.maxLifespan = [$ml] else . end)' <<<"${old}")
  put_changed "user federation ${FEDERATION_PROVIDER}" "/admin/realms/${REALM_ENC}/components/${fid}" "${old}" "${new}" config
}

# ── clients ───────────────────────────────────────────────────────

# client_lookup CLIENTID: CID (empty when missing), BODY without the secret.
# Case is ignored, as Keycloak takes ids that differ in case only for one.
client_lookup() {
  req GET "/admin/realms/${REALM_ENC}/clients?clientId=$(enc "$1")"
  expect "look up client $1" 200
  BODY=$(jb -c --arg c "$1" '[.[] | select((.clientId | ascii_downcase) == ($c | ascii_downcase))][0] // {} | del(.secret)')
  CID=$(jb -r '.id // empty')
}

# ensure_scopes CID default|optional WANTED...: exactly the wanted scopes
ensure_scopes() {
  local cid=$1 kind=$2 have name sid
  shift 2
  req GET "/admin/realms/${REALM_ENC}/clients/${cid}/${kind}-client-scopes"
  expect "read ${kind} client scopes" 200
  have=$(jb -r '.[].name')
  for name in "$@"; do
    grep -qxF "${name}" <<<"${have}" && continue
    sid=$(jq -r --arg n "${name}" '.[] | select(.name == $n) | .id' <<<"${REALM_SCOPES}")
    [ -n "${sid}" ] || die "client scope ${name} does not exist in realm ${REALM}"
    req PUT "/admin/realms/${REALM_ENC}/clients/${cid}/${kind}-client-scopes/${sid}" < <(printf '{}')
    expect "add ${kind} client scope ${name}" 204
    made "client ${CLIENT}: ${kind} client scope ${name} added"
  done
  while read -r name; do
    [ -n "${name}" ] || continue
    case " $* " in *" ${name} "*) continue ;; esac
    sid=$(jq -r --arg n "${name}" '.[] | select(.name == $n) | .id' <<<"${REALM_SCOPES}")
    req DELETE "/admin/realms/${REALM_ENC}/clients/${cid}/${kind}-client-scopes/${sid}"
    expect "remove ${kind} client scope ${name}" 204
    made "client ${CLIENT}: ${kind} client scope ${name} removed"
  done <<<"${have}"
}

# ensure_mapper CID WANT (JSON): what WANT does not name is left as it is
ensure_mapper() {
  local cid=$1 want=$2 name old
  name=$(jq -r '.name' <<<"${want}")
  req GET "/admin/realms/${REALM_ENC}/clients/${cid}/protocol-mappers/models"
  expect "read protocol mappers" 200
  old=$(jb -c --arg n "${name}" '[.[] | select(.name == $n)][0] // empty')
  if [ -z "${old}" ]; then
    req POST "/admin/realms/${REALM_ENC}/clients/${cid}/protocol-mappers/models" < <(printf '%s' "${want}")
    expect "create protocol mapper ${name}" 201
    made "client ${CLIENT}: protocol mapper ${name} created"
    return 0
  fi
  put_changed "client ${CLIENT}: protocol mapper ${name}" \
    "/admin/realms/${REALM_ENC}/clients/${cid}/protocol-mappers/models/$(jq -r '.id' <<<"${old}")" \
    "${old}" "$(jq -c --argjson w "${want}" '. * $w' <<<"${old}")" config
}

ensure_web_client() {
  local want old cid secret_ok
  # grommunio Web always sends exactly <origin>/web and uses neither web origins
  # nor post-logout redirect URIs; baseUrl is the link on the sign-out page
  want=$(jq -cn --arg c "${CLIENT}" --arg o "${ORIGIN}" --arg l "${WEB_ACCESS_TOKEN_LIFESPAN}" '{
    clientId: $c,
    enabled: true,
    protocol: "openid-connect",
    publicClient: false,
    bearerOnly: false,
    clientAuthenticatorType: "client-secret",
    standardFlowEnabled: true,
    implicitFlowEnabled: false,
    directAccessGrantsEnabled: false,
    serviceAccountsEnabled: false,
    authorizationServicesEnabled: false,
    consentRequired: false,
    frontchannelLogout: false,
    fullScopeAllowed: false,
    baseUrl: ($o + "/web/"),
    redirectUris: [$o + "/web"],
    webOrigins: [],
    attributes: {
      "post.logout.redirect.uris": "",
      "access.token.lifespan": $l,
      "oauth2.device.authorization.grant.enabled": "false",
      "oidc.ciba.grant.enabled": "false",
      "standard.token.exchange.enabled": "false"
    }
  }')
  client_lookup "${CLIENT}"
  if [ -z "${CID}" ]; then
    # the marker: this script created the client (see ensure_other_clients)
    req POST "/admin/realms/${REALM_ENC}/clients" < <(sjq -c --arg s "${WEB_DEFAULT_SCOPES}" --arg m "${MARKER}" \
      '. + {name: "grommunio Web", secret: env.KEYCLOAK_CLIENT_SECRET, defaultClientScopes: ($s | split(" ")), optionalClientScopes: []}
       | .attributes[$m] = "web"' <<<"${want}")
    expect "create client ${CLIENT}" 201
    made "client ${CLIENT} created for ${ORIGIN}"
    client_lookup "${CLIENT}"
    [ -n "${CID}" ] || die "client ${CLIENT} not found after creating it"
  fi
  cid=${CID}
  old=${BODY}
  put_changed "client ${CLIENT}" "/admin/realms/${REALM_ENC}/clients/${cid}" "${old}" \
    "$(jq -c --argjson w "${want}" '. * $w' <<<"${old}")" attributes

  # no optional client scopes: offline_access is one of them
  req GET "/admin/realms/${REALM_ENC}/client-scopes"
  expect "read client scopes" 200
  REALM_SCOPES=$(jb -c '[.[] | {id, name}]')
  # shellcheck disable=SC2086
  ensure_scopes "${cid}" default ${WEB_DEFAULT_SCOPES}
  ensure_scopes "${cid}" optional

  # grommunio Web validates a token by introspection; Keycloak answers
  # "active: false" to a client that is not in the audience
  # (userinfo.token.claim means nothing here: Keycloak adds it to every mapper)
  ensure_mapper "${cid}" "$(jq -cn --arg n "${WEB_AUDIENCE_MAPPER}" --arg c "${CLIENT}" '{name: $n, protocol: "openid-connect",
    protocolMapper: "oidc-audience-mapper", consentRequired: false,
    config: {"included.client.audience": $c, "id.token.claim": "false", "access.token.claim": "true",
             "introspection.token.claim": "true", "lightweight.claim": "false", "userinfo.token.claim": "false"}}')"

  # gromox opens the mailbox that the claim "email" names: primary address,
  # alias or alternative name. Here the claim is the user name: for a user of
  # grommunio the primary address, and nobody can change it in Keycloak. The
  # address field is not used: another account could hold somebody's alias.
  ensure_mapper "${cid}" "$(jq -cn --arg n "${WEB_EMAIL_MAPPER}" '{name: $n, protocol: "openid-connect",
    protocolMapper: "oidc-usermodel-attribute-mapper", consentRequired: false,
    config: {"user.attribute": "username", "claim.name": "email", "jsonType.label": "String",
             "access.token.claim": "true", "id.token.claim": "true", "userinfo.token.claim": "true",
             "introspection.token.claim": "true", "lightweight.claim": "false",
             "multivalued": "false", "aggregate.attrs": "false"}}')"

  # the secret is chosen outside, for this container and for gromox-core
  req GET "/admin/realms/${REALM_ENC}/clients/${cid}/client-secret"
  expect "read client secret" 200
  secret_ok=$(sjb -r '.value == env.KEYCLOAK_CLIENT_SECRET')
  BODY=""
  if [ "${secret_ok}" != "true" ]; then
    client_lookup "${CLIENT}"
    req PUT "/admin/realms/${REALM_ENC}/clients/${cid}" < <(sjb -c '. + {secret: env.KEYCLOAK_CLIENT_SECRET}')
    expect "set client secret" 204
    req GET "/admin/realms/${REALM_ENC}/clients/${cid}/client-secret"
    expect "read client secret" 200
    secret_ok=$(sjb -r '.value == env.KEYCLOAK_CLIENT_SECRET')
    BODY=""
    [ "${secret_ok}" = "true" ] || die "the secret of client ${CLIENT} was not stored"
    made "client ${CLIENT}: secret set from the environment"
  fi
}

# admin-cli: direct access grants would turn a mailbox password into a token
# without the login page and its second factor. account, account-console:
# gromox would accept their tokens like any other. security-admin-console:
# a public client with the scope email. A client this script made under a
# former KEYCLOAK_CLIENT_ID still knows the secret: disabled, not deleted.
ensure_other_clients() {
  local old cid
  req GET "/admin/realms/${REALM_ENC}/clients"
  expect "list the clients" 200
  while IFS= read -r old; do
    [ -n "${old}" ] || continue
    cid=$(jq -r '.clientId' <<<"${old}")
    case "${cid}" in
      admin-cli)
        put_changed "client ${cid}" "/admin/realms/${REALM_ENC}/clients/$(jq -r '.id' <<<"${old}")" "${old}" \
          "$(jq -c '.directAccessGrantsEnabled = false' <<<"${old}")" ;;
      *)
        put_changed "client ${cid}" "/admin/realms/${REALM_ENC}/clients/$(jq -r '.id' <<<"${old}")" "${old}" \
          "$(jq -c '.enabled = false' <<<"${old}")" ;;
    esac
  done < <(jb -c --arg m "${MARKER}" --arg own "${CLIENT}" '.[] | del(.secret)
    | select(.clientId == "admin-cli" or .clientId == "account" or .clientId == "account-console"
             or .clientId == "security-admin-console"
             or (.attributes[$m] == "web" and (.clientId | ascii_downcase) != ($own | ascii_downcase)))')
}

# ── realm master ──────────────────────────────────────────────────

# no permanent lock: it would be a way to shut the administrator out
MASTER_ENFORCED='{
  "bruteForceProtected": true,
  "permanentLockout": false,
  "registrationAllowed": false
}'

ensure_master_realm() {
  local old new
  req GET "/admin/realms/master"
  expect "read realm master" 200
  old=${BODY}
  # frontendUrl: realm master is not published under the public URL. Sent back
  # whole: an update with a part of the attributes removes the others.
  new=$(jb -c --argjson e "${MASTER_ENFORCED}" --arg f "${CONSOLE_URL}" \
    '. + $e | if $f != "" then .attributes.frontendUrl = $f else del(.attributes.frontendUrl) end')
  put_changed "realm master" "/admin/realms/master" "${old}" "${new}" attributes
  # frontendUrl is part of the issuer: a token from before is no longer good
  TOKEN=""
}

# unusable settings leave the console off; the rest of the setup goes on
console_wanted() {
  local off="the Keycloak administration console stays off" ok=0
  case "${ADMIN_CONSOLE}" in
    true) ;;
    false) return 1 ;;
    *)
      err "KEYCLOAK_ADMIN_CONSOLE must be true or false; ${off}"
      return 1 ;;
  esac
  if [[ ! "${ADMIN_USER}" =~ ^[A-Za-z0-9][A-Za-z0-9._@-]{2,63}$ ]]; then
    err "KEYCLOAK_ADMIN_USER must be 3 to 64 letters, digits, dots, underscores, hyphens or at signs; ${off}"
    ok=1
  fi
  if [ -z "${KEYCLOAK_ADMIN_PASS}" ]; then
    err "KEYCLOAK_ADMIN_CONSOLE=true needs KEYCLOAK_ADMIN_PASS (at least 16 characters); ${off}"
    ok=1
  elif has_control "${KEYCLOAK_ADMIN_PASS}"; then
    err "KEYCLOAK_ADMIN_PASS must not contain control characters; ${off}"
    ok=1
  elif [ "$(nchars "${KEYCLOAK_ADMIN_PASS}")" -lt 16 ]; then
    err "KEYCLOAK_ADMIN_PASS is shorter than 16 characters; ${off}"
    ok=1
  elif declare -F keycloak_default_password >/dev/null && keycloak_default_password "${KEYCLOAK_ADMIN_PASS}"; then
    err "KEYCLOAK_ADMIN_PASS is a default value from var.env; ${off}"
    ok=1
  fi
  if [[ ! "${ADMIN_URL}" =~ ^https://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]]; then
    err "KEYCLOAK_ADMIN_URL must be the https address of the administration console (https://<name>[:<port>]/auth); ${off}"
    ok=1
  fi
  return "${ok}"
}

master_user_enabled() {
  req GET "/admin/realms/master/users/$1"
  expect "read user" 200
  req PUT "/admin/realms/master/users/$1" < <(jb -c --argjson e "$2" '.enabled = $e')
  expect "update user" 204
}

# Who can sign in with this account can sign in as every user of the mail
# system. Created disabled, then marked, then enabled: a run that ends in
# between can leave it unmarked, disabled and without a password. The next run
# takes such an account for its own, or it would never be disabled again.
ensure_console_admin() {
  local uid role mrole u managed found
  req GET "/admin/realms/master/roles/${MANAGED_ROLE}"
  if [ "${HTTP}" = "404" ]; then
    [ -n "${CONSOLE_URL}" ] || return 0
    req POST "/admin/realms/master/roles" < <(jq -cn --arg n "${MANAGED_ROLE}" \
      '{name: $n, description: "Marks the administrator account that the realm setup of the container created"}')
    expect "create role ${MANAGED_ROLE}" 201
    made "realm master: role ${MANAGED_ROLE} created"
    req GET "/admin/realms/master/roles/${MANAGED_ROLE}"
  fi
  expect "read role ${MANAGED_ROLE}" 200
  mrole=$(jb -c '{id, name}')
  req GET "/admin/realms/master/roles/${MANAGED_ROLE}/users?max=100"
  expect "read users of role ${MANAGED_ROLE}" 200
  managed=$(jb -c '[.[] | {id, username, enabled}]')

  if [ -z "${CONSOLE_URL}" ]; then
    # no console: the account this script created must not stay usable
    while read -r u; do
      [ -n "${u}" ] || continue
      master_user_enabled "$(jq -r '.id' <<<"${u}")" false
      made "realm master: administrator $(jq -r '.username' <<<"${u}"): enabled true -> false (the administration console is off)"
    done < <(jq -c '.[] | select(.enabled == true)' <<<"${managed}")
    return 0
  fi

  # created by this script under a former KEYCLOAK_ADMIN_USER
  while read -r u; do
    [ -n "${u}" ] || continue
    master_user_enabled "$(jq -r '.id' <<<"${u}")" false
    made "realm master: former administrator $(jq -r '.username' <<<"${u}"): enabled true -> false"
  done < <(jq -c --arg n "${ADMIN_USER,,}" '.[] | select(.enabled == true and (.username | ascii_downcase) != $n)' <<<"${managed}")

  req GET "/admin/realms/master/users?exact=true&username=$(enc "${ADMIN_USER}")"
  expect "look up administrator" 200
  uid=$(jb -r --arg n "${ADMIN_USER,,}" '[.[] | select((.username | ascii_downcase) == $n)][0].id // empty')
  if [ -z "${uid}" ]; then
    req POST "/admin/realms/master/users" < <(jq -cn '{username: env.SETUP_ADMIN_USER, enabled: false}')
    expect "create administrator ${ADMIN_USER}" 201
    req GET "/admin/realms/master/users?exact=true&username=$(enc "${ADMIN_USER}")"
    expect "look up administrator" 200
    uid=$(jb -r --arg n "${ADMIN_USER,,}" '[.[] | select((.username | ascii_downcase) == $n)][0].id // empty')
    [ -n "${uid}" ] || die "administrator ${ADMIN_USER} not found after creating it"
    req POST "/admin/realms/master/users/${uid}/role-mappings/realm" < <(printf '[%s]' "${mrole}")
    expect "mark administrator" 204
    master_user_enabled "${uid}" true
    made "realm master: administrator ${ADMIN_USER} created"
  elif [ "$(jb -r --arg id "${uid}" '.[] | select(.id == $id) | .enabled')" != "true" ]; then
    found=$(jq -r --arg id "${uid}" 'any(.[]; .id == $id)' <<<"${managed}")
    if [ "${found}" != "true" ]; then
      req GET "/admin/realms/master/users/${uid}/credentials"
      expect "read credentials of administrator" 200
      if [ "$(jb -r 'length')" = "0" ]; then
        req POST "/admin/realms/master/users/${uid}/role-mappings/realm" < <(printf '[%s]' "${mrole}")
        expect "mark administrator" 204
        made "realm master: administrator ${ADMIN_USER}: not marked -> marked as made by the realm setup (disabled and without a password, as a run leaves it that ends while it creates the account)"
      fi
    fi
    master_user_enabled "${uid}" true
    made "realm master: administrator ${ADMIN_USER}: enabled false -> true"
  fi
  req GET "/admin/realms/master/users/${uid}/role-mappings/realm"
  expect "read roles of administrator" 200
  if [ "$(jb -r 'any(.[]; .name == "admin")')" != "true" ]; then
    req GET "/admin/realms/master/roles/admin"
    expect "read role admin" 200
    role=$(jb -c '{id, name}')
    req POST "/admin/realms/master/users/${uid}/role-mappings/realm" < <(printf '[%s]' "${role}")
    expect "grant role admin" 204
    made "realm master: administrator ${ADMIN_USER}: role admin granted"
  fi
  # Written at every run, untried: a trial login would fail with a second
  # factor and count as a failed login after a change. A password Keycloak
  # refuses (password policy of realm master) must not hold up the rest.
  req PUT "/admin/realms/master/users/${uid}/reset-password" \
    < <(sjq -cn '{type: "password", temporary: false, value: env.KEYCLOAK_ADMIN_PASS}')
  if [ "${HTTP}" = "400" ]; then
    err "console administrator ${ADMIN_USER}: Keycloak does not accept KEYCLOAK_ADMIN_PASS ($(why)); the password of the account is unchanged"
  else
    expect "set password of administrator" 204
    log "console administrator ${ADMIN_USER}: password applied"
  fi
}

# ── one attempt ───────────────────────────────────────────────────

run_once() {
  local t0
  t0=$(now_ms)
  [ -n "${KEYCLOAK_SETUP_CLIENT_ID}" ] && [ -n "${KEYCLOAK_SETUP_CLIENT_SECRET}" ] \
    || die "KEYCLOAK_SETUP_CLIENT_ID / KEYCLOAK_SETUP_CLIENT_SECRET are not set"
  # the last request of a successful attempt deletes the account every request
  # depends on: nothing may be left to do after it that can fail
  if [ -n "${DONE_FILE}" ] && [ ! -w "${DONE_FILE%/*}" ]; then die "cannot write ${DONE_FILE}"; fi

  if [ "${SETUP_REALM}" != "true" ]; then
    # server unused: still look after realm master and remove the setup accounts
    wait_ready
    step drop_old_setup_accounts
    step ensure_master_realm
    step ensure_console_admin
    step drop_own_setup_account
    log "done: ${CHANGES} change(s) in $(($(now_ms) - t0)) ms (no realm is set up, the server runs unused)"
    if [ -n "${DONE_FILE}" ]; then : >"${DONE_FILE}"; fi
    return 0
  fi

  # Refused before anything is changed.
  [ -n "${KEYCLOAK_CLIENT_SECRET}" ] || die "KEYCLOAK_CLIENT_SECRET is not set"
  ! has_control "${KEYCLOAK_CLIENT_SECRET}" || die "KEYCLOAK_CLIENT_SECRET must not contain control characters"
  # grommunio Web sends the secret as it is and Keycloak decodes these two
  # characters in it: such a secret would be stored and never match
  [[ "${KEYCLOAK_CLIENT_SECRET}" != *[+%]* ]] || die "KEYCLOAK_CLIENT_SECRET must not contain a plus sign or a percent sign: Keycloak does not take them as written from grommunio Web (for example: openssl rand -hex 32)"
  [ "$(nchars "${KEYCLOAK_CLIENT_SECRET}")" -ge 32 ] || die "KEYCLOAK_CLIENT_SECRET is shorter than 32 characters (for example: openssl rand -hex 32)"
  [[ "${REALM}" =~ ^[A-Za-z0-9_-]{1,36}$ ]] || die "KEYCLOAK_REALM '${REALM}': letters, digits, underscores and hyphens only, 36 at most"
  [ "${REALM,,}" != "master" ] || die "KEYCLOAK_REALM must not be master: that realm administers the Keycloak server itself"
  [[ "${CLIENT}" =~ ^[A-Za-z0-9._-]+$ ]] || die "KEYCLOAK_CLIENT_ID '${CLIENT}': letters, digits, dots, underscores and hyphens only"
  case "${CLIENT,,}" in
    account|account-console|admin-cli|broker|realm-management|security-admin-console)
      die "KEYCLOAK_CLIENT_ID '${CLIENT}' is the name of a client that Keycloak creates in every realm; choose another one" ;;
  esac
  # grommunio Web (same origin as KEYCLOAK_URL) builds its callback as
  # https://<host>[:<port>]/web, host in lower case, no port 443. Spelled the
  # same way here: Keycloak compares strings.
  if [[ "${KEYCLOAK_URL:-}" =~ ^[Hh][Tt][Tt][Pp][Ss]://([^/?#@]+)(/.*)?$ ]]; then
    ORIGIN="https://${BASH_REMATCH[1],,}"
    ORIGIN=${ORIGIN%:443}
  else
    die "KEYCLOAK_URL '${KEYCLOAK_URL:-}' is not a URL like https://mail.example.com/auth/"
  fi
  [[ "${ORIGIN}" =~ ^https://[][a-z0-9.:-]+$ ]] || die "origin '${ORIGIN}' is not usable"
  REALM_ENC=$(enc "${REALM}")
  if console_wanted; then CONSOLE_URL=${ADMIN_URL%/}; fi

  wait_ready
  step drop_old_setup_accounts
  step ensure_realm
  step ensure_user_profile
  step ensure_required_actions_off
  step ensure_federation
  step ensure_web_client
  step ensure_other_clients
  step ensure_master_realm
  step ensure_console_admin
  step drop_own_setup_account
  log "done: ${CHANGES} change(s) in $(($(now_ms) - t0)) ms (realm ${REALM}, client ${CLIENT}, origin ${ORIGIN})"
  if [ -n "${DONE_FILE}" ]; then : >"${DONE_FILE}"; fi
}

# Each attempt runs in a subshell: an error ends the attempt, not the caller.
# A plain command, not the condition of an if or a loop: "set -e" stays on.
case "${1:-}" in
  --loop)
    if [ -n "${DONE_FILE}" ]; then rm -f "${DONE_FILE}"; fi
    while :; do
      set +e
      (
        set -e
        run_once
      )
      rc=$?
      set -e
      [ "${rc}" -eq 0 ] && exit 0
      log "attempt failed, next one in ${RETRY} s"
      sleep "${RETRY}"
    done ;;
  "")
    run_once ;;
  *)
    echo "usage: $0 [--loop]" >&2
    exit 2 ;;
esac
