# Keycloak for grommunio: the packaged Keycloak (grommunio-keycloak) with the
# grommunio user federation and login theme. One service, no supervisord: the
# entrypoint replaces itself with catatonit, which runs Keycloak.

FROM opensuse/leap:16.1

ARG GROMMUNIO_REPO=openSUSE_Leap_16.1

# Accounts with the fixed IDs of sysusers.conf, before any package creates them
RUN --mount=type=bind,source=gromox-keycloak/sysusers.conf,target=/tmp/sysusers.conf \
    /usr/sbin/sysusers2shadow < /tmp/sysusers.conf

# Patches released since the base image was built, see gromox-core/Dockerfile.
# mariadb-client for the entrypoint's wait for the databases, which can hang
# without a timeout. In [mariadb-client] only: the other programs refuse it.
RUN zypper -n ref && \
    for pass in 1 2 3; do \
      zypper -n patch --no-recommends --with-interactive; rc=$?; \
      case $rc in 0|102) break ;; 103) ;; *) exit $rc ;; esac; \
    done && \
    { [ "$rc" != 103 ] || { echo "zypper patch still returns 103 after 3 passes" >&2; exit 1; }; } && \
    zypper -n install -y --no-recommends curl jq catatonit timezone mariadb-client && \
    zypper clean -a && \
    printf '[mariadb-client]\nconnect-timeout=5\n' > /etc/my.cnf

# Package channel: "community" or "supported", see gromox-core/Dockerfile.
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
	  zypper -n refresh grommunio && \
	  zypper clean -a

# gromox for pam_gromox.so: the federation checks passwords through PAM. It
# must be the same gromox build as in the gromox-core image. The last commands
# record the release and the package versions for the entrypoint's log line.
RUN --mount=type=secret,id=grommunio_repo --mount=type=tmpfs,target=/etc/zypp/credentials.d \
    { [ ! -s /run/secrets/grommunio_repo ] || install -m 0600 /run/secrets/grommunio_repo /etc/zypp/credentials.d/grommunio; } && \
    zypper --non-interactive install -y --no-recommends grommunio-keycloak gromox \
       || { echo "Retry 1..."; zypper clean -a; sleep 5; \
            zypper --non-interactive install -y --no-recommends grommunio-keycloak gromox; } \
       || { echo "Retry 2..."; zypper clean -a; sleep 10; \
            zypper --non-interactive install -y --no-recommends grommunio-keycloak gromox; } \
       && mkdir -p /usr/share/gromox-container /usr/share/gromox-keycloak \
       && { LC_ALL=C zypper --non-interactive --no-refresh info -r grommunio grommunio-release 2>/dev/null \
            | sed -n 's/^Version *: *\([0-9][0-9.]*\)-.*/\1/p' | head -n 1 > /usr/share/gromox-container/release; } \
       && rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}\n' grommunio-keycloak gromox \
            | paste -sd, | sed 's/,/, /g' > /usr/share/gromox-keycloak/packages \
       && zypper clean -a

# No package is installed after this point: accounts must match sysusers.conf
RUN --mount=type=bind,source=gromox-keycloak/sysusers.conf,target=/tmp/sysusers.conf \
    awk -v conf=gromox-keycloak/sysusers.conf ' \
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

# Keycloak is built here and started with --optimized, so that a container
# start changes nothing below /opt/grommunio-keycloak/lib, which belongs to
# root. The build needs the federation's properties file: an empty one will do.
COPY --chmod=0644 gromox-keycloak/build.conf /usr/share/gromox-keycloak/build.conf
RUN : > /etc/grommunio-keycloak/grommunio.properties && \
    /opt/grommunio-keycloak/bin/kc.sh --config-file /usr/share/gromox-keycloak/build.conf build && \
    chown root:root /opt/grommunio-keycloak/lib/quarkus && \
    chown -R groauth:gromox /opt/grommunio-keycloak/data

# The federation's JNA by default unpacks its native library into the temporary
# directory at run time (impossible with noexec): unpacked here, see entrypoint.
RUN case "$(uname -m)" in x86_64) arch=x86-64 ;; aarch64) arch=aarch64 ;; *) echo "unsupported architecture" >&2; exit 1 ;; esac && \
    install -d /usr/lib64/gromox-keycloak && cd /usr/lib64/gromox-keycloak && \
    java -m jdk.jartool/sun.tools.jar.Main -xf /opt/grommunio-keycloak/lib/lib/main/net.java.dev.jna.jna-[0-9]*.jar "com/sun/jna/linux-${arch}/libjnidispatch.so" && \
    mv "com/sun/jna/linux-${arch}/libjnidispatch.so" . && rmdir -p "com/sun/jna/linux-${arch}" && \
    chmod 0755 libjnidispatch.so && rm -rf /tmp/hsperfdata_root

# The entrypoint writes only to /run/gromox-keycloak (owned by the Keycloak
# user, for a container started as that user). A read-only root file system
# needs only it, /tmp and /opt/grommunio-keycloak/data writable.
RUN rm -f /etc/grommunio-keycloak/keycloak.conf /etc/grommunio-keycloak/grommunio.properties && \
    find /etc/gromox -mindepth 1 -delete && \
    install -d -m 0750 -o groauth -g gromox /run/gromox-keycloak && \
    ln -s /run/gromox-keycloak/keycloak.conf /etc/grommunio-keycloak/keycloak.conf && \
    ln -s /run/gromox-keycloak/grommunio.properties /etc/grommunio-keycloak/grommunio.properties && \
    ln -s /run/gromox-keycloak/mysql_adaptor.cfg /etc/gromox/mysql_adaptor.cfg && \
    ln -s /run/gromox-keycloak/gromox.cfg /etc/gromox/gromox.cfg

# Sourced by the entrypoint, also when it runs as the Keycloak user. chmod and
# not COPY --chmod, which would give its mode to the directory as well.
COPY common/helpers common/keycloak-settings.sh /home/common/
RUN chmod 0644 /home/common/helpers /home/common/keycloak-settings.sh
COPY --chmod=0755 gromox-keycloak/docker-entrypoint.sh gromox-keycloak/healthcheck.sh gromox-keycloak/realm-setup.sh /home/

# Build id for the entrypoint's first log line. Last: no step depends on it.
ARG GROMMUNIO_BUILD=""
ENV GROMMUNIO_BUILD="${GROMMUNIO_BUILD}"

# The entrypoint itself, not an init in front of it: see the script.
ENTRYPOINT ["/home/docker-entrypoint.sh"]
