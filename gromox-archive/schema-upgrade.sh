#!/bin/bash
# Applies the schema changes of the installed grommunio-archive package
# (db-upgrade-grommunio.sql) to an existing archive database. Supervisor
# program: the archive services come up first and work on the previous schema
# until it is done. The SQL only changes what differs: safe to repeat.
. /home/common/helpers

log() { logmsg "schema-upgrade: $*"; }

SQL=/usr/share/grommunio-archive/db-upgrade-grommunio.sql
CONF=/etc/grommunio-archive/grommunio-archive.conf

# from the piler configuration: the password is no longer in the environment
confval() { sed -n "s/^$1=//p" "${CONF}" 2>/dev/null | tail -n 1; }
DB_HOST=$(confval mysqlhost)
DB_USER=$(confval mysqluser)
DB_PASS=$(confval mysqlpwd)
DB_NAME=$(confval mysqldb)
# give up after 120 s of lock wait: a waiting change holds up the archive
archive_db() {
  MYSQL_PWD="${DB_PASS}" mariadb --init-command="SET SESSION lock_wait_timeout=120" \
    -h"${DB_HOST}" -u"${DB_USER}" "${DB_NAME}" "$@"
}

# columns and indexes: tells an upgrade from a run that found nothing to do
schema() {
  archive_db -N -s -e "SELECT table_name, column_name, column_type, is_nullable FROM information_schema.columns WHERE table_schema = DATABASE() ORDER BY 1, 2;
    SELECT table_name, index_name, seq_in_index, column_name FROM information_schema.statistics WHERE table_schema = DATABASE() ORDER BY 1, 2, 3;"
}

# The statement of a stopped run goes on executing on the server: wait for
# such changes (a user sees its own connections without any privilege).
other_changes() {
  archive_db -N -s -e "SELECT COUNT(*) FROM information_schema.processlist WHERE db = DATABASE() AND id <> CONNECTION_ID()
    AND (info LIKE 'ALTER TABLE%' OR info LIKE 'CREATE INDEX%' OR info LIKE 'RENAME TABLE%')" 2>/dev/null
}
wait_for_other_changes() {
  local n said=false
  while n=$(other_changes) && [ "${n:-0}" != "0" ]; do
    "${said}" || log "the server is still executing a schema change of another run, waiting for it"
    said=true
    sleep 10
  done
}

if [ ! -f "${SQL}" ]; then
  log "${SQL} not found, nothing to apply"
  exec sleep infinity
fi

for _ in $(seq 1 60); do
  /home/common/healthcheck.sh --essential >/dev/null 2>&1 && break
  sleep 5
done

log "applying pending schema changes to archive database ${DB_NAME}, if any (a table rebuild takes a while on a large archive)"
ERR=$(mktemp)
START=$(date +%s)
DONE=false
if BEFORE=$(schema 2>"${ERR}"); then
  # ERROR 1061 (duplicate key name): another run created that index meanwhile.
  # The SQL creates two indexes, so two repeats are enough. ERROR 1205 (lock
  # wait limit) while another run executes a change: wait for it and repeat.
  for _ in 1 2 3; do
    wait_for_other_changes
    if archive_db < "${SQL}" >/dev/null 2>"${ERR}"; then
      AFTER=$(schema 2>"${ERR}") && DONE=true
      break
    fi
    grep -q '^ERROR 1061 ' "${ERR}" && continue
    grep -q '^ERROR 1205 ' "${ERR}" && [ "$(other_changes)" -gt 0 ] 2>/dev/null && continue
    break
  done
fi
if "${DONE}"; then
  if [ "${BEFORE}" = "${AFTER}" ]; then
    log "archive database ${DB_NAME} is current, nothing was changed"
  else
    log "archive database ${DB_NAME} upgraded in $(( $(date +%s) - START )) s"
  fi
else
  # the client prints the failing statement first, then its "ERROR ..." line
  CAUSE=$(grep -m1 '^ERROR' "${ERR}" || tr '\n' ' ' < "${ERR}")
  log "ERROR: schema upgrade of archive database ${DB_NAME} failed after $(( $(date +%s) - START )) s: ${CAUSE:0:400}"
  log "ERROR: the archive keeps running on the previous schema. The upgrade is tried again on the next start, or with: supervisorctl restart grommunio-archive-schema-upgrade"
fi
rm -f "${ERR}"

# stay RUNNING: the health check counts an exited program as failed
exec sleep infinity
