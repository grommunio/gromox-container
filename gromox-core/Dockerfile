# Container image with openSUSE Leap + supervisord
#
# Description:
#
# This image runs grommunio-core services using supervisord as PID 1,
# eliminating the need for systemd, privileged mode, and sysbox runtime.

FROM opensuse/leap:16.1

ARG GROMMUNIO_REPO=openSUSE_Leap_16.1

# Accounts with the fixed IDs of sysusers.conf, before any package creates them
RUN --mount=type=bind,source=gromox-core/sysusers.conf,target=/tmp/sysusers.conf \
    /usr/sbin/sysusers2shadow < /tmp/sysusers.conf

# Patches released since the base image was built. Not "zypper update": it
# changes a current base image as well.
# --with-interactive: patches that suggest a reboot are skipped without it.
# Exit status 102: reboot suggested, 103: zypper itself was patched, run again.
RUN zypper -n ref && \
    for pass in 1 2 3; do \
      zypper -n patch --no-recommends --with-interactive; rc=$?; \
      case $rc in 0|102) break ;; 103) ;; *) exit $rc ;; esac; \
    done && \
    { [ "$rc" != 103 ] || { echo "zypper patch still returns 103 after 3 passes" >&2; exit 1; }; } && \
    zypper -n install -y \
        iproute2    \
        curl    \
        patterns-base-base \
        procps  \
        sudo       \
        cronie     \
        bind-utils \
        timezone   \
        lsof       \
        nano

# Default timezone — can be overridden at runtime via the TIMEZONE env var in var.env
RUN ln -sf /usr/share/zoneinfo/Europe/Vienna /etc/localtime && \
    echo "Europe/Vienna" > /etc/timezone

# Package channel: "community" (public repository) or "supported" (subscription
# repository). Supported builds need the subscription credentials as a BuildKit
# secret in zypper credentials format (username=... / password=...):
#   docker build --build-arg GROMMUNIO_CHANNEL=supported \
#     --secret id=grommunio_repo,src=/path/to/credentials ...
# zypper needs a writable credentials file, so the secret is copied into a
# tmpfs for each RUN that uses the repository; it is not part of any layer.
ARG GROMMUNIO_CHANNEL=community
LABEL com.grommunio.channel="${GROMMUNIO_CHANNEL}"
ENV GROMMUNIO_CHANNEL="${GROMMUNIO_CHANNEL}"

RUN	--mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
	{ [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
	curl -fsSL https://download.grommunio.com/RPM-GPG-KEY-grommunio > gr.key && \
	  rpm --import gr.key && rm -f gr.key && \
	  case "${GROMMUNIO_CHANNEL}" in \
	    community) url="https://download.grommunio.com/community/${GROMMUNIO_REPO}" ;; \
	    supported) test -s /etc/zypp/credentials.d/grommunio || \
	                 { echo "GROMMUNIO_CHANNEL=supported needs --secret id=grommunio_repo,src=<credentials file>" >&2; exit 1; }; \
	               url="https://download.grommunio.com/supported/${GROMMUNIO_REPO}?credentials=grommunio" ;; \
	    *) echo "GROMMUNIO_CHANNEL must be community or supported" >&2; exit 1 ;; \
	  esac && \
	  zypper --non-interactive --quiet ar -C "${url}" grommunio && \
	  zypper --non-interactive ref && \
	  zypper -n refresh grommunio

# Install grommunio packages (retry up to 3 times for transient download errors)
# No Keycloak server (grommunio-keycloak, grommunio-auth): see gromox-keycloak
# The last command records the grommunio release for tools/publish-images.sh.
# grommunio-release is the os-release of the appliance, so it is not installed.
RUN --mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
    { [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
    zypper --non-interactive install -y vim mysql nginx \
         gromox grommunio-admin-api grommunio-admin-web grommunio-antispam \
         grommunio-common grommunio-web grommunio-index grommunio-sync grommunio-dav postfix postfix-mysql \
         grommunio-chat cyrus-sasl-saslauthd cyrus-sasl-plain jq redis \
       || { echo "Retry 1..."; zypper clean -a; sleep 5; \
            zypper --non-interactive install -y vim mysql nginx \
              gromox grommunio-admin-api grommunio-admin-web grommunio-antispam \
              grommunio-common grommunio-web grommunio-index grommunio-sync grommunio-dav postfix postfix-mysql \
              grommunio-chat cyrus-sasl-saslauthd cyrus-sasl-plain jq redis; } \
       || { echo "Retry 2..."; zypper clean -a; sleep 10; \
            zypper --non-interactive install -y vim mysql nginx \
              gromox grommunio-admin-api grommunio-admin-web grommunio-antispam \
              grommunio-common grommunio-web grommunio-index grommunio-sync grommunio-dav postfix postfix-mysql \
              grommunio-chat cyrus-sasl-saslauthd cyrus-sasl-plain jq redis; } \
       && mkdir -p /usr/share/gromox-container \
       && { LC_ALL=C zypper --non-interactive --no-refresh info -r grommunio grommunio-release 2>/dev/null \
            | sed -n 's/^Version *: *\([0-9][0-9.]*\)-.*/\1/p' | head -n 1 > /usr/share/gromox-container/release; }

# The admin API's JWT signing key must not be baked into the image (it would be
# shared by every deployment using this image); configure.sh generates it on the
# persistent volume at first start.
RUN rm -f /etc/grommunio-admin-api/jwt-privkey.pem /etc/grommunio-admin-api/jwt-pubkey.pem

# Install Certbot from openSUSE 16 packages + iconv modules (iso-2022-jp etc.)
RUN --mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
    { [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
    zypper -n install -y python313-certbot python313-certbot-nginx glibc-gconv-modules-extra

# Install supervisord (Python 3.13 is the system default on openSUSE Leap 16)
RUN --mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
    { [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
    zypper -n install -y python313-pip && \
    zypper clean -a
# pip in a step of its own: only zypper needs the repository credentials
RUN pip3.13 install --no-cache-dir supervisor

# No package is installed after this point: accounts must match sysusers.conf
RUN --mount=type=bind,source=gromox-core/sysusers.conf,target=/tmp/sysusers.conf \
    awk -v conf=gromox-core/sysusers.conf ' \
      FILENAME == "/etc/group"  { split($0, f, ":"); have["g " f[1]] = f[3]; line["g " f[1]] = "g " f[1] " " f[3]; next } \
      FILENAME == "/etc/passwd" { split($0, f, ":"); have["u " f[1]] = f[3] ":" f[4]; \
                                  line["u " f[1]] = sprintf("u %s %s:%s \"%s\" %s %s", f[1], f[3], f[4], f[5], f[6], f[7]); next } \
      $1 == "u!"                { printf "ERROR: %s: \"u! %s\" is not supported, write a \"u\" line\n", conf, $2; rc = 1; listed["u " $2] = 1; next } \
      $1 == "u" && $3 !~ /^[0-9]+:[0-9]+$/ { \
                                  printf "ERROR: %s: \"u %s\" needs UID:GID\n", conf, $2; rc = 1; listed["u " $2] = 1; next } \
      $1 == "g" || $1 == "u"    { want[$1 " " $2] = $3; listed[$1 " " $2] = 1 } \
      END { \
        PROCINFO["sorted_in"] = "@ind_str_asc"; \
        for (k in want) if (!(k in have) || have[k] != want[k]) { \
          printf "ERROR: %s pins \"%s\" to %s, the image has %s\n", conf, k, want[k], (k in have) ? have[k] : "no such entry"; rc = 1 } \
        for (k in have) if (!(k in listed)) { \
          printf "ERROR: account without a fixed ID, add to %s: %s\n", conf, line[k]; rc = 1 } \
        exit rc \
      }' /etc/group /etc/passwd /tmp/sysusers.conf

COPY common /home/common
# Snapshot of the package-provided content of every path that is a volume at
# runtime; restored into empty volumes by the entrypoint (Kubernetes PVCs start
# out empty, Docker named volumes are populated from the image).
RUN /home/common/seed-build.sh \
      /etc/gromox /etc/grommunio-admin-api /etc/grommunio-admin-common/license \
      /etc/grommunio-chat /var/lib/grommunio-chat \
      /var/lib/grommunio-admin-api /var/lib/grommunio-antispam /var/lib/grommunio-dav \
      /var/lib/grommunio-web /var/lib/redis /var/lib/gromox /var/spool/postfix

COPY gromox-core/scripts /home/scripts
COPY gromox-core/config /home/config
COPY gromox-core/entrypoint.sh gromox-core/configure.sh gromox-core/docker-entrypoint.sh /home/
RUN chmod +x /home/scripts/db.sh /home/scripts/keycloak-watch.sh /home/scripts/keycloak-accept-key \
             /home/entrypoint.sh /home/configure.sh /home/docker-entrypoint.sh && \
    ln -s /home/common/healthcheck.sh /home/healthcheck.sh

COPY gromox-core/supervisord.conf /etc/supervisord.conf
COPY gromox-core/supervisor.d /etc/supervisor.d
COPY common/supervisor-cert-watch.conf /etc/supervisor.d/cert-watch.conf

# Programs checked by "healthcheck.sh --essential" (Kubernetes probes)
ENV HEALTHCHECK_ESSENTIAL="nginx postfix gromox-http gromox-istore gromox-midb gromox-zcore gromox-delivery gromox-delivery-queue gromox-imap gromox-pop3 php-fpm grommunio-admin-api grommunio-antispam redis saslauthd"
# Programs not counted by plain "healthcheck.sh" (Compose health check)
ENV HEALTHCHECK_OPTIONAL="keycloak-watch"

ENTRYPOINT ["/home/docker-entrypoint.sh"]
