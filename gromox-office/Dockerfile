# Container image with openSUSE Leap + supervisord
#
# Description:
#
# This image runs grommunio-office/files services using supervisord as PID 1,
# eliminating the need for systemd, privileged mode, and sysbox runtime.

FROM opensuse/leap:16.1

ARG GROMMUNIO_REPO=openSUSE_Leap_16.1

# Accounts with the fixed IDs of sysusers.conf, before any package creates them
RUN --mount=type=bind,source=gromox-office/sysusers.conf,target=/tmp/sysusers.conf \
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
        nano       \
        lsof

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
# php8-sodium: grommunio Files (end-to-end encryption, password hashing).
# OPcache is part of PHP itself since 8.5 (Leap 16.1); see config/opcache.ini.
# The last command records the grommunio release for tools/publish-images.sh.
# grommunio-release is the os-release of the appliance, so it is not installed.
RUN --mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
    { [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
    zypper --non-interactive install -y vim nginx \
         mysql grommunio-common jq php-fpm redis grommunio-files rabbitmq-server grommunio-office php8-sodium \
       || { echo "Retry 1..."; zypper clean -a; sleep 5; \
            zypper --non-interactive install -y vim nginx \
              mysql grommunio-common jq php-fpm redis grommunio-files rabbitmq-server grommunio-office php8-sodium; } \
       || { echo "Retry 2..."; zypper clean -a; sleep 10; \
            zypper --non-interactive install -y vim nginx \
              mysql grommunio-common jq php-fpm redis grommunio-files rabbitmq-server grommunio-office php8-sodium; } \
       && mkdir -p /usr/share/gromox-container \
       && { LC_ALL=C zypper --non-interactive --no-refresh info -r grommunio grommunio-release 2>/dev/null \
            | sed -n 's/^Version *: *\([0-9][0-9.]*\)-.*/\1/p' | head -n 1 > /usr/share/gromox-container/release; }

# Install supervisord (Python 3.13 is the system default on openSUSE Leap 16)
RUN --mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
    { [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
    zypper -n install -y python313-pip && \
    zypper clean -a
# pip in a step of its own: only zypper needs the repository credentials
RUN pip3.13 install --no-cache-dir supervisor

# No package is installed after this point: accounts must match sysusers.conf
RUN --mount=type=bind,source=gromox-office/sysusers.conf,target=/tmp/sysusers.conf \
    awk -v conf=gromox-office/sysusers.conf ' \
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

# Generate the document server's font and theme data at build time; at
# container start this takes minutes. The entrypoint still generates it when
# the stamp file is missing.
RUN set -e; export LD_LIBRARY_PATH=/usr/libexec/grommunio-office/server/FileConverter/bin; \
    /usr/libexec/grommunio-office/server/tools/allfontsgen \
      --input="/usr/share/fonts" \
      --allfonts-web="/usr/libexec/grommunio-office/sdkjs/common/AllFonts.js" \
      --allfonts="/usr/libexec/grommunio-office/server/FileConverter/bin/AllFonts.js" \
      --images="/usr/libexec/grommunio-office/sdkjs/common/Images" \
      --selection="/usr/libexec/grommunio-office/server/FileConverter/bin/font_selection.bin" \
      --output-web="/usr/libexec/grommunio-office/fonts" \
      --use-system=true; \
    for variant in "" "--postfix=ios --params=280,224" "--postfix=android --params=280,224"; do \
      /usr/libexec/grommunio-office/server/tools/allthemesgen \
        --converter-dir="/usr/libexec/grommunio-office/server/FileConverter/bin" \
        --src="/usr/libexec/grommunio-office/sdkjs/slide/themes" \
        --output="/usr/libexec/grommunio-office/sdkjs/common/Images" ${variant}; \
    done; \
    /usr/libexec/grommunio-office/server/FileConverter/bin/x2t -create-js-cache || true; \
    touch /usr/libexec/grommunio-office/.fonts-generated

COPY common /home/common
# Seed for empty volumes (see gromox-core/Dockerfile)
RUN /home/common/seed-build.sh /var/lib/grommunio-files /var/lib/grommunio-office /var/lib/rabbitmq /var/lib/redis

COPY gromox-office/config /home/config
COPY gromox-office/entrypoint.sh gromox-office/configure.sh gromox-office/docker-entrypoint.sh /home/
RUN chmod +x /home/entrypoint.sh /home/configure.sh /home/docker-entrypoint.sh && \
    ln -s /home/common/healthcheck.sh /home/healthcheck.sh

# OPcache settings for grommunio Files; fail the build when OPcache or sodium is missing
COPY gromox-office/config/opcache.ini /etc/php8/conf.d/zz-grommunio-opcache.ini
RUN php-fpm -m | grep -qx 'Zend OPcache' && php-fpm -m | grep -qx sodium && \
    [ "$(php -r 'echo ini_get("opcache.interned_strings_buffer");')" = 16 ] || \
    { echo 'php-fpm lacks OPcache/sodium or the OPcache settings' >&2; exit 1; }

COPY gromox-office/supervisord.conf /etc/supervisord.conf
COPY gromox-office/supervisor.d /etc/supervisor.d
COPY common/supervisor-cert-watch.conf /etc/supervisor.d/cert-watch.conf

ENV HEALTHCHECK_ESSENTIAL="nginx php-fpm redis ds-docservice ds-converter rabbitmq"

ENTRYPOINT ["/home/docker-entrypoint.sh"]
