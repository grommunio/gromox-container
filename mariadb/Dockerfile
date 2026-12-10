# MariaDB for grommunio (Helm chart and docker-compose.registry.yml): the
# official MariaDB image with the current Ubuntu security updates, without apt
# and packages the database never runs, rebuilt daily with the gromox images.
#
# gosu (a Go binary that lags behind Go security releases) is replaced by
# setpriv from util-linux; the entrypoint uses it only when started as root,
# the Helm chart runs MariaDB as uid 999.
#
#   tools/publish-images.sh mariadb

# The image is published under the tag of this line (11.8). Keep in step:
# docker-compose.registry.yml, charts/grommunio (Chart.yaml, _helpers.tpl).
ARG MARIADB_IMAGE=docker.io/library/mariadb:11.8
FROM ${MARIADB_IMAGE}

# Error-Mode=any: without it a failed download of the package index exits 0.
# The first purge has no --force: the build fails when a later upstream image
# depends on one of these. Nothing runs the forced ones. /bin/sh becomes bash
# first; the diversion keeps dpkg from deleting the link together with dash.
# dpkg stays: a scanner still sees every installed package.
RUN set -eux; \
	export DEBIAN_FRONTEND=noninteractive; \
	apt-get -o APT::Update::Error-Mode=any update; \
	apt-get -y --no-install-recommends upgrade; \
	rm -f /usr/local/bin/gosu /usr/sbin/gosu; \
	dpkg --purge apt gpg gpgconf gpgv libapt-pkg6.0t64 \
		libassuan0 libffi8 libgnutls30t64 libhogweed6t64 libidn2-0 libnettle8t64 \
		libnpth0t64 libp11-kit0 libseccomp2 libsqlite3-0 libtasn1-6 libunistring5; \
	dpkg --purge --force-depends lsof adduser passwd; \
	dpkg --purge libtirpc3t64 libtirpc-common; \
	dpkg-divert --local --no-rename --add /usr/bin/sh; \
	ln -sf bash /usr/bin/sh; \
	dpkg --purge --force-remove-essential login dash; \
	rm -rf /etc/apt /var/lib/apt /var/cache/apt /var/log/apt /var/log/dpkg.log /var/log/alternatives.log

COPY --chmod=0755 mariadb/gosu /usr/local/bin/gosu
RUN set -eux; \
	[ "$(gosu mysql id -u)" = "$(id -u mysql)" ]; \
	[ "$(gosu mysql:mysql id -g)" = "$(id -g mysql)" ]; \
	[ "$(gosu 999 id -u)" = 999 ]; \
	[ "$(setpriv --reuid=999 --regid=999 --clear-groups gosu mysql id -u)" = 999 ]; \
	[ -z "$(dpkg --audit)" ]; \
	left=$(dpkg-query -W -f '${Package}\n' | grep -E -x 'apt|libapt-pkg.*|gpg.*|gnupg.*|libassuan.*|libffi.*|libgnutls.*|libhogweed.*|libidn2-.*|libnettle.*|libnpth.*|libp11-kit.*|libseccomp.*|libsqlite3-.*|libtasn1-.*|libtirpc.*|libunistring.*|lsof|login|passwd|adduser|dash' || true); \
	[ -z "${left}" ] || { echo "still installed: ${left}" >&2; exit 1; }; \
	[ "$(readlink -f /bin/sh)" = /usr/bin/bash ]; \
	sh -c 'mariadbd --version && mariadb --version && mariadb-dump --version && mariadb-backup --version' >/dev/null; \
	bash -n /usr/local/bin/docker-entrypoint.sh; bash -n /usr/local/bin/healthcheck.sh
