#!/bin/sh
# Bundled PostgreSQL: the role and database Zabbix uses. Idempotent; runs
#   - at the first start, from /docker-entrypoint-initdb.d (the image's entrypoint, against its
#     temporary server), so the role exists before PostgreSQL accepts network connections;
#   - at every start with --wait (in the background, from the container's command): waits for
#     the real server, then creates what is missing and sets the role's password from the Secret
#     again, retrying with backoff until that works, and then writes the marker the readiness
#     probe checks. So a rotated or regenerated Secret takes effect at the next restart of the
#     database pod, and a failure keeps the pod unready (with the error in the log) instead of
#     passing silently.
# At the first start it also writes /var/lib/postgresql/.zabbix-initdb-complete once the role
# and database exist; until then the container's command treats the data as an interrupted
# first start (and initialises it again).
# The role owns the Zabbix database but is not a superuser: enough to create and upgrade the
# schema, not enough to run programs or read files in the database pod (COPY ... PROGRAM).
# Connects as the bootstrap superuser over the local socket (trust). The password is read from
# the Secret file inside psql (never in arguments), and statement logging is turned off for the
# session, so it doesn't reach the server log either.
set -eu
PSQL="psql -X -q -v ON_ERROR_STOP=1 --username ${POSTGRES_USER:-postgres} --dbname postgres"
log() { echo "zabbix-postgresql-role: $*"; }

MARKER=/var/run/postgresql/zabbix-role-ready

sync_role() {
$PSQL -v user="$ZBX_DB_USER" -v db="$ZBX_DB_NAME" <<'SQL'
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET log_min_error_statement = 'panic';
SET log_duration = off;
\set pw `cat /run/secrets/postgresql/password`
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'user') AS create_role \gset
\if :create_role
CREATE ROLE :"user" LOGIN PASSWORD :'pw';
\else
ALTER ROLE :"user" WITH LOGIN PASSWORD :'pw';
\endif
\unset pw
SELECT NOT EXISTS (SELECT FROM pg_database WHERE datname = :'db') AS create_db \gset
\if :create_db
CREATE DATABASE :"db" OWNER :"user";
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
\endif
SQL
}

if [ "${1:-}" != --wait ]; then
    # First start, against the entrypoint's temporary server: errors stop the initdb.
    # Tie the started marker to this cluster first (the container's command empties PGDATA
    # after an interrupted first start only if the identifier matches).
    id=$(pg_controldata "$PGDATA" | sed -n 's/^Database system identifier: *//p')
    [ -n "$id" ] || { log "ERROR: no system identifier from pg_controldata"; exit 1; }
    printf '%s\n' "$id" > /var/lib/postgresql/.zabbix-initdb-started.tmp
    mv -f /var/lib/postgresql/.zabbix-initdb-started.tmp /var/lib/postgresql/.zabbix-initdb-started
    sync_role
    log "role $ZBX_DB_USER (not a superuser, owner of database $ZBX_DB_NAME): created"
    # The first start is complete (the container's command empties an interrupted one).
    : > /var/lib/postgresql/.zabbix-initdb-complete
    rm -f /var/lib/postgresql/.zabbix-initdb-started
    exit 0
fi

# Every start, in the background: retried until it works. The pod is ready only after that
# (the readiness probe checks $MARKER, which the container's command removed at start).
set +e
wait=2
fails=0
while :; do
    # The first start runs a temporary server on the socket only (listen_addresses ''): wait
    # for the real one. Errors (no password can be in them) are logged after a few seconds
    # (not while the server is starting) and then every 30 seconds.
    if out=$($PSQL -tA -c 'SHOW listen_addresses' 2>&1) && [ -n "$out" ]; then
        if err=$(sync_role 2>&1); then
            : > "$MARKER"
            log "role $ZBX_DB_USER (not a superuser, owner of database $ZBX_DB_NAME): password set from the Secret"
            exit 0
        fi
        log "ERROR: could not set the role's password (the pod stays unready; retrying in ${wait}s): $(printf '%s' "$err" | tr '\n' ' ')"
        sleep "$wait"
        [ "$wait" -ge 60 ] || wait=$((wait * 2))
    else
        if [ -n "$out" ]; then
            fails=$((fails + 1))
            [ $((fails % 30)) -ne 5 ] || log "ERROR: PostgreSQL doesn't answer (the pod stays unready; retrying): $(printf '%s' "$out" | tr '\n' ' ')"
        fi
        sleep 1
    fi
done
