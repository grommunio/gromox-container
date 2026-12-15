#!/bin/bash
# Health of the gromox-keycloak container.
#   (none)       Keycloak is ready and the realm setup of this start succeeded
#   --ready      the readiness probe only: initialised, reaches its database
#   --essential  same as --ready (the name the other images use for probes)
#   --live       the process answers; a restart does not repair the database

# Started with the environment of the container, passwords included: go on
# without it. Nothing is looked up through the PATH of that environment.
if [ "${HEALTHCHECK_ENV:-}" != "clean" ]; then
  exec /usr/bin/env -i HEALTHCHECK_ENV=clean PATH=/usr/sbin:/usr/bin:/sbin:/bin /home/healthcheck.sh "$@"
fi

probe() {
  curl --noproxy '*' --max-time 3 -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:9000/auth/health/$1" 2>/dev/null
}

case "${1:-}" in
  --live)
    code=$(probe live)
    if [ "${code}" != "200" ]; then
      echo "Keycloak does not answer (HTTP ${code:-000} from /auth/health/live)"
      exit 1
    fi
    exit 0 ;;
  ""|--ready|--essential) ;;
  *)
    echo "usage: healthcheck.sh [--ready|--essential|--live]"
    exit 1 ;;
esac

code=$(probe ready)
if [ "${code}" != "200" ]; then
  echo "Keycloak is not ready (HTTP ${code:-000} from /auth/health/ready)"
  exit 1
fi
if [ -z "${1:-}" ] && [ ! -e /run/gromox-keycloak/state/realm-setup.done ]; then
  echo "the realm setup of this start has not succeeded (see the container log)"
  exit 1
fi
exit 0
