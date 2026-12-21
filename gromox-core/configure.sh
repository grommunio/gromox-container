#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2021 grommunio GmbH
#
# Idempotent gromox-core configuration, applied on EVERY container start.
#
# Everything here is derived from the environment (var.env) and from state
# on persistent volumes (certificates, X500 id). Nothing in this script
# creates or drops databases or sets passwords (kc_account excepted) - that
# is the job of the one-time entrypoint.sh. Keeping it idempotent is what
# makes a recreated container (image update, "docker compose up" after a
# var.env change) come up fully configured.

. /home/common/helpers
. /home/common/ssl_setup
. /home/common/keycloak-settings.sh

log() { logmsg "configure: $*"; }

# true when the certificate is from the built-in CA and does not name FQDN
builtin_cert_other_name() {
  local issuer casubj
  [ -s "${SSL_CA_CRT}" ] && [ -s "${SSL_CA_KEY}" ] || return 1
  issuer=$(openssl x509 -in "${SSL_BUNDLE_T}" -noout -issuer 2>/dev/null); issuer="${issuer#issuer=}"
  casubj=$(openssl x509 -in "${SSL_CA_CRT}" -noout -subject 2>/dev/null); casubj="${casubj#subject=}"
  [ -n "${casubj}" ] && [ "${issuer}" = "${casubj}" ] || return 1
  ! openssl x509 -in "${SSL_BUNDLE_T}" -noout -checkhost "${FQDN}" 2>/dev/null | grep -q 'does match certificate'
}

server_cert_usable() {
  local cert key
  openssl x509 -in "${SSL_BUNDLE_T}" -noout -checkhost "${FQDN}" 2>/dev/null | grep -q 'does match certificate' || return 1
  cert=$(openssl x509 -in "${SSL_BUNDLE_T}" -noout -pubkey 2>/dev/null) || return 1
  key=$(openssl pkey -in "${SSL_KEY_T}" -pubout 2>/dev/null) || return 1
  [ -n "${cert}" ] && [ "${cert}" = "${key}" ]
}

# Copies of certificate and key (*.keep) while selfcert issues for a new FQDN.
# The bundle copy comes last and goes first: while it exists both are complete.
cert_keep() {
  if [ -e "${SSL_BUNDLE_T}.keep" ]; then return 1; fi
  if ( umask 077
       cp -p "${SSL_KEY_T}" "${SSL_KEY_T}.keep.tmp" && mv -fT "${SSL_KEY_T}.keep.tmp" "${SSL_KEY_T}.keep" &&
       cp -p "${SSL_BUNDLE_T}" "${SSL_BUNDLE_T}.keep.tmp" && mv -fT "${SSL_BUNDLE_T}.keep.tmp" "${SSL_BUNDLE_T}.keep" ) 2>>"${LOGFILE}"; then
    return 0
  fi
  cert_keep_drop
  return 1
}
cert_keep_drop() {
  rm -f "${SSL_BUNDLE_T}.keep"
  rm -f "${SSL_KEY_T}.keep" "${SSL_BUNDLE_T}.keep.tmp" "${SSL_KEY_T}.keep.tmp"
}
# both files are copied before the copies go, so that it can be repeated
cert_keep_restore() {
  if ( umask 077
       cp -p "${SSL_KEY_T}.keep" "${SSL_KEY_T}.keep.tmp" && mv -fT "${SSL_KEY_T}.keep.tmp" "${SSL_KEY_T}" &&
       cp -p "${SSL_BUNDLE_T}.keep" "${SSL_BUNDLE_T}.keep.tmp" && mv -fT "${SSL_BUNDLE_T}.keep.tmp" "${SSL_BUNDLE_T}" ) 2>>"${LOGFILE}"; then
    cert_keep_drop
    return 0
  fi
  return 1
}

# ── Certificates ──────────────────────────────────────────────────
# copies left by a start that ended while issuing: restore them first
if [ -e "${SSL_BUNDLE_T}.keep" ] && [ -e "${SSL_KEY_T}.keep" ]; then
  if cert_keep_restore; then
    log "A start of this container was ended while a server certificate was being issued: the certificate and the key that were in place before are back"
  else
    log "ERROR: a start of this container was ended while a server certificate was being issued, and the certificate and the key that were in place before could not be put back (${SSL_BUNDLE_T}.keep, ${SSL_KEY_T}.keep)"
  fi
elif [ "${ENABLE_KEYCLOAK:-false}" = "bundled" ] || [ ! -e "${SSL_BUNDLE_T}.keep" ]; then
  # a lone copy of the key does not stay, whatever ENABLE_KEYCLOAK says now
  cert_keep_drop
fi
if [ "${SSL_INSTALL_TYPE}" = "3" ]; then
  # Own certificate provided by the operator: keep the shared copy current
  owncert >>"${LOGFILE}" 2>&1 || log "WARNING: SSL_INSTALL_TYPE=3 but SSL_BUNDLE/SSL_KEY are not readable"
elif [ "${SSL_INSTALL_TYPE}" = "2" ] && [ -s "${SSL_BUNDLE_T}" ]; then
  # A failed first certbot run (DNS, port 80) must not leave the built-in CA
  # certificate forever: retry while no Let's Encrypt lineage exists (at most
  # once per hour, to stay clear of the rate limits).
  le_setup_vars
  if [ ! -f "/etc/letsencrypt/live/${FQDN}/fullchain.pem" ] && le_retry_due; then
    log "No Let's Encrypt certificate yet, retrying certbot"
    letsencrypt
  fi
fi
if [ -s "${SSL_BUNDLE_T}" ] && [ -s "${SSL_KEY_T}" ]; then
  if [ "${SSL_INSTALL_TYPE}" = "0" ] && { [ ! -s "${SSL_CA_CRT}" ] || builtin_cert_expiring; }; then
    log "Issuing the server certificate from the built-in CA"
    selfcert
  fi
  # grommunio Web itself calls https://FQDN/auth/ and verifies the certificate
  if [ "${SSL_INSTALL_TYPE}" = "0" ] && [ "${ENABLE_KEYCLOAK}" = "bundled" ] && builtin_cert_other_name; then
    log "The server certificate of the built-in CA does not name ${FQDN}: issuing a new one"
    # selfcert replaces key and certificate one after the other, and the next
    # start issues again only while FQDN is still the changed one: keep copies
    if cert_keep; then
      selfcert
      if server_cert_usable; then
        cert_keep_drop
      elif cert_keep_restore; then
        log "ERROR: the certificate that was in place stays: grommunio Web cannot complete a sign-in through Keycloak until the certificate names ${FQDN}"
      else
        log "ERROR: the certificate and the key that were in place could not be put back (${SSL_BUNDLE_T}.keep, ${SSL_KEY_T}.keep): the next start tries again"
      fi
    else
      log "ERROR: could not keep a copy of the server certificate and its key, so no new certificate is issued for ${FQDN}. grommunio Web cannot complete a sign-in through Keycloak until the certificate names ${FQDN}"
    fi
  fi
  chown gromox:gromox "${SSL_BUNDLE_T}" "${SSL_KEY_T}" 2>/dev/null || true
  chmod 0644 "${SSL_BUNDLE_T}"
  chmod 0600 "${SSL_KEY_T}"
  # Make the built-in CA (SSL_INSTALL_TYPE=0) trusted inside the
  # container: admin-api -> chat, Files -> DAV etc. connect to the public FQDN.
  trust_shared_cert
else
  log "WARNING: no TLS certificate at ${SSL_BUNDLE_T}; nginx and the TLS listeners will fail to start"
fi

# ── nginx ─────────────────────────────────────────────────────────
# The public listeners move above 1024 so the container needs no privileges:
# web 80 -> 8081, 443 -> 8443; admin TLS 8443 -> 9443. The admin HTTP listener
# stays on its packaged port 8080, which grommunio-web (passwd/mdm plugins)
# and admin-api (statusmonitor) use internally.
for f in /usr/share/grommunio-common/nginx.conf /etc/nginx/nginx.conf; do
  [ -f "$f" ] || continue
  sed -i 's/\blisten\s\+80\b/listen 8081/g; s/\blisten\s\+\[::\]:80\b/listen [::]:8081/g' "$f"
  sed -i 's/\blisten\s\+8080\b/listen 8081/g; s/\blisten\s\+\[::\]:8080\b/listen [::]:8081/g' "$f"
  sed -i 's/\blisten\s\+443\b/listen 8443/g; s/\blisten\s\+\[::\]:443\b/listen [::]:8443/g' "$f"
done
if [ -f /usr/share/grommunio-admin-common/nginx.conf ]; then
  # undo the remap older versions applied to the admin HTTP listener
  sed -i 's/\blisten\s\+9080\b/listen 8080/g; s/\blisten\s\+\[::\]:9080\b/listen [::]:8080/g' \
    /usr/share/grommunio-admin-common/nginx.conf
fi
if [ -f /usr/share/grommunio-admin-common/nginx-ssl.conf ]; then
  sed -i 's/\blisten\s\+8443\b/listen 9443/g; s/\blisten\s\+\[::\]:8443\b/listen [::]:9443/g' \
    /usr/share/grommunio-admin-common/nginx-ssl.conf
fi
if [ -f /etc/grommunio-web/config-passwd.php ]; then
  sed -i 's#:9080/api/v1/passwd#:8080/api/v1/passwd#' /etc/grommunio-web/config-passwd.php
fi

# nginx builds redirects from the port it listens on; behind the port remap
# that would send browsers to https://FQDN:8443/web/ (the admin UI port).
# The resolver lets proxy_pass targets (archive/office containers) be looked
# up at request time, so nginx starts even while they are still down.
# NGINX_RESOLVER: the DNS server nginx asks for ARCHIVE_HOST/OFFICE_HOST; default
# is the container's own resolver from /etc/resolv.conf (Docker's embedded DNS,
# or CoreDNS in Kubernetes). nginx does not apply the resolv.conf search list,
# so in Kubernetes the *_HOST names must be fully qualified.
RESOLVER="${NGINX_RESOLVER:-$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf 2>/dev/null)}"
RESOLVER="${RESOLVER:-127.0.0.11}"
case "${RESOLVER}" in *:*) RESOLVER="[${RESOLVER}]" ;; esac
cat > /etc/nginx/conf.d/grommunio-container.conf <<EOF
# generated by gromox-container: listeners are remapped to high ports
port_in_redirect off;
resolver ${RESOLVER} ${NGINX_RESOLVER_FLAGS:-valid=30s ipv6=off};
EOF

# Behind a reverse proxy / Kubernetes Ingress the client address arrives in a
# header; let nginx (and through X-Real-IP: gromox, rspamd, the logs) see it.
REALIP_CONF=/etc/nginx/conf.d/grommunio-realip.conf
if [ -n "${NGINX_REAL_IP_FROM:-}" ]; then
  {
    echo "# generated by gromox-container: trusted reverse proxies (NGINX_REAL_IP_FROM)"
    for cidr in ${NGINX_REAL_IP_FROM}; do echo "set_real_ip_from ${cidr};"; done
    echo "real_ip_header ${NGINX_REAL_IP_HEADER:-X-Forwarded-For};"
    echo "real_ip_recursive on;"
  } > "${REALIP_CONF}"
else
  rm -f "${REALIP_CONF}"
fi

# TLS include shared by the web and the admin server blocks
install -d -m 0755 /etc/grommunio-common/nginx/locations.d /etc/grommunio-common/nginx/upstreams.d /etc/grommunio-admin-common/nginx.d
cp -f /home/config/certificate.conf /etc/grommunio-common/nginx/ssl_certificate.conf
ln -sfn /etc/grommunio-common/nginx/ssl_certificate.conf /etc/grommunio-admin-common/nginx-ssl.conf

# Serve the admin-web runtime configuration
cat > /etc/grommunio-admin-common/nginx.d/web-config.conf <<'EOF'
location /config.json {
  alias /etc/grommunio-admin-common/config.json;
}
EOF

# Location blocks for the optional containers. They live in /etc (included by
# grommunio-common's nginx.conf) so they can be regenerated here; the copies
# older versions wrote into /usr/share would duplicate them.
rm -f /usr/share/grommunio-common/nginx/locations.d/grommunio-files.conf \
      /usr/share/grommunio-common/nginx/locations.d/grommunio-office.conf \
      /usr/share/grommunio-common/nginx/locations.d/grommunio-archive.conf \
      /usr/share/grommunio-common/nginx/upstreams.d/grommunio-archive.conf \
      /etc/grommunio-common/nginx/upstreams.d/grommunio-archive.conf

if [ "${ENABLE_FILES}" = "true" ]; then
cat > /etc/grommunio-common/nginx/locations.d/grommunio-files.conf <<EOF
location ^~ /files {
	set \$files_upstream https://${FILES_HOST:-${OFFICE_HOST}}:8443;
	proxy_pass \$files_upstream;
	# proxy_set_header in a location disables inheritance of the server-level headers
	include /usr/share/grommunio-common/nginx/proxy_headers.conf;
	proxy_set_header X-Forwarded-Proto https;
	client_max_body_size 512M;
	proxy_request_buffering off;
	proxy_buffering off;
	proxy_read_timeout 3600s;
	proxy_send_timeout 3600s;
	error_log /var/log/nginx/nginx-files-error.log;
	access_log /var/log/nginx/nginx-files-access.log;
}
EOF
else
  rm -f /etc/grommunio-common/nginx/locations.d/grommunio-files.conf
fi

if [ "${ENABLE_OFFICE}" = "true" ]; then
cat > /etc/grommunio-common/nginx/locations.d/grommunio-office.conf <<EOF
location  /cache/ {
  rewrite /cache/(.*)$ /office/cache/\$1;
}
location  /office/ {
  set \$office_upstream https://${OFFICE_HOST}:8443;
  proxy_pass         \$office_upstream;
  proxy_http_version 1.1;
  client_max_body_size 512M;
  proxy_read_timeout 3600s;
  include /usr/share/grommunio-common/nginx/proxy_headers.conf;
  proxy_set_header Upgrade \$http_upgrade;
  proxy_set_header Connection \$proxy_connection;
  # the office container's own nginx appends /office to the forwarded host
  proxy_set_header X-Forwarded-Host \$the_host;
  proxy_set_header X-Forwarded-Proto \$the_scheme;
  access_log /var/log/nginx/nginx-office-access.log;
  error_log /var/log/nginx/nginx-office-error.log;
}
EOF
else
  rm -f /etc/grommunio-common/nginx/locations.d/grommunio-office.conf
fi

if [ "${ENABLE_ARCHIVE}" = "true" ]; then
# The archive container's packaged nginx configuration does the PHP routing;
# this only forwards everything below /archive to it.
cat > /etc/grommunio-common/nginx/locations.d/grommunio-archive.conf <<EOF
location ^~ /archive {
	set \$archive_upstream https://${ARCHIVE_HOST}:8443;
	proxy_pass \$archive_upstream;
	include /usr/share/grommunio-common/nginx/proxy_headers.conf;
	proxy_set_header X-Forwarded-Proto https;
	client_max_body_size 512M;
	proxy_request_buffering off;
	proxy_buffering off;
	proxy_read_timeout 600s;
	error_log /var/log/nginx/nginx-archive-error.log;
	access_log /var/log/nginx/nginx-archive-access.log;
}
EOF
else
  rm -f /etc/grommunio-common/nginx/locations.d/grommunio-archive.conf
fi

# ── admin-web / admin-api ─────────────────────────────────────────
# Links shown in the admin UI top bar. Trailing slashes avoid a directory
# redirect on the target.
# ADMIN_URL: where the admin UI is reachable from a browser (default: the
# published admin port on the FQDN); the rspamd UI link is relative to it.
ADMIN_URL="${ADMIN_URL:-https://${FQDN}:8443}"
CFG=$(jq -n --arg mail "https://${FQDN}/web/" --arg rspamd "${ADMIN_URL%/}/antispam/" \
      '{mailWebAddress: $mail, rspamdWebAddress: $rspamd}')
[ "${ENABLE_CHAT}" = "true" ]    && CFG=$(echo "${CFG}" | jq --arg u "https://${FQDN}/chat/"    '.chatWebAddress = $u')
[ "${ENABLE_FILES}" = "true" ]   && CFG=$(echo "${CFG}" | jq --arg u "https://${FQDN}/files/"   '.fileWebAddress = $u')
[ "${ENABLE_ARCHIVE}" = "true" ] && CFG=$(echo "${CFG}" | jq --arg u "https://${FQDN}/archive/" '.archiveWebAddress = $u')
echo "${CFG}" > /etc/grommunio-admin-common/config.json
chmod 0644 /etc/grommunio-admin-common/config.json

# The JWT signing key of the admin API lives on the grommunio_admin_config
# volume: it must not be shared between deployments built from one image.
install -d -m 0750 -o grommunio -g grommunio /etc/grommunio-admin-api/conf.d
if [ ! -s /etc/grommunio-admin-api/jwt-privkey.pem ] || [ ! -s /etc/grommunio-admin-api/jwt-pubkey.pem ]; then
  log "Generating admin API JWT signing key"
  rm -f /etc/grommunio-admin-api/jwt-privkey.pem /etc/grommunio-admin-api/jwt-pubkey.pem
  openssl genrsa -out /etc/grommunio-admin-api/jwt-privkey.pem 4096 >>"${LOGFILE}" 2>&1
  openssl rsa -in /etc/grommunio-admin-api/jwt-privkey.pem -outform PEM -pubout -out /etc/grommunio-admin-api/jwt-pubkey.pem >>"${LOGFILE}" 2>&1
fi
chown grommunio:grommunio /etc/grommunio-admin-api/jwt-privkey.pem /etc/grommunio-admin-api/jwt-pubkey.pem
chmod 0600 /etc/grommunio-admin-api/jwt-privkey.pem
chmod 0644 /etc/grommunio-admin-api/jwt-pubkey.pem

generate_admin_db_conf "/etc/grommunio-admin-api/conf.d/database.yaml"
chown grommunio:grommunio /etc/grommunio-admin-api/conf.d/database.yaml
chmod 0640 /etc/grommunio-admin-api/conf.d/database.yaml
if [ "${ENABLE_CHAT}" = "true" ]; then
  # chat runs in this container: talk to it directly instead of through the
  # public FQDN (no hairpin NAT, no TLS verification issues)
  generate_admin_chat_conf "/etc/grommunio-admin-api/conf.d/chat.yaml"
  chown grommunio:grommunio /etc/grommunio-admin-api/conf.d/chat.yaml
  chmod 0640 /etc/grommunio-admin-api/conf.d/chat.yaml
else
  rm -f /etc/grommunio-admin-api/conf.d/chat.yaml
fi
# admin-api runs as grommunio (like the packaged unit); older images ran it as
# root and may have left root-owned state behind.
chown -R grommunio:grommunio /var/lib/grommunio-admin-api /etc/grommunio-admin-common/license 2>/dev/null || true

# rspamd web UI password (admin UI -> Antispam), same as ADMIN_PASS
rspamadm pw -p "${ADMIN_PASS}" | sed -e 's#^#password = "#' -e 's#$#";#' > /etc/grommunio-antispam/local.d/worker-controller.inc
chown root:grommunio /etc/grommunio-antispam/local.d/worker-controller.inc
chmod 0640 /etc/grommunio-antispam/local.d/worker-controller.inc

# ── PHP-FPM ───────────────────────────────────────────────────────
if [ -d /etc/php8 ]; then
  if [ -e /etc/php8/fpm/php-fpm.conf.default ] && [ ! -e /etc/php8/fpm/php-fpm.conf ]; then
    mv /etc/php8/fpm/php-fpm.conf.default /etc/php8/fpm/php-fpm.conf
  fi
  cp -f /usr/share/gromox/fpm-gromox.conf.sample /etc/php8/fpm/php-fpm.d/gromox.conf
fi

# ── PAM for SMTP AUTH (saslauthd -> pam_gromox) ───────────────────
cp -f /home/config/smtp /etc/pam.d/smtp

# ── gromox ────────────────────────────────────────────────────────
X500_FILE="/etc/gromox/.x500_org"
X500="${X500:-$(cat "${X500_FILE}" 2>/dev/null)}"

CFG=/etc/gromox/mysql_adaptor.cfg
touch "${CFG}"
setconf "${CFG}" mysql_username "${MYSQL_USER}"
setconf "${CFG}" mysql_password "${MYSQL_PASS}"
setconf "${CFG}" mysql_dbname "${MYSQL_DB}"
setconf "${CFG}" mysql_host "${MYSQL_HOST}"
# The Information Store director (gromox-istore, or gromox-http with
# istore_standalone=0) upgrades the DB schema when the installed package is
# newer; only the process whose host_id matches does it.
setconf "${CFG}" schema_upgrade "host:${FQDN}"
chmod 0640 "${CFG}"
chgrp gromoxcf "${CFG}" 2>/dev/null || true

touch /etc/gromox/gromox.cfg
# nginx terminates the client connection; let gromox log the real client IP
setconf /etc/gromox/gromox.cfg http_remote_host_hdr X-Real-IP
# local delivery agent, fed by postfix via virtual_transport; loopback only
setconf /etc/gromox/gromox.cfg lda_listen 127.0.0.1:24
# mail composed in webmail/MAPI/EWS/ActiveSync enters postfix through smtpd
# (milter, archive envelope) instead of the sendmail maildrop
setconf /etc/gromox/gromox.cfg outgoing_smtp_url smtp://127.0.0.1:2525
sed -i '/^listen_port[[:space:]]*=/d; /^listen_addr[[:space:]]*=/d' /etc/gromox/smtp.cfg 2>/dev/null

# ── Information Store ─────────────────────────────────────────────
# exmdb ([::1]:5000) runs inside gromox-http or as gromox-istore, depending on
# gromox.cfg:istore_standalone (flag 0x1: own process, 0x2: one worker process
# per store). The compiled-in default differs between gromox versions (0
# before 3.14.220, 3 since), so the value is always written: gromox-http and
# supervisord then agree on who serves the store.
# gromox-istore reads host_id from gromox.cfg (gromox-http from http.cfg). It
# must be the FQDN like there: schema_upgrade=host:FQDN and the mailbox
# homeserver check compare against it, and it names the host in DSNs.
setconf /etc/gromox/gromox.cfg host_id "${FQDN}"
if [ -x /usr/libexec/gromox/istore ]; then
  ISTORE_MODE="${ISTORE_STANDALONE//[[:space:]]/}"
  if [[ "${ISTORE_MODE}" =~ ^[0-9]{1,9}$ ]]; then
    ISTORE_MODE=$((10#${ISTORE_MODE}))
  elif [[ "${ISTORE_MODE}" =~ ^0[xX][0-9a-fA-F]{1,7}$ ]]; then
    ISTORE_MODE=$((ISTORE_MODE))
  else
    log "WARNING: ISTORE_STANDALONE=${ISTORE_STANDALONE} is not a number, using 3"
    ISTORE_MODE=3
  fi
  setconf /etc/gromox/gromox.cfg istore_standalone "${ISTORE_MODE}"
  if (( ISTORE_MODE & 1 )); then enable_program gromox-istore true; else enable_program gromox-istore false; fi
else
  # gromox without the standalone launcher: the store always runs in gromox-http
  enable_program gromox-istore false
fi

setconf /etc/gromox/http.cfg listen_port 10080
setconf /etc/gromox/http.cfg http_support_ssl true
setconf /etc/gromox/http.cfg listen_ssl_port 10443
setconf /etc/gromox/http.cfg host_id "${FQDN}"
setconf /etc/gromox/http.cfg http_certificate_path "${SSL_BUNDLE_T}"
setconf /etc/gromox/http.cfg http_private_key_path "${SSL_KEY_T}"
setconf /etc/gromox/http.cfg tls_min_proto tls1.2

# IMAP/POP3 listen directly on the published high ports
setconf /etc/gromox/imap.cfg imap_support_starttls true
setconf /etc/gromox/imap.cfg listen_port 2143
setconf /etc/gromox/imap.cfg listen_ssl_port 2993
setconf /etc/gromox/imap.cfg imap_certificate_path "${SSL_BUNDLE_T}"
setconf /etc/gromox/imap.cfg imap_private_key_path "${SSL_KEY_T}"
setconf /etc/gromox/imap.cfg tls_min_proto tls1.2

setconf /etc/gromox/pop3.cfg pop3_support_stls true
setconf /etc/gromox/pop3.cfg listen_port 2110
setconf /etc/gromox/pop3.cfg listen_ssl_port 2995
setconf /etc/gromox/pop3.cfg pop3_certificate_path "${SSL_BUNDLE_T}"
setconf /etc/gromox/pop3.cfg pop3_private_key_path "${SSL_KEY_T}"
setconf /etc/gromox/pop3.cfg tls_min_proto tls1.2

for SERVICE in http midb zcore imap pop3 smtp delivery ; do
  setconf /etc/gromox/${SERVICE}.cfg default_domain "${DOMAIN}"
done
if [ -n "${X500}" ]; then
  for CFG in gromox.cfg autodiscover.cfg midb.cfg zcore.cfg exmdb_local.cfg exmdb_provider.cfg exchange_emsmdb.cfg exchange_nsp.cfg ; do
    setconf "/etc/gromox/${CFG}" x500_org_name "${X500}"
  done
fi

# gromox-event runs as gromox (like its unit) and needs its queue
chown -R gromox:gromox /var/lib/gromox/queue 2>/dev/null || true
# grodav and grosync have fixed IDs (sysusers.conf); the "2026.11-" builds from
# 202612172017 on had the two swapped. Take back what such a build wrote.
chown -R grodav:grodav /var/lib/grommunio-dav /var/log/grommunio-dav 2>/dev/null || true
chown -R grosync:grosync /var/log/grommunio-sync 2>/dev/null || true
chgrp -R grosync /etc/grommunio-sync 2>/dev/null || true

# ── Postfix ───────────────────────────────────────────────────────
# _utf8mb4 introducer + explicit collation: the gromox columns are ascii and
# postfix sends utf8mb4 keys (same as grommunio-setup)
generate_g_cf_files "/etc/postfix/grommunio-virtual-mailbox-domains.cf" "SELECT 1 FROM domains WHERE domain_status=0 AND domainname=_utf8mb4'%s' COLLATE utf8mb4_general_ci"
generate_g_cf_files "/etc/postfix/grommunio-virtual-mailbox-alias-maps.cf" "SELECT mainname FROM aliases WHERE aliasname=_utf8mb4'%s' COLLATE utf8mb4_general_ci UNION SELECT destination FROM forwards WHERE username=_utf8mb4'%s' COLLATE utf8mb4_general_ci AND forward_type = 1"
generate_g_cf_files "/etc/postfix/grommunio-virtual-mailbox-maps.cf" "SELECT 1 FROM users WHERE username=_utf8mb4'%s' COLLATE utf8mb4_general_ci"
generate_g_cf_files "/etc/postfix/grommunio-bcc-forwards.cf" "SELECT destination FROM forwards WHERE username=_utf8mb4'%s' COLLATE utf8mb4_general_ci AND forward_type = 0"
chown root:postfix /etc/postfix/grommunio-*.cf
chmod 0640 /etc/postfix/grommunio-*.cf

# Trusted networks: loopback and the compose network (archive/office relay
# through this postfix), but NOT the network gateways: connections proxied by
# Docker from the host (loopback, IPv6 without ip6tables) arrive from there
# and must not be allowed to relay without authentication.
#
# POSTFIX_MYNETWORKS (set, possibly empty) replaces the route-based detection
# with loopback plus the given networks. Kubernetes: kube-proxy may SNAT
# external connections to an address inside the pod network, so trusting the
# local subnet would turn the public listener into an open relay; the chart
# sets it to "" and gives archive/office their own listener (see below).
MYNETWORKS="127.0.0.0/8 [::1]/128"
if [ -n "${POSTFIX_MYNETWORKS+x}" ]; then
  MYNETWORKS="${MYNETWORKS} ${POSTFIX_MYNETWORKS}"
else
  for gw in $(ip -4 route show default 2>/dev/null | awk '{print $3}'); do MYNETWORKS="${MYNETWORKS} !${gw}"; done
  for gw in $(ip -6 route show default 2>/dev/null | awk '{print $3}'); do MYNETWORKS="${MYNETWORKS} ![${gw}]"; done
  for net in $(ip -4 route show scope link 2>/dev/null | awk '/\// {print $1}'); do MYNETWORKS="${MYNETWORKS} ${net}"; done
  for net in $(ip -6 route show 2>/dev/null | awk '/^f[cd][0-9a-f]{2}:.*\/[0-9]+ dev/ {print $1}'); do MYNETWORKS="${MYNETWORKS} [${net%/*}]/${net#*/}"; done
fi

CORE_UNAUTH_RESTRICTIONS="reject_unknown_recipient_domain,reject_non_fqdn_hostname,reject_non_fqdn_sender,reject_non_fqdn_recipient,reject_unauth_destination,reject_unauth_pipelining"
CORE_RCPT_RESTRICTIONS="permit_sasl_authenticated,permit_mynetworks,${CORE_UNAUTH_RESTRICTIONS}"
TLS_PROTOCOLS='!SSLv2,!SSLv3,!TLSv1,!TLSv1.1'
TLS_EXCLUDE_CIPHERS="aNULL,eNULL,EXP,MD5,RC4,DES,3DES,DHE,EDH,kDHE,kEDH,ADH"

# MESSAGE_SIZE_LIMIT in bytes, 0 = unlimited. postfix refuses to start with a
# value that is not a number, and local(8) (mail to root) with a
# mailbox_size_limit below it, so that limit follows when necessary.
MSG_SIZE_LIMIT="${MESSAGE_SIZE_LIMIT:-37748736}"
if [[ "${MSG_SIZE_LIMIT}" =~ ^[0-9]{1,15}$ ]]; then
  MSG_SIZE_LIMIT=$((10#${MSG_SIZE_LIMIT}))
else
  log "WARNING: MESSAGE_SIZE_LIMIT=${MESSAGE_SIZE_LIMIT} is not a number of bytes, using 37748736"
  MSG_SIZE_LIMIT=37748736
fi
MBOX_SIZE_LIMIT=51200000
if [ "${MSG_SIZE_LIMIT}" -eq 0 ] || [ "${MSG_SIZE_LIMIT}" -gt "${MBOX_SIZE_LIMIT}" ]; then
  MBOX_SIZE_LIMIT="${MSG_SIZE_LIMIT}"
fi

postconf -e \
  myhostname="${FQDN}" \
  maillog_file=/dev/stdout \
  smtp_bind_address= \
  inet_protocols="${POSTFIX_INET_PROTOCOLS:-all}" \
  mynetworks="${MYNETWORKS}" \
  always_add_missing_headers=yes \
  local_header_rewrite_clients=permit_inet_interfaces,permit_mynetworks,permit_sasl_authenticated \
  virtual_mailbox_domains="mysql:/etc/postfix/grommunio-virtual-mailbox-domains.cf" \
  virtual_mailbox_maps="mysql:/etc/postfix/grommunio-virtual-mailbox-maps.cf" \
  virtual_alias_maps="mysql:/etc/postfix/grommunio-virtual-mailbox-alias-maps.cf" \
  recipient_bcc_maps="mysql:/etc/postfix/grommunio-bcc-forwards.cf" \
  unverified_recipient_reject_code=550 \
  virtual_transport="smtp:[127.0.0.1]:24" \
  relayhost="${RELAYHOST:-}" \
  message_size_limit="${MSG_SIZE_LIMIT}" \
  mailbox_size_limit="${MBOX_SIZE_LIMIT}" \
  inet_interfaces=all \
  disable_vrfy_command=yes \
  smtpd_helo_restrictions=permit_mynetworks,permit_sasl_authenticated,reject_invalid_hostname,reject_non_fqdn_hostname \
  smtpd_sender_restrictions=reject_non_fqdn_sender,permit_sasl_authenticated,permit_mynetworks \
  smtpd_recipient_restrictions="${CORE_RCPT_RESTRICTIONS}" \
  smtpd_data_restrictions=reject_unauth_pipelining \
  smtpd_discard_ehlo_keywords=chunking \
  smtpd_tls_security_level=may \
  smtpd_tls_auth_only=yes \
  smtpd_tls_cert_file="${SSL_BUNDLE_T}" \
  smtpd_tls_key_file="${SSL_KEY_T}" \
  smtpd_tls_received_header=yes \
  smtpd_tls_session_cache_timeout=3600s \
  smtpd_tls_mandatory_protocols="${TLS_PROTOCOLS}" \
  smtpd_tls_protocols="${TLS_PROTOCOLS}" \
  smtpd_tls_exclude_ciphers="${TLS_EXCLUDE_CIPHERS}" \
  tls_preempt_cipherlist=yes \
  tls_random_source=dev:/dev/urandom \
  smtpd_sasl_auth_enable=yes \
  broken_sasl_auth_clients=yes \
  smtpd_sasl_security_options=noanonymous \
  smtpd_sasl_local_domain= \
  smtpd_milters=inet:127.0.0.1:11332 \
  milter_default_action=accept \
  milter_protocol=6 \
  smtp_tls_security_level=may

# master.cf: the stock listeners (25/587/465) are replaced by ones on the
# published high ports. Using the port number as service name is the
# standard postfix way to bind a non-default port.
for svc in smtp submission smtps; do
  postconf -MX "${svc}/inet" >/dev/null 2>&1 || true
done
postconf -M tlsmgr/unix="tlsmgr unix - - n 1000? 1 tlsmgr"
postconf -M 2525/inet="2525 inet n - n - - smtpd"
postconf -P 2525/inet/syslog_name="postfix/smtp"
postconf -M 2587/inet="2587 inet n - n - - smtpd"
postconf -P \
  2587/inet/syslog_name="postfix/submission" \
  2587/inet/smtpd_tls_security_level=encrypt \
  2587/inet/smtpd_tls_mandatory_protocols="${TLS_PROTOCOLS}" \
  2587/inet/smtpd_tls_protocols="${TLS_PROTOCOLS}" \
  2587/inet/smtpd_tls_exclude_ciphers="${TLS_EXCLUDE_CIPHERS}" \
  2587/inet/smtpd_sasl_auth_enable=yes \
  2587/inet/smtpd_relay_restrictions=permit_sasl_authenticated,reject \
  2587/inet/milter_macro_daemon_name=ORIGINATING
postconf -M 2465/inet="2465 inet n - n - - smtpd"
postconf -P \
  2465/inet/syslog_name="postfix/smtps" \
  2465/inet/smtpd_tls_wrappermode=yes \
  2465/inet/smtpd_tls_mandatory_protocols="${TLS_PROTOCOLS}" \
  2465/inet/smtpd_tls_protocols="${TLS_PROTOCOLS}" \
  2465/inet/smtpd_tls_exclude_ciphers="${TLS_EXCLUDE_CIPHERS}" \
  2465/inet/smtpd_sasl_auth_enable=yes \
  2465/inet/smtpd_relay_restrictions=permit_sasl_authenticated,reject \
  2465/inet/milter_macro_daemon_name=ORIGINATING

# Compile lmdb maps shipped as plain-text by the postfix package
for m in relay relay_recipients; do
  [ -f "/etc/postfix/${m}" ] && postmap "lmdb:/etc/postfix/${m}"
done

if [ "${ENABLE_ARCHIVE}" = "true" ]; then
  # Every recipient is recorded in an X-Envelope-To header for the archiver,
  # also for authenticated/internal senders (so Bcc recipients of outbound
  # mail are archived). The header is only meant for the archive copy: the
  # dedicated "archive" transport keeps it, all other deliveries strip it so
  # that Bcc recipients are not disclosed.
  # Only one plain address per header: nothing the archiver would split
  # into further addresses. Any other accepted recipient is only logged.
  cat > /etc/postfix/grommunio-archiver-envelope.cf <<'EOF'
/^([A-Za-z0-9!$&'+._-]+@[A-Za-z0-9.-]+)$/   prepend X-Envelope-To: $1
/./   warn archive: no envelope header for this recipient address
EOF
  echo "/^X-(Piler-)?Envelope-To:/ IGNORE" > /etc/postfix/grommunio-archiver-strip.pcre
  # PREPEND takes effect at lookup time, also when the recipient is rejected
  # later on, so the lookup has to be the last recipient restriction. The
  # checks for unauthenticated clients become relay restrictions, which are
  # evaluated first; same order and replies as without the archive. VRFY
  # would run the lookup as well (disable_vrfy_command above).
  ARCHIVE_ENVELOPE_CHECK="reject_unlisted_recipient,check_recipient_access pcre:/etc/postfix/grommunio-archiver-envelope.cf"
  postconf -e "smtpd_relay_before_recipient_restrictions=yes" \
              "smtpd_relay_restrictions=permit_mynetworks,permit_sasl_authenticated,defer_unauth_destination,${CORE_UNAUTH_RESTRICTIONS}" \
              "smtpd_recipient_restrictions=${ARCHIVE_ENVELOPE_CHECK}"
  postconf -e "always_bcc=archive@${FQDN}" \
              "smtp_header_checks=pcre:/etc/postfix/grommunio-archiver-strip.pcre"
  postconf -M archive/unix="archive unix - - n - - smtp"
  postconf -P archive/unix/smtp_header_checks= archive/unix/syslog_name="postfix/archive" archive/unix/smtp_address_preference=ipv4
  echo "archive@${FQDN} archive:[${ARCHIVE_HOST}]:2693" > /etc/postfix/transport
  postmap lmdb:/etc/postfix/transport
  postconf -e "transport_maps=lmdb:/etc/postfix/transport"
else
  postconf -X always_bcc transport_maps smtp_header_checks smtpd_relay_before_recipient_restrictions smtpd_relay_restrictions >/dev/null 2>&1 || true
  postconf -MX archive/unix >/dev/null 2>&1 || true
  rm -f /etc/postfix/transport /etc/postfix/transport.lmdb /etc/postfix/grommunio-archiver-envelope.cf /etc/postfix/grommunio-archiver-strip.pcre
fi

# POSTFIX_INTERNAL_RELAY_PORT: an additional listener for the other containers
# of the deployment (archive restore-over-SMTP, Files notification mail) that
# cannot authenticate. It never relays to foreign domains unless
# POSTFIX_INTERNAL_RELAY_POLICY=permit is set explicitly, so it is safe even
# when the network between the pods is not restricted. It is not published
# on the public service; Kubernetes maps the internal service port to it.
if [ -n "${POSTFIX_INTERNAL_RELAY_PORT:-}" ]; then
  case "${POSTFIX_INTERNAL_RELAY_POLICY:-auth_destination}" in
    permit) RELAY_RESTRICTIONS="permit" ;;
    *)      RELAY_RESTRICTIONS="permit_auth_destination,reject" ;;
  esac
  INTERNAL_RCPT_RESTRICTIONS="permit_auth_destination,reject_unauth_pipelining,reject"
  [ "${RELAY_RESTRICTIONS}" = "permit" ] && INTERNAL_RCPT_RESTRICTIONS="reject_unauth_pipelining,permit"
  if [ "${ENABLE_ARCHIVE}" = "true" ]; then
    # same accept/reject decisions, with the rejects ahead of the envelope check
    INTERNAL_RCPT_RESTRICTIONS="reject_unauth_destination,${ARCHIVE_ENVELOPE_CHECK},permit"
    [ "${RELAY_RESTRICTIONS}" = "permit" ] && INTERNAL_RCPT_RESTRICTIONS="reject_unauth_pipelining,${ARCHIVE_ENVELOPE_CHECK},permit"
  fi
  # master.cf "-o" values must not contain whitespace: keep the lists in main.cf
  postconf -e "grommunio_internal_relay_restrictions=${RELAY_RESTRICTIONS}" \
              "grommunio_internal_recipient_restrictions=${INTERNAL_RCPT_RESTRICTIONS}"
  postconf -M "${POSTFIX_INTERNAL_RELAY_PORT}/inet=${POSTFIX_INTERNAL_RELAY_PORT} inet n - n - - smtpd"
  postconf -P \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/syslog_name=postfix/internal" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_sasl_auth_enable=no" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_tls_security_level=may" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_client_restrictions=" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_helo_restrictions=" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_sender_restrictions=" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_relay_restrictions=\$grommunio_internal_relay_restrictions" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/smtpd_recipient_restrictions=\$grommunio_internal_recipient_restrictions" \
    "${POSTFIX_INTERNAL_RELAY_PORT}/inet/milter_macro_daemon_name=ORIGINATING"
else
  for svc in $(postconf -M 2>/dev/null | awk '$8=="smtpd" && $1 ~ /^[0-9]+$/ && $1 != "2525" && $1 != "2587" && $1 != "2465" {print $1}'); do
    postconf -MX "${svc}/inet" >/dev/null 2>&1 || true
  done
fi

# Create missing queue directories and fix their ownership (a freshly seeded
# or restored spool volume), then validate the configuration.
postfix check >>"${LOGFILE}" 2>&1 || log "WARNING: postfix check reported problems, see ${LOGFILE}"

# ── Chat ──────────────────────────────────────────────────────────
if [ "${ENABLE_CHAT}" = "true" ] && [ -f "${CHAT_CONFIG}" ]; then
  # Database connection and site URL follow the environment. Mattermost
  # rewrites config.json itself at runtime, so only these keys are touched.
  CHAT_DB_CON="${CHAT_MYSQL_USER}:${CHAT_MYSQL_PASS}@tcp(${CHAT_MYSQL_HOST}:3306)/${CHAT_MYSQL_DB}?charset=utf8mb4,utf8&readTimeout=30s&writeTimeout=30s"
  if jq --arg ds "${CHAT_DB_CON}" --arg url "https://${FQDN}/chat" \
       '.SqlSettings.DriverName = "mysql" | .SqlSettings.DataSource = $ds |
        .ServiceSettings.SiteURL = $url | .ServiceSettings.EnableAPIUserDeletion = true |
        .ServiceSettings.EnableLocalMode = true' \
       "${CHAT_CONFIG}" > "${CHAT_CONFIG}.tmp" && [ -s "${CHAT_CONFIG}.tmp" ]; then
    cat "${CHAT_CONFIG}.tmp" > "${CHAT_CONFIG}"
  else
    log "WARNING: could not update ${CHAT_CONFIG}"
  fi
  rm -f "${CHAT_CONFIG}.tmp"
  # The web client is package content on the chat data volume: an existing
  # volume would serve a root.html whose scripts the image no longer has.
  # Take it from the image on every start; client/plugins is runtime data.
  CHAT_CLIENT_SEED="${SEED_DIR}/var/lib/grommunio-chat/client"
  if [ -L /var/lib/grommunio-chat/client ]; then
    # not through a link: its target would be emptied and given to grochat
    log "WARNING: /var/lib/grommunio-chat/client is a symbolic link: the chat web client is not replaced by the one of the image"
  elif [ -f "${CHAT_CLIENT_SEED}/root.html" ]; then
    install -d -o grochat -g grochat -m 0700 /var/lib/grommunio-chat/client
    find /var/lib/grommunio-chat/client -mindepth 1 -maxdepth 1 ! -name plugins -exec rm -rf {} +
    cp -a "${CHAT_CLIENT_SEED}/." /var/lib/grommunio-chat/client/ \
      || log "ERROR: could not copy the chat web client to /var/lib/grommunio-chat/client (volume full or read-only?); chat does not load in the browser until a start has copied it"
  fi
  install -d -o grochat -g grochat /var/log/grommunio-chat
  touch /var/log/grommunio-chat/mattermost.log
  chown -R grochat:grochat /etc/grommunio-chat /var/lib/grommunio-chat /var/log/grommunio-chat 2>/dev/null || true
  chmod 0640 "${CHAT_CONFIG}"
  sed -i 's/^autostart=false/autostart=true/' /etc/supervisor.d/grommunio-chat.conf
else
  sed -i 's/^autostart=true/autostart=false/' /etc/supervisor.d/grommunio-chat.conf
fi

# ── Keycloak ──────────────────────────────────────────────────────
# Sign-in of grommunio Web through Keycloak, operated elsewhere or bundled.
# Once activated only ENABLE_KEYCLOAK=false brings the password login back:
# a fallback would bypass a second factor configured in Keycloak.
# Nothing here stops the start or writes a setting of gromox or of a mail
# protocol: mail does not depend on the sign-in.
KC_WEBCONF=/etc/gromox/keycloak.json
KC_KEY=/etc/gromox/bearer_pubkey
KC_MARKER=/etc/gromox/keycloak.active
KC_ACCEPT=/etc/gromox/keycloak.accept-key
KC_IMPORT=/etc/gromox/oidc-import.json
KC_RUN=/run/gromox-keycloak
KC_LOC=/etc/grommunio-common/nginx/locations.d/grommunio-keycloak.conf
KC_ADMIN_LOC=/etc/grommunio-admin-common/nginx.d/grommunio-keycloak.conf
KC_PROXY=/etc/grommunio-common/nginx/keycloak-proxy.inc
# read before conf.d/grommunio*.conf, whose server blocks use its log format
KC_HTTP=/etc/nginx/conf.d/00-grommunio-keycloak.conf

# true when something is mounted at DIR or below it, or when that cannot be told
kc_mounted() {
  local dir mnt
  if ! dir=$(realpath -e -- "$1" 2>/dev/null) || [ ! -r /proc/self/mountinfo ]; then
    return 0
  fi
  while read -r _ _ _ _ mnt _; do
    case "${mnt}" in "${dir}"|"${dir}"/*) return 0 ;; esac
  done < /proc/self/mountinfo
  return 1
}

# A directory in the place of a file goes with what it holds (nginx includes
# by pattern and would not start), unless something is mounted there.
kc_nginx_rm() {
  local f
  for f in "$@"; do
    if [ ! -d "${f}" ] || [ -L "${f}" ]; then
      rm -f "${f}"
    elif ! kc_mounted "${f}" && rm -rf --preserve-root=all --one-file-system -- "${f}"; then
      log "WARNING: ${f} was a directory and has been removed with what it held: it is the place of a web server file of Keycloak"
    fi
  done
}

kc_nginx_remove() { kc_nginx_rm "${KC_LOC}" "${KC_ADMIN_LOC}" "${KC_PROXY}" "${KC_HTTP}"; }

# a key with neither marker nor origin note was put there by other means
kc_key_own() { [ -e "${KC_MARKER}" ] || [ -e "${KC_KEY}.origin" ]; }

# keycloak.json alone counts: written by an image that knew no marker
kc_activated() { [ -e "${KC_MARKER}" ] || [ -e "${KC_WEBCONF}" ]; }

kc_key_remove() {
  rm -f "${KC_KEY}" "${KC_KEY}".tmp.* "${KC_ACCEPT}" "${KC_ACCEPT}".tmp.*
  # a key that cannot be removed keeps its origin note: the next start retries
  if [ ! -e "${KC_KEY}" ]; then rm -f "${KC_KEY}.origin" "${KC_KEY}.origin".tmp.*; fi
}

# what the sign-in keeps besides the key, keycloak.json and the marker
kc_clear() {
  enable_program keycloak-watch false
  rm -f "${KC_WEBCONF}".tmp.* "${KC_IMPORT}" "${KC_IMPORT}".tmp.* "${KC_MARKER}".tmp.*
  rm -rf "${KC_RUN}"
  kc_nginx_remove
}

# /etc/gromox belongs to the account of the admin interface: temporary names
# nobody can guess (mktemp), renames that never enter a directory (mv -T)

# no redirection to the name itself: it would follow a link placed there
kc_marker() {
  local tmp
  if [ -f "${KC_MARKER}" ] && [ ! -L "${KC_MARKER}" ]; then return 0; fi
  rm -f "${KC_MARKER}".tmp.*
  tmp=$(mktemp "${KC_MARKER}.tmp.XXXXXX" 2>/dev/null) || return 1
  if mv -fT "${tmp}" "${KC_MARKER}" 2>/dev/null; then return 0; fi
  rm -f "${tmp}"
  return 1
}

# keycloak.json with {}: grommunio Web accepts no password and says that
# sign-in is not available. Read by its php-fpm pool, which runs as groweb.
kc_placeholder() {
  local tmp
  tmp=$(mktemp "${KC_WEBCONF}.tmp.XXXXXX" 2>/dev/null) || return 1
  if printf '{}\n' > "${tmp}" && chown root:groweb "${tmp}" && chmod 0640 "${tmp}" && mv -fT "${tmp}" "${KC_WEBCONF}"; then
    return 0
  fi
  rm -f "${tmp}"
  return 1
}

# mailboxes that authenticate against LDAP; -1 when they cannot be counted
kc_ldap_users() {
  local n
  n=$(MYSQL_PWD="${MYSQL_PASS}" timeout 3 mariadb --connect-timeout=2 -u "${MYSQL_USER}" -h "${MYSQL_HOST}" -N -B \
        -e "SELECT COUNT(*) FROM users WHERE externid IS NOT NULL AND maildir<>''" "${MYSQL_DB}" 2>/dev/null)
  case "${n}" in ''|*[!0-9]*) n=-1 ;; esac
  echo "${n}"
}

# the tables gromox reads when it verifies a password
KC_ACCOUNT_TABLES="users user_properties domains orgs orgparam default_orgparam altnames aliases"

# kc_account_sql USER DATABASE PASSWORD, the three escaped for SQL already
kc_account_sql() {
  local t
  printf "CREATE USER IF NOT EXISTS '%s'@'%%' IDENTIFIED BY '%s';\n" "$1" "$3"
  printf "ALTER USER '%s'@'%%' IDENTIFIED BY '%s';\n" "$1" "$3"
  for t in ${KC_ACCOUNT_TABLES}; do
    printf "GRANT SELECT ON \`%s\`.\`%s\` TO '%s'@'%%';\n" "$2" "${t}" "$1"
  done
}

# Status 1 with the reason when NAME is in use elsewhere (the list holds the
# defaults of the other containers) or ends in a blank the server would drop.
kc_account_name() {
  local entry part host user h u
  case "$1" in
    " "*|*" "|*[[:cntrl:]]*)
      echo "a name that begins or ends with a blank or holds a control character, which the database server may take for another account"
      return 1 ;;
  esac
  case "$1" in
    root)
      echo "the administrator of the database server"
      return 1 ;;
    mariadb.sys|mysql|healthcheck|mysql.sys|mysql.session|mysql.infoschema)
      echo "an account of the database server itself"
      return 1 ;;
  esac
  if [ "$1" = "${MYSQL_USER:-}" ]; then
    echo "the account of gromox (MYSQL_USER)"
    return 1
  fi
  for entry in CHAT:: FILES:files-db:grofiles OFFICE:office-db:groffice ARCHIVE:archive-db:groarchive KEYCLOAK:keycloak-db:grokeycloak; do
    IFS=: read -r part host user <<< "${entry}"
    h="${part}_MYSQL_HOST"; u="${part}_MYSQL_USER"
    host="${!h:-${host}}"; user="${!u:-${user}}"
    if [ -n "${host}" ] && [ "${host,,}" = "${MYSQL_HOST,,}" ] && [ "$1" = "${user}" ]; then
      echo "the account that ${u} names on the same database server"
      return 1
    fi
  done
  return 0
}

# Read-only account of the bundled Keycloak on the gromox database: created as
# database root, password set at every start (hence kc_account_name), nothing
# revoked. No password in an argument list. Status 0 done, 1 statements not
# run (KC_ACCOUNT_SAID: what the client said), 2 no answer, 3 name refused.
KC_ACCOUNT_SAID=""
kc_account() {
  local name="${KEYCLOAK_GROMOX_MYSQL_USER:-grokeycloak_ro}" user db pass out rc line why off="" shown
  local both="If the account is in place already, with the password Keycloak has for it (KEYCLOAK_GROMOX_MYSQL_PASS), nothing is lost; otherwise nobody can sign in through Keycloak until it is"
  KC_ACCOUNT_SAID=""
  if ! why=$(kc_account_name "${name}"); then
    if ! kc_activated; then off="Keycloak sign-in stays off: "; fi
    shown="${name//[[:cntrl:]]/?}"
    log "ERROR: ${off}KEYCLOAK_GROMOX_MYSQL_USER names ${shown}, ${why}. gromox-core sets the password of the account that variable names at every start, so it has to be an account that nothing but the bundled Keycloak uses (default: grokeycloak_ro). Nothing was sent to the database, ${shown} is as it was"
    return 3
  fi
  if [ -z "${MYSQL_ROOT_PASS:-}" ] || [ -z "${KEYCLOAK_GROMOX_MYSQL_PASS:-}" ]; then
    log "ERROR: the account ${name} (KEYCLOAK_GROMOX_MYSQL_USER) of Keycloak on database ${MYSQL_DB} needs MYSQL_ROOT_PASS (to create it) and KEYCLOAK_GROMOX_MYSQL_PASS (its password); one of them is empty. ${both}"
    return 1
  fi
  user=$(sql_esc "${name}")
  db="${MYSQL_DB//\`/\`\`}"
  pass=$(sql_esc "${KEYCLOAK_GROMOX_MYSQL_PASS}")
  out=$(kc_account_sql "${user}" "${db}" "${pass}" |
        MYSQL_PWD="${MYSQL_ROOT_PASS}" timeout 3 mariadb --connect-timeout=2 --default-character-set=utf8mb4 \
          -h "${MYSQL_HOST}" -u root 2>&1); rc=$?
  if [ "${rc}" -eq 0 ]; then
    kc_account_rights "${name}" "${user}"
    return 0
  fi
  # the client repeats the statement that failed: keep its ERROR line only
  out="${out//"${pass}"/<password>}"
  out="${out//"${KEYCLOAK_GROMOX_MYSQL_PASS}"/<password>}"
  line=$(printf '%s\n' "${out}" | grep -m 1 '^ERROR ')
  out=$(printf '%s\n' "${line:-${out}}" | head -n 1 | cut -c1-300)
  if [ "${rc}" -eq 124 ]; then out="no answer within three seconds"; fi
  log "ERROR: could not create or update the account ${name} (KEYCLOAK_GROMOX_MYSQL_USER) of Keycloak on database ${MYSQL_DB} as root@${MYSQL_HOST} (${out:-status ${rc}}). ${both}. The statements, for a database administrator where gromox-core cannot run them (the password is KEYCLOAK_GROMOX_MYSQL_PASS):"
  while IFS= read -r line; do
    log "  ${line}"
  done < <(kc_account_sql "${user}" "${db}" "<password>")
  if [ "${rc}" -eq 124 ]; then return 2; fi
  KC_ACCOUNT_SAID="${out}"
  return 1
}

# kc_account_rights NAME USER (USER: NAME escaped for SQL). WARNING when the
# account has more than SELECT on its tables; nothing is taken away.
kc_account_rights() {
  local t tables="" grantee dbname out n_server n_db n_table n_column rest
  for t in ${KC_ACCOUNT_TABLES}; do
    tables+="${tables:+, }'${t}'"
  done
  # BINARY: account names differ by case for the server, not for this collation
  grantee="BINARY CONCAT('''', '$2', '''@''%''')"
  dbname=$(sql_esc "${MYSQL_DB}")
  out=$(printf "SELECT (SELECT COUNT(*) FROM information_schema.USER_PRIVILEGES WHERE GRANTEE = %s AND (PRIVILEGE_TYPE <> 'USAGE' OR IS_GRANTABLE = 'YES')), (SELECT COUNT(*) FROM information_schema.SCHEMA_PRIVILEGES WHERE GRANTEE = %s), (SELECT COUNT(*) FROM information_schema.TABLE_PRIVILEGES WHERE GRANTEE = %s AND NOT (TABLE_SCHEMA = '%s' AND TABLE_NAME IN (%s) AND PRIVILEGE_TYPE = 'SELECT' AND IS_GRANTABLE = 'NO')), (SELECT COUNT(*) FROM information_schema.COLUMN_PRIVILEGES WHERE GRANTEE = %s);\n" \
          "${grantee}" "${grantee}" "${grantee}" "${dbname}" "${tables}" "${grantee}" |
        MYSQL_PWD="${MYSQL_ROOT_PASS}" timeout 2 mariadb --connect-timeout=2 --default-character-set=utf8mb4 \
          -h "${MYSQL_HOST}" -u root -N -B 2>/dev/null) || return 0
  read -r n_server n_db n_table n_column rest <<< "${out}"
  case "${n_server}${n_db}${n_table}${n_column}" in ''|*[!0-9]*) return 0 ;; esac
  if [ -z "${n_column}" ] || [ -n "${rest}" ]; then return 0; fi
  if [ $((10#${n_server} + 10#${n_db} + 10#${n_table} + 10#${n_column})) -gt 0 ]; then
    log "WARNING: the account $1 of Keycloak has more rights on the database server ${MYSQL_HOST} than SELECT on its eight tables in database ${MYSQL_DB} (${n_server} for the whole server, ${n_db} on whole databases, ${n_table} on tables, ${n_column} on columns). The bundled Keycloak needs none of them, and gromox-core takes nothing away: a database administrator can, with REVOKE (SHOW GRANTS lists what the account has)"
  fi
  return 0
}

kc_account_reads() {
  local name="${KEYCLOAK_GROMOX_MYSQL_USER:-grokeycloak_ro}" t sql=""
  if [ -z "${KEYCLOAK_GROMOX_MYSQL_PASS:-}" ]; then return 1; fi
  for t in ${KC_ACCOUNT_TABLES}; do
    sql+="SELECT 1 FROM \`${t}\` LIMIT 0;"
  done
  MYSQL_PWD="${KEYCLOAK_GROMOX_MYSQL_PASS}" timeout 2 mariadb --connect-timeout=2 --default-character-set=utf8mb4 \
    -h "${MYSQL_HOST}" -u "${name}" -N -B -e "${sql}" "${MYSQL_DB}" >/dev/null 2>&1
}

# Host names and realm in these files passed the checks of keycloak_settings;
# RESOLVER did not: the caller lets "nginx -t" decide whether they are used.
kc_nginx_write() {
  local name="${KEYCLOAK_ORIGIN#https://}" admin rc=0
  # rest of the request as written: a path without % ; # \ and an optional query
  local raw='[^%;#\\\\?]*(\?.*)?$'
  local realm_re="${KEYCLOAK_REALM//./\\.}"

  cat > "${KC_HTTP}" <<'EOF' || rc=1
# generated by gromox-container (ENABLE_KEYCLOAK=bundled)
# Access log line of the Keycloak locations: without the query string, which
# holds tokens in the sign-out request.
log_format keycloak_noquery '$remote_addr - $remote_user [$time_local] "$request_method $uri $server_protocol" $status $body_bytes_sent "$http_user_agent"';
# Request limit of the login pages of Keycloak, per client address.
limit_req_zone $binary_remote_addr zone=keycloak_login:10m rate=5r/s;
EOF

  cat > "${KC_PROXY}" <<EOF || rc=1
# generated by gromox-container: how this web server talks to the bundled
# Keycloak. The variable makes nginx look the name up when a request arrives,
# and the resolver line makes it forget the answer after five seconds: nginx
# starts while that container is absent, answers 502 until it is there, and
# finds it again when it comes back under another address.
set \$keycloak_upstream http://${KEYCLOAK_HOST}:9080;
proxy_pass \$keycloak_upstream;
resolver ${RESOLVER} valid=5s ipv6=off;
proxy_http_version 1.1;
proxy_set_header Connection "";
proxy_connect_timeout 5s;
# Keycloak believes these headers, from whoever reaches its port. Every one of
# them is set here, so that nothing a client sends in them arrives there;
# \$keycloak_host is set by the location and never comes from the request.
proxy_set_header Host \$keycloak_host;
proxy_set_header X-Forwarded-Host \$keycloak_host;
proxy_set_header X-Forwarded-Proto https;
proxy_set_header X-Forwarded-For \$remote_addr;
proxy_set_header X-Real-IP \$remote_addr;
proxy_set_header X-Forwarded-Port "";
proxy_set_header X-Forwarded-Prefix "";
proxy_set_header X-Forwarded-Ssl "";
proxy_set_header X-Forwarded-Server "";
proxy_set_header Forwarded "";
proxy_buffer_size 128k;
proxy_buffers 4 256k;
proxy_busy_buffers_size 256k;
EOF

  cat > "${KC_LOC}" <<EOF || rc=1
# generated by gromox-container (ENABLE_KEYCLOAK=bundled): the bundled
# Keycloak on the public listener.
#
# Public is what a sign-in to grommunio Web needs of realm ${KEYCLOAK_REALM}:
# its OpenID Connect endpoints, its login pages, its discovery document, and
# the static files of the pages. Everything else below /auth/ answers 404:
# the realm document, the account console, client registration, every other
# realm, the administration console and its interface, health and metrics.
#
# nginx chooses a location by the decoded and normalised path, but passes the
# path on as the client wrote it. A path that reads differently in the two
# forms could reach another part of Keycloak than its location stands for.
# So the request as written must begin with the published prefix, and its
# path must not contain a percent sign, semicolon, number sign or backslash.
#
# These locations write their access log line without the query string. For
# the same reason their own error answers (Keycloak not reachable, request
# limit, not published) are the built-in pages of nginx: the error pages of
# the server block are served by a location that logs the complete request
# line. One error_page directive ends the inheritance; nothing here answers
# 599. And the error log gets no message of theirs below "crit", because
# such a message quotes the request line.
location ^~ /auth/ {
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_page 599 /599.html;
	return 404;
}
# A published location that ends in a slash makes nginx answer its address
# without that slash with a redirect to it. These three addresses are not
# published either: 404 like the rest.
location = /auth/realms/${KEYCLOAK_REALM}/protocol/openid-connect {
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_page 599 /599.html;
	return 404;
}
location = /auth/realms/${KEYCLOAK_REALM}/login-actions {
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_page 599 /599.html;
	return 404;
}
location = /auth/resources {
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_page 599 /599.html;
	return 404;
}
location ^~ /auth/realms/${KEYCLOAK_REALM}/protocol/openid-connect/ {
	if (\$request_uri !~ "^/auth/realms/${realm_re}/protocol/openid-connect/${raw}") { return 404; }
	set \$keycloak_host ${name};
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_log /var/log/nginx/nginx-error.log crit;
	error_page 599 /599.html;
	include ${KC_PROXY};
}
location ^~ /auth/realms/${KEYCLOAK_REALM}/login-actions/ {
	if (\$request_uri !~ "^/auth/realms/${realm_re}/login-actions/${raw}") { return 404; }
	set \$keycloak_host ${name};
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_log /var/log/nginx/nginx-error.log crit;
	error_page 599 /599.html;
	# the pages that take a password: 5 requests per second and client
	# address, 100 more at once, then 429
	limit_req zone=keycloak_login burst=100 nodelay;
	limit_req_status 429;
	include ${KC_PROXY};
}
location = /auth/realms/${KEYCLOAK_REALM}/.well-known/openid-configuration {
	if (\$request_uri !~ "^/auth/realms/${realm_re}/\.well-known/openid-configuration(\?.*)?\$") { return 404; }
	set \$keycloak_host ${name};
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_log /var/log/nginx/nginx-error.log crit;
	error_page 599 /599.html;
	include ${KC_PROXY};
}
location ^~ /auth/resources/ {
	if (\$request_uri !~ "^/auth/resources/${raw}") { return 404; }
	set \$keycloak_host ${name};
	access_log /var/log/nginx/nginx-access.log keycloak_noquery;
	error_log /var/log/nginx/nginx-error.log crit;
	error_page 599 /599.html;
	include ${KC_PROXY};
}
EOF

  if [ "${KEYCLOAK_ADMIN_CONSOLE}" = "true" ] && [ -n "${KEYCLOAK_ADMIN_URL}" ]; then
    admin="${KEYCLOAK_ADMIN_URL#https://}"
    admin="${admin%/auth}"
    cat > "${KC_ADMIN_LOC}" <<EOF || rc=1
# generated by gromox-container (KEYCLOAK_ADMIN_CONSOLE=true): the
# administration console of the bundled Keycloak, its interface and realm
# master, on the TLS listener of the admin interface only. The plain listener
# on port 8080, which the admin interface uses inside the container, reads
# this file as well: there both locations answer 404.
location = /auth {
	if (\$scheme != "https") { return 404; }
	# no query string in the access log here either
	access_log /var/log/nginx/nginx-admin-access.log keycloak_noquery;
	absolute_redirect off;
	return 302 /auth/admin/;
}
location ^~ /auth/ {
	if (\$scheme != "https") { return 404; }
	set \$keycloak_host ${admin};
	# no query string in the access log and no request line in the error
	# log, as on the public listener
	access_log /var/log/nginx/nginx-admin-access.log keycloak_noquery;
	error_log /var/log/nginx/nginx-admin-error.log crit;
	include ${KC_PROXY};
	# The response headers of the admin interface (Content-Security-Policy,
	# X-Frame-Options ...) must not be added to the pages of Keycloak, which
	# bring their own. One add_header here ends the inheritance.
	proxy_hide_header Strict-Transport-Security;
	add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
}
EOF
  else
    kc_nginx_rm "${KC_ADMIN_LOC}"
  fi
  return "${rc}"
}

kc_configure() {
  local t0 errors line fetch redirect="" ldap=0 allow=false origin emerg cause import
  local account=ok arc name off="" unless="" keyleft=0

  # what this part may spend on Keycloak ends nine seconds from now
  t0="${EPOCHREALTIME:-$(date +%s).000000}"
  t0="${t0/[.,]/}"

  # The messages of keycloak_settings name no secret value.
  errors=$(mktemp 2>/dev/null) || errors=""
  if [ -n "${errors}" ]; then
    keycloak_settings 2>"${errors}"
    while IFS= read -r line; do
      if [ -n "${line}" ]; then log "${line}"; fi
    done < "${errors}"
    rm -f "${errors}"
  else
    keycloak_settings 2>/dev/null
  fi

  case "${KEYCLOAK_MODE:-invalid}" in
    off)
      # grommunio Web refuses passwords while keycloak.json exists, gromox
      # accepts tokens while bearer_pubkey exists (removed only if kc_key_own)
      if kc_key_own; then
        kc_key_remove
        if [ -e "${KC_KEY}" ]; then keyleft=1; fi
      fi
      kc_clear
      rm -f "${KC_WEBCONF}" "${KC_MARKER}"
      if [ "${keyleft}" = 1 ]; then
        log "ERROR: Keycloak sign-in: off, but ${KC_KEY} could not be removed. gromox accepts the tokens that Keycloak signs for as long as that file exists. Remove it, or remove what protects it and restart gromox-core"
      fi
      if [ -e "${KC_WEBCONF}" ]; then
        log "ERROR: Keycloak sign-in: off, but ${KC_WEBCONF} could not be removed. grommunio Web goes by that path: while it exists, grommunio Web accepts no password, and with the sign-in switched off gromox-core does not look after a sign-in through Keycloak either. Remove it, or remove what protects it and restart gromox-core: then grommunio Web uses password login"
      else
        log "Keycloak sign-in: off"
      fi
      return 0 ;;
    external|bundled) ;;
    *)
      if kc_activated; then
        # activated before: no way back to passwords but ENABLE_KEYCLOAK=false
        kc_marker || log "ERROR: could not create ${KC_MARKER}"
        kc_placeholder || log "ERROR: could not write ${KC_WEBCONF}"
        kc_key_remove
        kc_clear
        log "ERROR: Keycloak sign-in: the settings cannot be used. grommunio Web accepts no password, and nobody can sign in to it until they are corrected. Password login needs ENABLE_KEYCLOAK=false and a restart of gromox-core."
      else
        if kc_key_own; then kc_key_remove; fi
        kc_clear
        rm -f "${KC_WEBCONF}"
        log "Keycloak sign-in is off, grommunio Web uses password login"
      fi
      return 0 ;;
  esac

  fetch="${KEYCLOAK_URL%/}"
  if [ "${KEYCLOAK_MODE}" = "bundled" ]; then
    fetch="http://${KEYCLOAK_HOST}:9080/auth"
    # the realm knows one address; grommunio Web would use the browser's name
    redirect="${KEYCLOAK_ORIGIN}/web"
    # the packages grommunio-keycloak and grommunio-auth bring a colliding /auth
    rm -f /usr/share/grommunio-common/nginx/locations.d/grommunio-auth.conf \
          /usr/share/grommunio-common/nginx/upstreams.d/grommunio-auth.conf

    # mailboxes that authenticate against LDAP would be locked out
    case "${KEYCLOAK_LDAP_USERS:-}" in
      allow) allow=true ;;
      "") ;;
      *) log "WARNING: KEYCLOAK_LDAP_USERS is set to something other than allow: ignored" ;;
    esac
    ldap=$(kc_ldap_users)
    if [ "${allow}" != "true" ] && [ "${ldap}" -gt 0 ]; then
      if kc_activated; then
        log "WARNING: ${ldap} mailboxes authenticate against LDAP. The bundled Keycloak verifies passwords against the grommunio user database only; these users cannot sign in to grommunio Web. Use a Keycloak server of your own with an LDAP user federation (ENABLE_KEYCLOAK=true). KEYCLOAK_LDAP_USERS=allow ends this warning."
      else
        log "ERROR: Keycloak sign-in stays off: ${ldap} mailboxes authenticate against LDAP. The bundled Keycloak verifies passwords against the grommunio user database only; these users could no longer sign in to grommunio Web. Use a Keycloak server of your own with an LDAP user federation (ENABLE_KEYCLOAK=true), or set KEYCLOAK_LDAP_USERS=allow."
      fi
    elif [ "${allow}" != "true" ] && [ "${ldap}" -lt 0 ] && ! kc_activated; then
      log "ERROR: Keycloak sign-in stays off: the mailboxes that authenticate against LDAP could not be counted in database ${MYSQL_DB} on ${MYSQL_HOST}. The next start counts again; KEYCLOAK_LDAP_USERS=allow activates the sign-in without the count."
    fi

    # a first activation waits for the account: without it nobody could sign in
    name="${KEYCLOAK_GROMOX_MYSQL_USER:-grokeycloak_ro}"
    kc_account; arc=$?
    case "${arc}" in
      0) ;;
      1)
        if kc_account_reads; then
          log "the account ${name} is in place all the same: it reads its tables in database ${MYSQL_DB} with KEYCLOAK_GROMOX_MYSQL_PASS, and Keycloak can verify passwords with it"
        else
          account=failed
        fi ;;
      3) account=refused ;;
      *) account=failed ;;
    esac
    if [ "${account}" = "failed" ]; then
      # only a start can set the account up: it alone has MYSQL_ROOT_PASS
      if kc_activated; then
        unless="unless the account is in place already, "
      else
        off="Keycloak sign-in stays off: "
      fi
      case "${KC_ACCOUNT_SAID}" in
        *"ERROR 1146"*)
          log "ERROR: ${off}the account ${name} of Keycloak is not complete, because a table it has to read does not exist in database ${MYSQL_DB} yet. gromox creates the tables of a newer version while it starts: restart gromox-core once its services are up, and that start completes the account" ;;
        *)
          log "ERROR: ${off}the account ${name} of Keycloak on database ${MYSQL_DB} could not be set up or checked (see the ERROR above). gromox-core does both only when it starts: ${unless}restart gromox-core once the cause is removed" ;;
      esac
    fi
  fi

  # settings for keycloak-watch, which does not get the client secret in its
  # environment; jq takes it from $ENV, not from its argument list
  if install -d -m 0700 -o root -g root "${KC_RUN}" &&
     ( umask 077
       jq -n --arg mode "${KEYCLOAK_MODE}" --arg fetch "${fetch}" --arg url "${KEYCLOAK_URL}" \
             --arg realm "${KEYCLOAK_REALM}" --arg client "${KEYCLOAK_CLIENT_ID}" --arg redirect "${redirect}" \
             --argjson ldap "${ldap}" --argjson allow "${allow}" --arg account "${account}" \
         '{ mode: $mode, fetch: $fetch, url: $url, realm: $realm, ldap_users: $ldap, ldap_allow: $allow,
            account: $account,
            keycloak_json: ({ "realm": $realm,
                              "auth-server-url": $url,
                              "resource": $client,
                              "credentials": { "secret": $ENV.KEYCLOAK_CLIENT_SECRET },
                              "confidential-port": 0 }
                            + (if $redirect == "" then {} else { "redirect-url": $redirect } end)
                            + { "realm-public-key": "" }) }' > "${KC_RUN}/settings.json.tmp" ) &&
     mv -fT "${KC_RUN}/settings.json.tmp" "${KC_RUN}/settings.json"; then
    :
  else
    rm -f "${KC_RUN}/settings.json.tmp" "${KC_RUN}/settings.json"
    enable_program keycloak-watch false
    if kc_activated; then
      log "ERROR: Keycloak sign-in: could not write ${KC_RUN}/settings.json; nothing looks after the sign-in of grommunio Web until the next start"
    else
      log "ERROR: Keycloak sign-in: could not write ${KC_RUN}/settings.json. Keycloak sign-in is off, grommunio Web uses password login"
    fi
    return 0
  fi

  if [ "${KEYCLOAK_MODE}" = "bundled" ]; then
    if ! kc_nginx_write && { kc_nginx_remove; ! kc_nginx_write; }; then
      kc_nginx_remove
      log "ERROR: could not write the web server files for Keycloak: https://${KEYCLOAK_ORIGIN#https://}/auth/ is not served"
    # without a certificate nginx accepts no configuration at all
    elif [ -s "${SSL_BUNDLE_T}" ] && ! nginx -t >/dev/null 2>&1; then
      emerg=$(nginx -t 2>&1 | grep -m 1 -F '[emerg]' | cut -c1-300)
      kc_nginx_remove
      if nginx -t >/dev/null 2>&1; then
        log "ERROR: the web server does not accept the configuration for Keycloak (${emerg:-nginx -t failed}). It was removed again: https://${KEYCLOAK_ORIGIN#https://}/auth/ is not served"
      else
        # the cause lies elsewhere and is reported at the end of this script
        kc_nginx_write || kc_nginx_remove
      fi
    fi
    rm -f "${KC_IMPORT}" "${KC_IMPORT}".tmp.*
  else
    kc_nginx_remove
    # client definition to import; grommunio Web sends exactly <origin>/web
    origin="${KEYCLOAK_ORIGIN:-https://${FQDN}}"
    rm -f "${KC_IMPORT}".tmp.*
    import=$(mktemp "${KC_IMPORT}.tmp.XXXXXX" 2>/dev/null) || import=""
    if [ -n "${import}" ] &&
       jq --arg client "${KEYCLOAK_CLIENT_ID}" --arg origin "${origin}" \
         '.clientId = $client
          | .baseUrl = $origin + "/web/"
          | .redirectUris = [$origin + "/web"]
          | (.protocolMappers[] | select(.protocolMapper == "oidc-audience-mapper")
             | .config["included.client.audience"]) = $client' \
         /home/config/oidc-import.json > "${import}" && chmod 0644 "${import}" && mv -fT "${import}" "${KC_IMPORT}"; then
      :
    else
      if [ -n "${import}" ]; then rm -f "${import}"; fi
      log "WARNING: could not write ${KC_IMPORT}"
    fi
  fi

  # the cause an earlier start noted is not the cause of this one
  rm -f "${KC_RUN}/start.cause"
  KEYCLOAK_WATCH_DEADLINE=$((t0 + 9000000)) /home/scripts/keycloak-watch.sh --start
  enable_program keycloak-watch true

  if [ -e "${KC_MARKER}" ]; then
    if { [ -d "${KC_WEBCONF}" ] && [ ! -L "${KC_WEBCONF}" ]; } || { [ -d "${KC_KEY}" ] && [ ! -L "${KC_KEY}" ]; }; then
      log "Keycloak sign-in: activated, but a directory is in the place of ${KC_WEBCONF} or ${KC_KEY}: nobody can sign in to grommunio Web until it is removed"
    elif [ -s "${KC_KEY}" ]; then
      log "Keycloak sign-in: active (server ${KEYCLOAK_URL}, realm ${KEYCLOAK_REALM})"
    else
      log "Keycloak sign-in: activated, waiting for a key from ${fetch}/realms/${KEYCLOAK_REALM}"
    fi
  elif [ -e "${KC_WEBCONF}" ]; then
    # the activation could not be recorded: grommunio Web goes by the file
    log "Keycloak sign-in: ${KC_WEBCONF} exists, but the sign-in could not be recorded as activated (see the ERROR line above): grommunio Web accepts no password while that file exists"
  else
    cause=$(head -n 1 "${KC_RUN}/start.cause" 2>/dev/null)
    log "Keycloak sign-in: not active yet: ${cause:-keycloak-watch has not looked at Keycloak yet}; grommunio Web uses password login"
  fi
}

# a first start runs this script twice: Keycloak only in the second run
if [ -f /etc/gromox/.setup/entry_done ]; then
  kc_configure
fi

# ── Let's Encrypt renewal ─────────────────────────────────────────
if [ "${SSL_INSTALL_TYPE}" = "2" ]; then
  # On an actual renewal, rebuild the bundle that nginx, postfix and the
  # gromox http/imap/pop3 daemons read (certbot only refreshes the files
  # under /etc/letsencrypt/live) and restart the TLS services.
  # $RENEWED_LINEAGE is set by certbot to the renewed cert's live directory.
  cat > /usr/local/bin/grommunio-cert-deploy <<'DEPLOY'
#!/bin/bash
[ -n "${RENEWED_LINEAGE}" ] || exit 0
cp -f "${RENEWED_LINEAGE}/fullchain.pem" /etc/grommunio-common/ssl/server-bundle.pem
cp -f "${RENEWED_LINEAGE}/privkey.pem" /etc/grommunio-common/ssl/server.key
chown gromox:gromox /etc/grommunio-common/ssl/server-bundle.pem /etc/grommunio-common/ssl/server.key 2>/dev/null || true
chmod 0644 /etc/grommunio-common/ssl/server-bundle.pem
chmod 0600 /etc/grommunio-common/ssl/server.key
/usr/local/bin/supervisorctl restart gromox-http gromox-imap gromox-pop3 postfix
DEPLOY
  chmod +x /usr/local/bin/grommunio-cert-deploy

  # Renew on the published HTTP port (host :80 -> container :8081). nginx owns
  # 8081, so free it only while a renewal actually runs: the pre/post hooks
  # fire only when at least one certificate is due. cron's default PATH does
  # not contain /usr/local/bin (supervisorctl), hence the explicit PATH.
  cat > /etc/cron.d/certbot-renew <<'EOF'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
0 */12 * * * root /usr/bin/certbot renew --quiet --standalone --http-01-port 8081 --pre-hook '/usr/local/bin/supervisorctl stop nginx' --deploy-hook /usr/local/bin/grommunio-cert-deploy --post-hook '/usr/local/bin/supervisorctl start nginx' >>/var/log/certbot-renew.log 2>&1
EOF
  chmod 0644 /etc/cron.d/certbot-renew
else
  rm -f /etc/cron.d/certbot-renew
fi

# ── Periodic jobs (replacing the packages' systemd timers) ────────
{
  echo "SHELL=/bin/bash"
  echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  # no local mailbox for cron output; failures are visible in the job logs
  echo 'MAILTO=""'
  # grommunio-web full-text search indexes: user groindex with group groweb
  # like the packaged unit, so grommunio-web can read the indexes
  if [ -n "${INDEX_SCHEDULE}" ] && [ -x /usr/bin/grommunio-index ]; then
    echo "${INDEX_SCHEDULE} root sudo -u groindex -g groweb /usr/bin/grommunio-index -Aq >>/var/log/grommunio-index.log 2>&1"
  fi
  [ -x /usr/libexec/grommunio-web/session-cleanup ] && \
    echo "*/15 * * * * groweb /usr/libexec/grommunio-web/session-cleanup >/dev/null 2>&1"
  # purge soft-deleted items and orphaned attachments (gromox-cleaner.timer);
  # the parentheses are gromox-mbop arguments, hence quoted for the shell
  PURGETIME=$(sed -n 's/^softdelete_purgetime[[:space:]]*=[[:space:]]*//p' /etc/gromox/gromox.cfg 2>/dev/null | tail -1)
  echo "30 3 * * * root /usr/sbin/gromox-mbop -v foreach.here.mb '(' purge-softdelete -t ${PURGETIME:-30d} -r / ')' '(' purge-datafiles ')' >>/var/log/gromox-cleaner.log 2>&1"
  [ -x /usr/sbin/grommunio-spam-run.sh ] && \
    echo "40 4 * * * root /usr/sbin/grommunio-spam-run.sh >/dev/null 2>&1"
} > /etc/cron.d/grommunio
chmod 0644 /etc/cron.d/grommunio
touch /var/log/grommunio-index.log /var/log/gromox-cleaner.log
chown groindex:groweb /var/log/grommunio-index.log
# indexes written by an earlier version with the wrong group
if [ -d /var/lib/grommunio-web/sqlite-index ]; then
  find /var/lib/grommunio-web/sqlite-index -mindepth 1 -maxdepth 1 ! -group groweb -exec chgrp -R groweb {} + 2>/dev/null || true
fi

echo "# Do not delete this file unless you know what you do!" > /etc/grommunio-common/setup_done

redirect_nginx_logs

if [ -s "${SSL_BUNDLE_T}" ] && ! nginx -t >/dev/null 2>&1; then
  log "WARNING: nginx configuration test failed:"
  nginx -t 2>&1 | tee -a "${LOGFILE}"
fi

exit 0
