#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Activates the Keycloak sign-in of grommunio Web and keeps it in step with
# the server: /etc/gromox/keycloak.json, bearer_pubkey, marker keycloak.active.
#   --start   one pass, run by configure.sh at container start
#   (none)    supervised loop: every 15 s until activated, then every 60 s
# Once activated only ENABLE_KEYCLOAK=false brings the password login back:
# a fallback would bypass a second factor configured in Keycloak.

. /home/common/helpers

RUN=/run/gromox-keycloak
# written by configure.sh; holds the client secret, which supervised programs
# do not get in their environment
SETTINGS="${RUN}/settings.json"
# what --start reported, so that the supervised program does not repeat it
STATE="${RUN}/watch.state"
# why the sign-in is not activated, for the line configure.sh writes
CAUSE="${RUN}/start.cause"
# last 401 for the client (time, text), read when the supervised program starts
REFUSED="${RUN}/client.refused"
# when the public address of the bundled Keycloak was last checked
ISSUER_SEEN="${RUN}/issuer.seen"
# when a server operated elsewhere last accepted the client
CLIENT_SEEN="${RUN}/client.seen"
# read by gromox at every logon
KEYFILE=/etc/gromox/bearer_pubkey
ORIGINFILE=/etc/gromox/bearer_pubkey.origin
WEBCONF=/etc/gromox/keycloak.json
MARKER=/etc/gromox/keycloak.active
ACCEPT=/etc/gromox/keycloak.accept-key
# seconds between two looks: while something is wrong, and otherwise
RETRY=15
INTERVAL=60
# seconds from container start that the bundled Keycloak gets to come up
STARTUP=180
# seconds until a server operated elsewhere is asked about the client again
CLIENT_AGAIN=3600

START=0
if [ "${1:-}" = "--start" ]; then START=1; fi

if [ "${START}" = 1 ]; then
  log() { logmsg "keycloak-watch: $*"; }
else
  # supervisord keeps the output in a file: also to the log of the container
  # (standard output of process 1), unless LOG_TO_STDOUT sends it there anyway
  log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') keycloak-watch: $*"
    echo "${line}"
    if [ "${LOG_TO_STDOUT:-false}" != "true" ]; then
      { echo "${line}" >> /proc/1/fd/1; } 2>/dev/null || true
    fi
  }
fi

# ── messages ──────────────────────────────────────────────────────
# report KEY TEXT: log TEXT when it changed under KEY, and again after an hour
declare -A SAID SAID_AT
report() {
  local now text="${2//[[:cntrl:]]/ }"
  now=$(date +%s)
  if [ "${SAID[$1]:-}" != "${text}" ] || [ $((now - ${SAID_AT[$1]:-0})) -ge 3600 ]; then
    log "${text}"
    SAID[$1]="${text}"
    SAID_AT[$1]="${now}"
  fi
}
# settled KEY [TEXT]: what was reported under KEY is over; say TEXT once
settled() {
  if [ -n "${SAID[$1]:-}" ]; then
    if [ -n "${2:-}" ]; then log "$2"; fi
    unset "SAID[$1]" "SAID_AT[$1]"
  fi
}
save_said() {
  local k
  for k in "${!SAID[@]}"; do
    printf '%s\t%s\t%s\n' "${k}" "${SAID_AT[$k]}" "${SAID[$k]}"
  done > "${STATE}" 2>/dev/null || true
}
load_said() {
  local k at text
  [ -r "${STATE}" ] || return 0
  while IFS=$'\t' read -r k at text; do
    # no leading zero: bash would read the number as octal
    case "${at}" in ''|0?*|*[!0-9]*) continue ;; esac
    if [ -n "${k}" ] && [ -n "${text}" ]; then
      SAID[$k]="${text}"
      SAID_AT[$k]="${at}"
    fi
  done < "${STATE}"
}
# waiting CAUSE: with --start the line is left to configure.sh (${CAUSE})
waiting() {
  local cause="${1//[[:cntrl:]]/ }"
  if [ "${START}" = 1 ]; then
    if [ "${OUT_OF_TIME}" = 1 ]; then
      cause="the look at Keycloak was not completed in the time the start of the container may spend on it; keycloak-watch goes on with it"
    fi
    printf '%s\n' "${cause}" > "${CAUSE}" 2>/dev/null || true
    SAID[main]="Keycloak sign-in: not active yet: ${cause}; grommunio Web uses password login"
    SAID_AT[main]=$(date +%s)
  else
    report main "Keycloak sign-in: not active yet: ${cause}; grommunio Web uses password login"
  fi
}

# container_age: from the kernel, because a restarted container keeps its files
container_age() {
  local up stat tck n
  local -a field
  { read -r up _ < /proc/uptime && read -r stat < /proc/1/stat; } 2>/dev/null || return 1
  # the program name may contain blanks; the 20th field after it is the start
  read -r -a field <<< "${stat##*) }"
  up="${up%%.*}"
  tck=$(getconf CLK_TCK 2>/dev/null)
  for n in "${up}" "${field[19]:-}" "${tck:=100}"; do
    case "${n}" in ''|*[!0-9]*) return 1 ;; esac
  done
  [ "${tck}" -gt 0 ] || return 1
  # lxcfs, sysbox: /proc/uptime counts from the start of the container,
  # process 1 from the boot of the host; a negative difference tells nothing
  n=$(( up - field[19] / tck ))
  [ "${n}" -ge 0 ] || return 1
  echo "${n}"
}
starting() {
  local age
  [ "${MODE}" = "bundled" ] || return 1
  age=$(container_age) || return 1
  [ "${age}" -lt "${STARTUP}" ]
}

# ── requests ──────────────────────────────────────────────────────
now_us() {
  local t="${EPOCHREALTIME:-}"
  if [ -z "${t}" ]; then t="$(date +%s).000000"; fi
  echo "${t/[.,]/}"
}
# --start: requests end at KEYCLOAK_WATCH_DEADLINE (microseconds since the
# epoch, set by configure.sh); status 1 with less than half a second left
OUT_OF_TIME=0
request_time() {
  local left
  CONNECT=3
  TOTAL=8
  if [ "${START}" != 1 ]; then return 0; fi
  case "${KEYCLOAK_WATCH_DEADLINE:-}" in ''|*[!0-9]*) return 0 ;; esac
  left=$(( (KEYCLOAK_WATCH_DEADLINE - $(now_us)) / 1000 ))
  if [ "${left}" -lt 500 ]; then return 1; fi
  if [ "${left}" -lt 8000 ]; then TOTAL=$(printf '%d.%03d' $((left / 1000)) $((left % 1000))); fi
  if [ "${left}" -lt 3000 ]; then CONNECT="${TOTAL}"; fi
  return 0
}
# kc_curl ARGUMENT...: like grommunio Web, no proxy and no redirects followed
kc_curl() {
  if ! request_time; then
    OUT_OF_TIME=1
    echo "no time left for this request" > "${WORK}/curl.err"
    return 28
  fi
  curl --noproxy '*' --connect-timeout "${CONNECT}" --max-time "${TOTAL}" --max-filesize 1048576 -sS "$@" 2>"${WORK}/curl.err"
}
# without the time curl names, so that report sees the same text again
curl_error() {
  head -n 1 "${WORK}/curl.err" 2>/dev/null |
    sed -E -e 's/^curl: //' -e 's/ after [0-9]+ (ms|milliseconds)//' | cut -c1-200
}

# ── key ───────────────────────────────────────────────────────────
# one line of base64 of the stored key; nothing when there is none
stored_key() { [ -s "${KEYFILE}" ] && grep -v '^-----' "${KEYFILE}" 2>/dev/null | tr -d ' \t\r\n'; }
# keycloak-accept-key computes the same value
fingerprint() { printf '%s' "$1" | sha256sum | cut -c1-16; }

# valid_key BASE64: an RSA public key of at least 2048 bit, which is what
# gromox can use. Leaves it as PEM in ${WORK}/key.pem.
valid_key() {
  local bits
  [ -n "$1" ] || return 1
  case "$1" in *[!A-Za-z0-9+/=]*) return 1 ;; esac
  { echo "-----BEGIN PUBLIC KEY-----"; printf '%s\n' "$1" | fold -w 64; echo "-----END PUBLIC KEY-----"; } \
    > "${WORK}/key.pem" 2>/dev/null || return 1
  bits=$(openssl rsa -pubin -in "${WORK}/key.pem" -noout -text 2>/dev/null | sed -n 's/^Public-Key: (\([0-9]*\) bit).*/\1/p')
  [ -n "${bits}" ] && [ "${bits}" -ge 2048 ]
}

cert_key() {
  { echo "-----BEGIN CERTIFICATE-----"; tr -d ' \t\r\n' | fold -w 64; echo; echo "-----END CERTIFICATE-----"; } \
    > "${WORK}/cert.pem" 2>/dev/null || return 1
  openssl x509 -in "${WORK}/cert.pem" -pubkey -noout 2>/dev/null | grep -v '^-----' | tr -d ' \t\r\n'
}

# fetch_key: KEY = "public_key" of the realm document, the key that signs now
fetch_key() {
  local out code rc name
  KEY=""
  WHY=""
  KEY_SOURCE=realm
  out=$(kc_curl -o "${WORK}/realm.json" -w '%{http_code} %{redirect_url}' "${ORIGIN}"); rc=$?
  if [ "${rc}" -ne 0 ]; then
    WHY="Could not fetch bearer public key from ${ORIGIN}: $(curl_error)"
    return 1
  fi
  code="${out%% *}"
  case "${code}" in
    200)
      # a server operated elsewhere may answer for the realm under another
      # spelling (case, %20 for a blank): there any realm name passes
      name=$(jq -r '.realm | strings' "${WORK}/realm.json" 2>/dev/null)
      if [ "${name}" = "${REALM}" ] || { [ "${MODE}" = "external" ] && [ -n "${name}" ]; }; then
        KEY=$(jq -r '.public_key // empty' "${WORK}/realm.json" 2>/dev/null | tr -d ' \t\r\n')
        if valid_key "${KEY}"; then return 0; fi
      fi
      WHY="Could not fetch bearer public key from ${ORIGIN}: the answer is not the document of realm ${REALM} with an RSA key of at least 2048 bit" ;;
    30?) WHY="Could not fetch bearer public key from ${ORIGIN}: redirect to ${out#* } (HTTP ${code}); KEYCLOAK_URL has to be the address the server answers under" ;;
    404) WHY="Could not fetch bearer public key from ${ORIGIN}: HTTP 404, realm ${REALM} does not exist"
         if [ ! -e "${MARKER}" ]; then WHY="${WHY} (yet)"; fi ;;
    503) WHY="Could not fetch bearer public key from ${ORIGIN}: HTTP 503, Keycloak is starting" ;;
    *)   WHY="Could not fetch bearer public key from ${ORIGIN}: HTTP ${code}" ;;
  esac
  KEY=""
  # a server operated elsewhere may not publish the realm document: its key
  # list serves when it names exactly one RS256 signing key
  if [ "${MODE}" = "external" ] && fetch_key_list; then return 0; fi
  return 1
}
fetch_key_list() {
  local code n
  code=$(kc_curl -o "${WORK}/keys.json" -w '%{http_code}' "${ORIGIN}/protocol/openid-connect/certs") || return 1
  [ "${code}" = "200" ] || return 1
  n=$(jq -r '[.keys[]? | select(.alg == "RS256" and .use == "sig")] | length' "${WORK}/keys.json" 2>/dev/null)
  if [ "${n}" != "1" ]; then
    WHY="${WHY}; the key list of the realm names ${n:-no} RS256 signing keys, not exactly one"
    return 1
  fi
  KEY=$(jq -r '[.keys[]? | select(.alg == "RS256" and .use == "sig")][0].x5c[0]? // empty' "${WORK}/keys.json" 2>/dev/null | cert_key)
  if ! valid_key "${KEY}"; then
    KEY=""
    WHY="${WHY}; the RS256 key of the key list of the realm is not usable either"
    return 1
  fi
  KEY_SOURCE=list
  return 0
}

# key_listed BASE64 [REALM_URL]: status 0 yes, 1 no, 2 list could not be read
key_listed() {
  local code cert
  code=$(kc_curl -o "${WORK}/keys.json" -w '%{http_code}' "${2:-${ORIGIN}}/protocol/openid-connect/certs") || return 2
  if [ "${code}" != "200" ]; then
    echo "HTTP ${code}" > "${WORK}/curl.err"
    return 2
  fi
  if ! jq -e '.keys | type == "array"' "${WORK}/keys.json" >/dev/null 2>&1; then
    echo "the answer is not a key list" > "${WORK}/curl.err"
    return 2
  fi
  while IFS= read -r cert; do
    [ -n "${cert}" ] || continue
    if [ "$(printf '%s' "${cert}" | cert_key)" = "$1" ]; then return 0; fi
  done < <(jq -r '.keys[]? | .x5c[0]? // empty' "${WORK}/keys.json" 2>/dev/null | head -n 32)
  return 1
}

# /etc/gromox belongs to the account of the admin interface: temporary names
# nobody can guess (mktemp), renames that never enter a directory (mv -T).
# A directory in the place of a file stays as it is.

is_dir() { [ -d "$1" ] && [ ! -L "$1" ]; }
in_the_way() {
  local f
  for f in "$@"; do
    if is_dir "${f}"; then
      echo ": ${f} is a directory"
      return 0
    fi
  done
}

write_note() {
  local note
  if is_dir "${ORIGINFILE}"; then return 1; fi
  note=$(mktemp "${ORIGINFILE}.tmp.XXXXXX" 2>/dev/null) || return 1
  if printf '%s\n' "${ORIGIN}" > "${note}" && chmod 0644 "${note}" && mv -fT "${note}" "${ORIGINFILE}" 2>/dev/null; then return 0; fi
  rm -f "${note}"
  return 1
}

# install_key BASE64: by rename, so that gromox never reads half a file. The
# note (bearer_pubkey.origin) comes first: configure.sh removes bearer_pubkey
# with ENABLE_KEYCLOAK=false only when the note or the marker exists.
install_key() {
  local tmp
  valid_key "$1" || return 1
  if is_dir "${KEYFILE}"; then return 1; fi
  tmp=$(mktemp "${KEYFILE}.tmp.XXXXXX" 2>/dev/null) || return 1
  if cat "${WORK}/key.pem" > "${tmp}" && chmod 0644 "${tmp}" && write_note && mv -fT "${tmp}" "${KEYFILE}" 2>/dev/null; then
    return 0
  fi
  rm -f "${tmp}"
  return 1
}

# ── keycloak.json ─────────────────────────────────────────────────
# put_webconf FILE: read by grommunio Web (the php-fpm pool runs as groweb)
put_webconf() {
  if is_dir "${WEBCONF}"; then
    rm -f "$1"
    return 1
  fi
  if [ -s "$1" ] && cmp -s "$1" "${WEBCONF}" 2>/dev/null && [ "$(stat -c '%U:%G %a' "${WEBCONF}" 2>/dev/null)" = "root:groweb 640" ]; then
    rm -f "$1"
    return 0
  fi
  if [ -s "$1" ] && chown root:groweb "$1" && chmod 0640 "$1" && mv -fT "$1" "${WEBCONF}" 2>/dev/null; then return 0; fi
  rm -f "$1"
  return 1
}
# a public client gets an empty secret: that is what grommunio Web sends for it
write_webconf() {
  local tmp
  tmp=$(mktemp "${WEBCONF}.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! jq --arg key "$1" '.keycloak_json | .credentials.secret //= "" | ."realm-public-key" = $key' "${SETTINGS}" > "${tmp}" 2>/dev/null; then
    rm -f "${tmp}"
    return 1
  fi
  put_webconf "${tmp}"
}
# {}: grommunio Web accepts no password and says that sign-in is not available
write_placeholder() {
  local tmp
  tmp=$(mktemp "${WEBCONF}.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! printf '{}\n' > "${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  put_webconf "${tmp}"
}
keep_webconf() {
  if [ -n "$1" ]; then
    if write_webconf "$1"; then settled webconf; else report webconf "ERROR: could not write ${WEBCONF}$(in_the_way "${WEBCONF}")"; fi
  else
    if write_placeholder; then settled webconf; else report webconf "ERROR: could not write ${WEBCONF}$(in_the_way "${WEBCONF}")"; fi
  fi
}

# ── the public address ────────────────────────────────────────────
# public_check: the public address as grommunio Web reaches it. Status 1 no
# usable answer, 2 another issuer, 3 (bundled) its key list does not name
# KEY: most likely another server answers there. PUBLIC_WHY says what was seen.
PUBLIC_WHY=""
PUBLIC_HINT=""
public_check() {
  local code rc issuer again want="${URL}realms/${REALM}"
  PUBLIC_HINT=""
  code=$(kc_curl -o "${WORK}/oidc.json" -w '%{http_code}' "${want}/.well-known/openid-configuration"); rc=$?
  if [ "${rc}" -ne 0 ]; then
    PUBLIC_WHY="${URL} is not reachable from inside gromox-core ($(curl_error)); grommunio Web's sign-in needs it"
    return 1
  fi
  if [ "${code}" != "200" ]; then
    PUBLIC_WHY="${URL} answers HTTP ${code} for the discovery document of realm ${REALM} from inside gromox-core; grommunio Web's sign-in needs it"
    return 1
  fi
  issuer=$(jq -r '.issuer // empty' "${WORK}/oidc.json" 2>/dev/null)
  if [ "${issuer}" != "${want}" ]; then
    PUBLIC_WHY="the discovery document at ${want} names the issuer '${issuer}', not ${want}"
    return 2
  fi
  if [ "${MODE}" != "bundled" ]; then return 0; fi
  key_listed "${KEY}" "${want}"; rc=$?
  if [ "${rc}" -eq 0 ]; then return 0; fi
  if [ "${rc}" -ne 1 ]; then
    PUBLIC_WHY="the key list of realm ${REALM} under the public address ${URL} cannot be read from inside gromox-core ($(curl_error)); it shows whether that address is the Keycloak of this installation"
    return 1
  fi
  # only a complete comparison says that the key is missing
  if ! jq -e '(.keys | length) <= 32 and all(.keys[]; .kty != "RSA" or ((.x5c[0]? // "") != ""))' "${WORK}/keys.json" >/dev/null 2>&1; then
    PUBLIC_WHY="the key list of realm ${REALM} under the public address ${URL} cannot be compared with the signing key of Keycloak (more than 32 keys, or an RSA key without its certificate)"
    return 1
  fi
  # the realm may have changed its signing key since this look read it
  again=$(kc_curl -o "${WORK}/realm2.json" -w '%{http_code}' "${ORIGIN}") || again=""
  if [ "${again}" != "200" ] ||
     [ "$(jq -r '.public_key // empty' "${WORK}/realm2.json" 2>/dev/null | tr -d ' \t\r\n')" != "${KEY}" ]; then
    PUBLIC_WHY="the signing key of realm ${REALM} changed or could not be read once more while the key list under the public address ${URL} was compared with it"
    return 1
  fi
  PUBLIC_WHY="the key list of realm ${REALM} under the public address ${URL} does not name the signing key ($(fingerprint "${KEY}")) that Keycloak presents inside the container network, at ${ORIGIN}"
  PUBLIC_HINT="Values of KEYCLOAK_URL, KEYCLOAK_REALM and KEYCLOAK_CLIENT_ID that are left from a server operated elsewhere have to be removed; otherwise KEYCLOAK_URL has to be the address under which browsers reach this installation, and it has to lead there from inside gromox-core as well"
  return 3
}

CLIENT_WHY=""
CLIENT_401_AT=0
CLIENT_OK_AT=0
# the public address answered the last request about the client
CLIENT_ANSWERED=0
client_check() {
  local now
  now=$(date +%s)
  # Keycloak logs every refused attempt: wait 5 minutes after a 401
  if ! passed "${CLIENT_401_AT}" 300; then return 1; fi
  if client_ask; then
    CLIENT_WHY=""
    CLIENT_401_AT=0
    CLIENT_OK_AT="${now}"
    rm -f "${REFUSED}"
    if [ "${MODE}" = "external" ]; then echo "${now}" > "${CLIENT_SEEN}" 2>/dev/null || true; fi
    return 0
  fi
  rm -f "${CLIENT_SEEN}"
  return 1
}
client_refused() {
  CLIENT_401_AT="$1"
  CLIENT_WHY="$2"
  # grommunio Web sends the client id as it is; Keycloak decodes it and takes
  # it to end at the first colon
  if jq -e '.keycloak_json.resource | (contains("+") or contains("%") or contains(":"))' "${SETTINGS}" >/dev/null 2>&1; then
    CLIENT_WHY="${CLIENT_WHY}. KEYCLOAK_CLIENT_ID contains a plus sign, a percent sign or a colon, which Keycloak does not take as grommunio Web sends them: that can be the cause. Use a client whose id has none of these characters"
  fi
  printf '%s\n%s\n' "$1" "${CLIENT_WHY//[[:cntrl:]]/ }" > "${REFUSED}" 2>/dev/null || true
}
# client_ask: does Keycloak accept the client? Asked as grommunio Web
# authenticates (HTTP Basic), changing nothing: an introspection of a token
# that is none (200 or 401). A public client gets 403 there: without a
# secret, or when a server operated elsewhere says neither, the token address
# with a code that is none (400 invalid_grant when the client is accepted).
client_ask() {
  local code rc secret=1 seen="" error
  local base="${URL}realms/${REALM}/protocol/openid-connect"
  if jq -e '(.keycloak_json.credentials.secret // "") == ""' "${SETTINGS}" >/dev/null 2>&1; then secret=0; fi
  # the credentials go in a file only root can read, not in the argument list
  if ! ( umask 077
         jq -r '"header = \"Authorization: Basic " + ((.keycloak_json.resource + ":" + (.keycloak_json.credentials.secret // "")) | @base64) + "\""' \
           "${SETTINGS}" > "${WORK}/client.cfg" 2>/dev/null ); then
    rm -f "${WORK}/client.cfg"
    CLIENT_WHY="could not read the client id and secret from ${SETTINGS}"
    return 1
  fi
  if [ "${secret}" = 1 ]; then
    code=$(kc_curl -o /dev/null -w '%{http_code}' -K "${WORK}/client.cfg" --data 'token=none' "${base}/token/introspect"); rc=$?
    if [ "${rc}" -ne 0 ]; then
      rm -f "${WORK}/client.cfg"
      CLIENT_ANSWERED=0
      CLIENT_WHY="${URL} is not reachable from inside gromox-core ($(curl_error)); grommunio Web's sign-in needs it"
      return 1
    fi
    CLIENT_ANSWERED=1
    case "${code}" in
      200) rm -f "${WORK}/client.cfg"
           return 0 ;;
      401) rm -f "${WORK}/client.cfg"
           CLIENT_WHY="Keycloak does not accept client '${CLIENT}' with the configured secret (HTTP 401): the realm is not set up completely yet, or KEYCLOAK_CLIENT_SECRET is not the secret of that client"
           if jq -e '.keycloak_json.credentials.secret | (contains("+") or contains("%"))' "${SETTINGS}" >/dev/null 2>&1; then
             CLIENT_WHY="${CLIENT_WHY}. KEYCLOAK_CLIENT_SECRET contains a plus sign or a percent sign, which Keycloak does not take as grommunio Web sends them (a plus sign arrives as a blank, a percent sign begins an escape): that can be the cause. Give the client a secret without these two characters"
           fi
           client_refused "$(date +%s)" "${CLIENT_WHY}"
           return 1 ;;
    esac
    if [ "${MODE}" != "external" ]; then
      rm -f "${WORK}/client.cfg"
      CLIENT_WHY="the token introspection of realm ${REALM} at ${URL} answers HTTP ${code} to client '${CLIENT}'"
      return 1
    fi
    seen="; its token introspection answers HTTP ${code}"
  fi
  # no field client_id: Keycloak would take the client from it, and grommunio
  # Web renews its tokens without that field
  code=$(kc_curl -o "${WORK}/token.json" -w '%{http_code}' -K "${WORK}/client.cfg" --data 'grant_type=authorization_code' \
           --data 'code=none' "${base}/token"); rc=$?
  rm -f "${WORK}/client.cfg"
  if [ "${rc}" -ne 0 ]; then
    CLIENT_ANSWERED=0
    CLIENT_WHY="${URL} is not reachable from inside gromox-core ($(curl_error)); grommunio Web's sign-in needs it"
    return 1
  fi
  CLIENT_ANSWERED=1
  error=$(jq -r '.error | strings' "${WORK}/token.json" 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9_. -' | cut -c1-40)
  if [ "${code}" = "400" ] && [ "${error}" = "invalid_grant" ]; then return 0; fi
  if [ "${code}" = "401" ]; then
    if [ "${secret}" = 1 ]; then
      client_refused "$(date +%s)" "Keycloak does not accept client '${CLIENT}' with the configured secret at its token address (HTTP 401)${seen}"
    else
      client_refused "$(date +%s)" "Keycloak does not accept client '${CLIENT}' without a secret (HTTP 401): KEYCLOAK_CLIENT_SECRET is empty, which fits only a public client that the realm knows and has enabled"
    fi
    return 1
  fi
  CLIENT_WHY="the token address of realm ${REALM} at ${URL} answers HTTP ${code}${error:+ (${error})} to client '${CLIENT}'${seen}"
  return 1
}

# ── one look at Keycloak ──────────────────────────────────────────
# no redirection to the name itself: it would follow a link placed there
make_marker() {
  local tmp
  rm -f "${MARKER}".tmp.*
  tmp=$(mktemp "${MARKER}.tmp.XXXXXX" 2>/dev/null) || return 1
  if mv -fT "${tmp}" "${MARKER}" 2>/dev/null; then return 0; fi
  rm -f "${tmp}"
  return 1
}

# passed TIME SECONDS: also when TIME lies in the future (clock set back)
passed() {
  local age=$(( $(date +%s) - $1 ))
  [ "${age}" -ge "$2" ] || [ "${age}" -lt 0 ]
}

ISSUER_AT=0
issuer_seen() {
  ISSUER_AT=$(date +%s)
  echo "${ISSUER_AT}" > "${ISSUER_SEEN}" 2>/dev/null || true
}
# issuer_check: once an hour while activated (bundled). Finds a Keycloak that
# was started for another public address (it answers and accepts the client
# all the same) and another server answering there. Warnings only.
issuer_check() {
  local rc
  if ! passed "${ISSUER_AT}" 3600; then return 0; fi
  public_check; rc=$?
  issuer_seen
  case "${rc}" in
    0) settled issuer "the discovery document at ${URL}realms/${REALM} names that address as its issuer again"
       settled pubkey "the key list of realm ${REALM} under the public address ${URL} names the signing key of Keycloak again" ;;
    2) report issuer "WARNING: ${PUBLIC_WHY}. Keycloak was started for another public address and refuses the sign-in of grommunio Web until gromox-keycloak is recreated with the settings of gromox-core (docker compose up -d)" ;;
    3) settled issuer "the discovery document at ${URL}realms/${REALM} names that address as its issuer again"
       report pubkey "WARNING: ${PUBLIC_WHY}. Most likely the public address does not lead to the Keycloak of this installation, and then nobody can complete a sign-in to grommunio Web. ${PUBLIC_HINT}" ;;
  esac
}

# Not activated. Status 0 when this look activated the sign-in.
# KEY_SEEN: looks in a row that got a key.
KEY_SEEN=0
look_inactive() {
  local rc
  if [ "${MODE}" = "bundled" ] && [ "${LDAP_ALLOW}" != "true" ] && [ "${LDAP_USERS}" != "0" ]; then
    if [ "${LDAP_USERS}" -gt 0 ] 2>/dev/null; then
      waiting "${LDAP_USERS} mailboxes authenticate against LDAP, which the bundled Keycloak does not ask (see the ERROR line of the start of the container)"
    else
      waiting "the mailboxes that authenticate against LDAP could not be counted when the container started, and KEYCLOAK_LDAP_USERS=allow is not set"
    fi
    return 1
  fi
  if [ "${MODE}" = "bundled" ]; then
    case "${ACCOUNT}" in
      failed)
        waiting "the account of Keycloak on the grommunio database could not be set up or checked when gromox-core started (see the ERROR lines of the start of the container); gromox-core has to be started once more"
        return 1 ;;
      refused)
        waiting "KEYCLOAK_GROMOX_MYSQL_USER holds a name that gromox-core refused for the account of Keycloak (see the ERROR line of the start of the container)"
        return 1 ;;
    esac
  fi
  if ! fetch_key; then
    KEY_SEEN=0
    waiting "${WHY}"
    return 1
  fi
  KEY_SEEN=$((KEY_SEEN + 1))
  # The rest waits for the next look: with --start the public address of the
  # bundled Keycloak is not served yet, and a realm that has just appeared
  # may lack its client (a refused client check repeats only after 5 minutes).
  if { [ "${START}" = 1 ] && [ "${MODE}" = "bundled" ]; } || { [ "${START}" != 1 ] && [ "${KEY_SEEN}" -lt 2 ]; }; then
    waiting "Keycloak answers at ${ORIGIN}; its public address ${URL} and the client of grommunio Web are checked with the next look"
    return 1
  fi
  if [ "${MODE}" = "bundled" ]; then
    public_check; rc=$?
    if [ "${rc}" -eq 3 ]; then
      waiting "${PUBLIC_WHY}. Most likely the public address does not lead to the Keycloak of this installation. ${PUBLIC_HINT}"
      return 1
    elif [ "${rc}" -ne 0 ]; then
      waiting "${PUBLIC_WHY}"
      return 1
    fi
  else
    public_check; rc=$?
    if [ "${rc}" -eq 2 ]; then
      report issuer "WARNING: ${PUBLIC_WHY}. grommunio Web does not compare the issuer"
    else
      settled issuer
    fi
  fi
  # a directory in the way: do not ask Keycloak about the client either
  if [ -n "$(in_the_way "${KEYFILE}" "${ORIGINFILE}")" ]; then
    waiting "could not write ${KEYFILE}$(in_the_way "${KEYFILE}" "${ORIGINFILE}")"
    return 1
  fi
  if is_dir "${WEBCONF}"; then
    waiting "could not write ${WEBCONF}$(in_the_way "${WEBCONF}")"
    return 1
  fi
  if ! client_check; then
    waiting "${CLIENT_WHY}"
    return 1
  fi
  if ! install_key "${KEY}"; then
    waiting "could not write ${KEYFILE}$(in_the_way "${KEYFILE}" "${ORIGINFILE}")"
    return 1
  fi
  if ! write_webconf "${KEY}"; then
    rm -f "${KEYFILE}" "${ORIGINFILE}"
    waiting "could not write ${WEBCONF}$(in_the_way "${WEBCONF}")"
    return 1
  fi
  # without the marker the next look activates again; grommunio Web uses
  # Keycloak from here on either way
  make_marker || log "ERROR: could not create ${MARKER}"
  rm -f "${CAUSE}"
  unset "SAID[main]" "SAID_AT[main]"
  CLIENT_DUE=0
  if [ "${MODE}" = "bundled" ]; then issuer_seen; fi
  if [ "${KEY_SOURCE}" = list ]; then
    log "the realm document of ${REALM} gives no usable key: the signing key comes from the key list of the realm, which names exactly one RS256 key"
  fi
  log "Keycloak sign-in activated: grommunio Web signs in through ${URL} (realm ${REALM}, signing key $(fingerprint "${KEY}")) and accepts no password from now on. The way back is ENABLE_KEYCLOAK=false and a restart of gromox-core."
  return 0
}

# with a new key gromox no longer accepts the token of a running session
REPLACED="Users who are signed in to grommunio Web see \"Session expired\" with their next click and sign in again; loading the page anew instead signs them in without a password while Keycloak still has their session"

# new_key OLD: the realm presents KEY, not the stored key OLD. Status 0 when
# KEY was taken over. The bundled Keycloak needs a rotation (the realm still
# lists OLD) or keycloak-accept-key: its database may have been replaced.
new_key() {
  local old_fp new_fp rc
  old_fp=$(fingerprint "$1")
  new_fp=$(fingerprint "${KEY}")
  if [ "${MODE}" != "bundled" ]; then
    if ! install_key "${KEY}"; then
      report key "ERROR: could not write ${KEYFILE}$(in_the_way "${KEYFILE}" "${ORIGINFILE}")"
      return 1
    fi
    keep_webconf "${KEY}"
    settled key
    log "realm ${REALM} has a new signing key (${old_fp} -> ${new_fp}): ${KEYFILE} replaced. ${REPLACED}"
    return 0
  fi
  if [ -f "${ACCEPT}" ] && [ -s "${ACCEPT}" ]; then
    if [ "$(head -n 1 "${ACCEPT}" 2>/dev/null | tr -d ' \t\r\n')" = "${new_fp}" ]; then
      if ! install_key "${KEY}"; then
        report key "ERROR: could not write ${KEYFILE}$(in_the_way "${KEYFILE}" "${ORIGINFILE}")"
        return 1
      fi
      keep_webconf "${KEY}"
      rm -f "${ACCEPT}"
      settled key
      log "signing key ${new_fp} of realm ${REALM} accepted with keycloak-accept-key: ${KEYFILE} replaced (previous key ${old_fp}). ${REPLACED}"
      return 0
    fi
    log "WARNING: keycloak-accept-key named another key than the one realm ${REALM} presents (${new_fp}): ignored"
    rm -f "${ACCEPT}"
  fi
  key_listed "$1"; rc=$?
  case "${rc}" in
    0)
      if ! install_key "${KEY}"; then
        report key "ERROR: could not write ${KEYFILE}$(in_the_way "${KEYFILE}" "${ORIGINFILE}")"
        return 1
      fi
      keep_webconf "${KEY}"
      settled key
      log "realm ${REALM} has a new signing key (${old_fp} -> ${new_fp}) and still lists the previous one, a key rotation: ${KEYFILE} replaced. ${REPLACED}"
      return 0 ;;
    1)
      report key "ERROR: realm ${REALM} presents a new signing key (${new_fp}) and no longer lists the stored one. Either the Keycloak database was replaced or reset (second factors and other settings that existed only in Keycloak are then gone), or the previous key was removed from the realm or disabled there. To continue with the new key run: docker exec gromox-core /home/scripts/keycloak-accept-key ${new_fp}"
      return 1 ;;
    *)
      report key "WARNING: realm ${REALM} presents a new signing key (${new_fp}), and its key list could not be read to tell a rotation from a new database ($(curl_error)). The stored key (${old_fp}) stays"
      return 1 ;;
  esac
}

# Activated. Status 0 when nothing is wrong with the key.
# CLIENT_DUE: the client is to be asked for. Keycloak logs every such
# request, so not while all is well; a server operated elsewhere again after
# an hour, because its client can change without a restart of this container.
CLIENT_DUE=1
look_active() {
  local old
  old=$(stored_key)
  # the file is what keeps grommunio Web from accepting passwords
  if [ ! -e "${WEBCONF}" ]; then keep_webconf "${old}"; fi
  if ! fetch_key; then
    # --start: the time may be up before Keycloak was asked at all
    if [ "${OUT_OF_TIME}" = 1 ]; then return 1; fi
    if starting; then
      # one line for the whole wait: the reason changes while Keycloak comes up
      if [ -z "${SAID[start]:-}" ]; then
        report start "the sign-in is waiting for Keycloak at ${ORIGIN}, which does not answer yet; nobody can sign in to grommunio Web until it does. (${WHY})"
      fi
    else
      unset "SAID[start]" "SAID_AT[start]"
      report main "ERROR: Keycloak does not answer at ${ORIGIN}; nobody can sign in to grommunio Web until it is back, and users who are signed in lose their session when its token is due for renewal (within five minutes with the token lifetime Keycloak sets by default). Password login needs ENABLE_KEYCLOAK=false and a restart of gromox-core. (${WHY})"
    fi
    return 1
  fi
  # Keycloak was away: the client and the public address are looked at now.
  # A restart of Keycloak is the moment at which that address can change.
  if [ -n "${SAID[main]:-}${SAID[start]:-}" ]; then
    CLIENT_DUE=1
    ISSUER_AT=0
  fi
  settled start "Keycloak answers at ${ORIGIN}"
  settled main "Keycloak answers again at ${ORIGIN}"
  if [ "${KEY_SOURCE}" = list ]; then
    report list "the realm document of ${REALM} gives no usable key: the signing key comes from the key list of the realm, which names exactly one RS256 key"
  else
    settled list
  fi
  if [ -z "${old}" ]; then
    if ! install_key "${KEY}"; then
      report key "ERROR: could not write ${KEYFILE}$(in_the_way "${KEYFILE}" "${ORIGINFILE}")"
      return 1
    fi
    keep_webconf "${KEY}"
    settled key
    CLIENT_DUE=1
    if [ -n "${SAID[webconf]:-}" ]; then
      log "signing key of realm ${REALM} stored ($(fingerprint "${KEY}"))"
    else
      log "signing key of realm ${REALM} stored ($(fingerprint "${KEY}")): grommunio Web signs in through ${URL}"
    fi
  elif [ "${KEY}" != "${old}" ]; then
    new_key "${old}" || return 1
    CLIENT_DUE=1
  else
    settled key
    if [ -e "${ACCEPT}" ]; then rm -f "${ACCEPT}" 2>/dev/null; fi
  fi
  if [ "${MODE}" = "external" ] && [ "${CLIENT_DUE}" = 0 ] && passed "${CLIENT_OK_AT}" "${CLIENT_AGAIN}"; then CLIENT_DUE=1; fi
  # the client: a warning only. --start, bundled: public address not served yet
  if [ "${CLIENT_DUE}" = 1 ] && ! { [ "${START}" = 1 ] && [ "${MODE}" = "bundled" ]; }; then
    if client_check; then
      CLIENT_DUE=0
      settled client "Keycloak accepts client '${CLIENT}'"
    elif [ "${OUT_OF_TIME}" != 1 ]; then
      report client "WARNING: ${CLIENT_WHY}. A sign-in to grommunio Web does not complete until this is corrected"
    fi
  fi
  # only once the public address has answered the question about the client
  if [ "${MODE}" = "bundled" ] && [ "${START}" != 1 ] && { [ "${CLIENT_DUE}" = 0 ] || [ "${CLIENT_ANSWERED}" = 1 ]; }; then issuer_check; fi
  return 0
}

look() {
  if [ ! -d "${WORK:-}" ]; then
    WORK=$(mktemp -d /tmp/keycloak-watch.XXXXXX 2>/dev/null) || { report work "ERROR: no temporary directory below /tmp"; return 1; }
    settled work
  fi
  if [ -e "${MARKER}" ]; then look_active; else look_inactive; fi
}

# ── settings ──────────────────────────────────────────────────────
setting() { jq -r "$1 // empty" "${SETTINGS}" 2>/dev/null; }
MODE=$(setting .mode)
FETCH=$(setting .fetch)
URL=$(setting .url)
REALM=$(setting .realm)
CLIENT=$(setting .keycloak_json.resource)
LDAP_USERS=$(setting '(.ldap_users | tostring)')
LDAP_ALLOW=$(setting '(.ldap_allow | tostring)')
ACCOUNT=$(setting .account)
ORIGIN="${FETCH}/realms/${REALM}"
if [ -z "${MODE}" ] || [ -z "${FETCH}" ] || [ -z "${URL}" ] || [ -z "${REALM}" ] || [ -z "${CLIENT}" ]; then
  if [ "${START}" = 1 ]; then
    log "ERROR: ${SETTINGS} is missing or incomplete"
    exit 0
  fi
  # stay RUNNING, as common/cert-watch.sh does with nothing to watch
  echo "keycloak-watch: no settings in ${SETTINGS}: nothing to watch; sleeping"
  exec sleep infinity
fi
WORK=""
trap 'if [ -n "${WORK}" ]; then rm -rf "${WORK}"; fi' EXIT

# ── start of the container ────────────────────────────────────────
if [ "${START}" = 1 ]; then
  WORK=$(mktemp -d /tmp/keycloak-watch.XXXXXX 2>/dev/null) || { log "ERROR: no temporary directory below /tmp"; exit 0; }
  # what an interrupted write left behind, and the notes of the last start
  rm -f "${KEYFILE}".tmp.* "${WEBCONF}".tmp.* "${ACCEPT}".tmp.* "${ORIGINFILE}".tmp.* "${MARKER}".tmp.* \
        "${STATE}" "${CAUSE}" "${REFUSED}" "${ISSUER_SEEN}" "${CLIENT_SEEN}"
  OLD=$(stored_key)

  # keycloak.json without the marker comes from an image that knew no marker:
  # counts as activated. Its key is kept when that keycloak.json names the
  # configured server and realm and carries the same key.
  if [ ! -e "${MARKER}" ] && [ -e "${WEBCONF}" ]; then
    if ! make_marker; then
      log "ERROR: could not create ${MARKER}; ${WEBCONF} is left as it is"
      exit 0
    fi
    log "grommunio Web signs in through Keycloak already (${WEBCONF} exists): the sign-in counts as activated"
    if [ -n "${OLD}" ] && [ ! -e "${ORIGINFILE}" ]; then
      OLD_URL=$(jq -r '."auth-server-url" // empty' "${WEBCONF}" 2>/dev/null)
      while [ "${OLD_URL%/}" != "${OLD_URL}" ]; do OLD_URL="${OLD_URL%/}"; done
      if [ "${OLD_URL}/" = "${URL}" ] && [ "$(jq -r '.realm // empty' "${WEBCONF}" 2>/dev/null)" = "${REALM}" ] &&
         [ "$(jq -r '."realm-public-key" // empty' "${WEBCONF}" 2>/dev/null | tr -d ' \t\r\n')" = "${OLD}" ]; then
        if write_note; then
          log "the stored signing key is kept: ${WEBCONF} names the same server and realm and carries this key"
        fi
      fi
    fi
  fi

  if [ ! -e "${MARKER}" ]; then
    # not activated: gromox must not accept the tokens of a key that an
    # earlier configuration left behind
    HAD=0
    if [ -e "${KEYFILE}" ] && ! is_dir "${KEYFILE}"; then HAD=1; fi
    rm -f "${WEBCONF}" "${KEYFILE}" "${ORIGINFILE}" "${ACCEPT}" 2>/dev/null
    if [ "${HAD}" = 1 ]; then
      if [ -e "${KEYFILE}" ]; then
        log "ERROR: ${KEYFILE} of an earlier configuration could not be removed"
      else
        log "${KEYFILE} of an earlier configuration removed"
      fi
    fi
  else
    # gromox must not accept the tokens of another server or realm
    if is_dir "${KEYFILE}"; then
      # stays as it is: the look below reports that the key cannot be written
      OLD=""
    elif [ -e "${KEYFILE}" ]; then
      NOTED=$(cat "${ORIGINFILE}" 2>/dev/null)
      GONE=""
      if [ -z "${NOTED}" ]; then
        GONE="nothing notes where the stored signing key was fetched from"
      elif [ "${NOTED}" != "${ORIGIN}" ]; then
        GONE="the stored signing key was not fetched from ${ORIGIN}"
      elif ! valid_key "${OLD}"; then
        GONE="${KEYFILE} is not an RSA public key of at least 2048 bit"
      fi
      if [ -n "${GONE}" ]; then
        rm -f "${KEYFILE}" "${ORIGINFILE}" 2>/dev/null
        if [ -e "${KEYFILE}" ]; then
          log "ERROR: ${GONE}, and ${KEYFILE} could not be removed"
        else
          log "${GONE}: removed, and the key of realm ${REALM} is fetched anew. Until it has arrived nobody can sign in to grommunio Web"
        fi
        OLD=""
      fi
    else
      rm -f "${ORIGINFILE}" 2>/dev/null
    fi
    keep_webconf "${OLD}"
  fi
  look
  save_said
  exit 0
fi

# ── the supervised program ────────────────────────────────────────
# Never exits by itself: an optional feature must not turn the container
# unhealthy. supervisord stops it with SIGTERM: leave at once.
SLEEPER=""
trap 'if [ -n "${SLEEPER}" ]; then kill "${SLEEPER}" 2>/dev/null; fi; exit 0' TERM INT
pause() {
  sleep "$1" &
  SLEEPER=$!
  wait "${SLEEPER}"
  SLEEPER=""
}

echo "keycloak-watch: watching ${ORIGIN} for grommunio Web at ${URL}"
load_said
# for the program that follows --start only, not for one started again later
rm -f "${STATE}"
if [ -r "${REFUSED}" ]; then
  { IFS= read -r CLIENT_401_AT && IFS= read -r CLIENT_WHY; } < "${REFUSED}" || true
  case "${CLIENT_401_AT}" in ''|0?*|*[!0-9]*) CLIENT_401_AT=0 ;; esac
  if [ -z "${CLIENT_WHY}" ]; then CLIENT_401_AT=0; fi
  # that refusal was an answer of the public address
  if [ "${CLIENT_401_AT}" != 0 ]; then CLIENT_ANSWERED=1; fi
fi
if [ -r "${ISSUER_SEEN}" ]; then
  IFS= read -r ISSUER_AT < "${ISSUER_SEEN}" || true
  case "${ISSUER_AT}" in ''|0?*|*[!0-9]*) ISSUER_AT=0 ;; esac
fi
if [ "${MODE}" = "external" ] && [ -r "${CLIENT_SEEN}" ]; then
  IFS= read -r CLIENT_OK_AT < "${CLIENT_SEEN}" || true
  case "${CLIENT_OK_AT}" in ''|0?*|*[!0-9]*) CLIENT_OK_AT=0 ;; esac
  if [ "${CLIENT_OK_AT}" != 0 ] && ! passed "${CLIENT_OK_AT}" "${CLIENT_AGAIN}"; then CLIENT_DUE=0; fi
fi
# the web server of this container, which serves the public address of the
# bundled Keycloak, starts together with this program
pause 5
while :; do
  if look; then
    if [ -e "${MARKER}" ]; then pause "${INTERVAL}"; else pause "${RETRY}"; fi
  else
    pause "${RETRY}"
  fi
done
