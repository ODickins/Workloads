#!/bin/sh
# admin-password: replaces Zabbix's default Admin password ("zabbix") with the one from the
# admin Secret. Runs as a container in the web pod, from the pinned postgres image: psql reads
# the Admin password hash, busybox wget talks to the frontend's API over the pod's loopback.
#
# The decision comes from the database, never from a login error: the API answers "Incorrect
# user name or password or account is temporarily blocked" for a wrong password, a blocked
# account and LDAP failures alike. Every few seconds (every 30 once done) this reads the stored
# hash of Admin:
#   default   still the hash of "zabbix" from Zabbix's data.sql (the frontend never rehashes on
#             login, only on create/update): not ready; log in as Admin/zabbix and set the
#             password from the Secret with user.update, retrying every 2 seconds (for example
#             while the account is blocked after failed logins);
#   custom    another hash, or no user named Admin: ready (the web pod gets traffic);
#   noschema  the server is still creating the schema: not ready, wait.
# If the database can't be read, readiness stays as it is. A later reset to the default hash
# makes the pod not ready again until the password is replaced.
#
# Connection: the settings the "db" init container wrote to /run/zabbix-db (TLS included),
# password from its pgpass file. The new password is read from a file and sent in a request
# body on the in-memory /tmp: never in arguments, the environment or logs. (The API session
# token is a wget argument for the moment of the call: visible only inside this container.)
set -u
umask 077

ZDB=${ZBX_DB_DIR:-/run/zabbix-db}
PW_FILE=${ZBX_ADMIN_PASSWORD_FILE:-/run/secrets/zabbix-admin/password}
API=${ZBX_API_URL:-http://127.0.0.1:8080/api_jsonrpc.php}
WORK=${ZBX_ADMIN_WORK_DIR:-/tmp}
DONE=$WORK/done
# Same constant as in zabbix-db.sh (a test checks both against the pinned server image).
DEFAULT_ADMIN_HASH='$2y$10$92nDno4n0Zm7Ej7Jfsz8WukBfgSS/U0QkIuu8WkJPihXBb2A1UrEK'

log() { printf 'admin-password: %s\n' "$*" >&2; }
# Logs a message unless it repeats the previous one (kept in a file: attempts run in a child).
say() { [ "$1" = "$(cat "$WORK/last" 2>/dev/null)" ] || log "$1"; printf '%s' "$1" > "$WORK/last"; }
die() { log "ERROR: $*"; exit 1; }

[ -r "$PW_FILE" ] || die "no password file at $PW_FILE"
pw=$(cat "$PW_FILE")
case $pw in *[![:print:]]*) die "the Admin password must be printable ASCII (no line breaks)" ;; esac
[ "${#pw}" -ge 8 ] || die "the Admin password must be at least 8 characters"
[ "$pw" != zabbix ] || die "the Admin password in the Secret is the default one"

# Connection settings from the init container (exports DB_SERVER_*, POSTGRES_*_FILE, PGSSL*).
[ -r "$ZDB/env" ] || die "no database settings in $ZDB (did the db init container run?)"
. "$ZDB/env"
export PGHOST="$DB_SERVER_HOST" PGPORT="$DB_SERVER_PORT" PGDATABASE="$POSTGRES_DB"
export PGUSER="$(cat "$POSTGRES_USER_FILE")" PGPASSFILE="$ZDB/pgpass"
export PGAPPNAME=zabbix-admin-password PGCONNECT_TIMEOUT=5
unset PGPASSWORD
SCHEMA=${DB_SERVER_SCHEMA:-public}

# Query output only: warnings and notices (e.g. a collation version mismatch, reported on every
# connection) go to a file and are shown only when the query fails.
export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=error"
sql() { psql -X -w -q -A -t -v ON_ERROR_STOP=1 -v schema="$SCHEMA" -v h="$DEFAULT_ADMIN_HASH" 2>"$WORK/sql.err"; }
sql_error() { tr '\n' ' ' < "$WORK/sql.err" 2>/dev/null; }

# Prints default | custom | noschema; fails (with the error) when the database can't be read.
admin_state() {
    t=$(echo "SELECT to_regclass(format('%I.users', :'schema')) IS NOT NULL" | sql) || { sql_error; return 1; }
    [ "$t" = t ] || { echo noschema; return 0; }
    s=$(echo "SELECT coalesce((SELECT CASE WHEN passwd = :'h' THEN 'default' ELSE 'custom' END FROM :\"schema\".users WHERE username = 'Admin'), 'custom')" | sql) ||
        { sql_error; return 1; }
    echo "$s"
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
field() { printf '%s' "$1" | sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p"; }
message() {
    m=$(printf '%s' "$1" | sed -n 's/.*"data":"\([^"]*\)".*/\1/p')
    printf '%s' "${m:-$(printf '%s' "$1" | head -c 200)}"
}

# POSTs the JSON in $WORK/req (optionally with a bearer token) and prints the reply.
call() {
    if [ -n "${1:-}" ]; then
        wget -q -T 30 -O - --header 'Content-Type: application/json-rpc' --header "Authorization: Bearer $1" \
            --post-file "$WORK/req" "$API" 2>&1
    else
        wget -q -T 30 -O - --header 'Content-Type: application/json-rpc' --post-file "$WORK/req" "$API" 2>&1
    fi
}

# One attempt to replace the default password. Fails while the API refuses Admin/zabbix (not
# up yet, account blocked, ...).
set_password() {
    printf '%s' '{"jsonrpc":"2.0","method":"user.login","params":{"username":"Admin","password":"zabbix","userData":true},"id":1}' > "$WORK/req"
    reply=$(call)
    token=$(field "$reply" sessionid)
    userid=$(field "$reply" userid)
    if [ -z "$token" ] || [ -z "$userid" ]; then
        say "Admin still has the default password; the API refused Admin/zabbix ($(message "$reply")): retrying"
        return 1
    fi
    printf '{"jsonrpc":"2.0","method":"user.update","params":{"userid":"%s","current_passwd":"zabbix","passwd":"%s"},"id":2}' \
        "$userid" "$(json_escape "$pw")" > "$WORK/req"
    reply=$(call "$token")
    rm -f "$WORK/req"
    # Always end the session: Admin's sessions don't expire by themselves (autologout 0). (Zabbix
    # 8.0 already ends it with the password change; logging out covers every other case.)
    logout "$token"
    case $reply in
        *'"result"'*) log "Admin password set from the Secret"; return 0 ;;
    esac
    say "ERROR: the API refused the new password ($(message "$reply")); check the admin Secret. Retrying."
    return 1
}

logout() {
    printf '%s' '{"jsonrpc":"2.0","method":"user.logout","params":[],"id":3}' > "$WORK/req"
    out=$(call "$1")
    rm -f "$WORK/req"
    case $out in *'"result":true'*|*'Session terminated'*) ;; *) log "WARNING: could not log out the Admin session ($(message "$out"))" ;; esac
}

# Child mode, run by the loop below while it holds a PostgreSQL advisory lock (so with several
# web replicas only one tries Admin/zabbix at a time, and only after reading the hash again
# under the lock). Writes ok | fail | changed to $WORK/attempt, logs to $WORK/attempt.log.
if [ "${1:-}" = --attempt ]; then
    exec 2>>"$WORK/attempt.log"
    if st=$(admin_state) && [ "$st" = default ]; then
        if set_password; then echo ok; else echo fail; fi
    else
        echo changed
    fi > "$WORK/attempt"
    exit 0
fi

# Arbitrary constant: the advisory lock all web pods of a database use for the change.
LOCK_KEY=726330518
SELF=$0
attempt() {
    rm -f "$WORK/attempt" "$WORK/attempt.log"
    printf '%s\n' "SELECT pg_try_advisory_lock($LOCK_KEY) AS got \\gset" '\if :got' "\\! sh '$SELF' --attempt" '\endif' |
        psql -X -w -q -v ON_ERROR_STOP=1 >/dev/null 2>"$WORK/sql.err"
    rc=$?
    [ ! -s "$WORK/attempt.log" ] || cat "$WORK/attempt.log" >&2
    result=$(cat "$WORK/attempt" 2>/dev/null)
    case $result in
        ok|changed) return 0 ;;
        fail) return 1 ;;
    esac
    if [ "$rc" -ne 0 ]; then say "cannot reach the database: $(sql_error)"
    else say "another web pod is replacing the Admin password: waiting"
    fi
    return 1
}

rm -f "$DONE" "$WORK/req" "$WORK/last"
trap 'exit 0' TERM INT
nap() { sleep "$1" & wait $! || true; }
while :; do
    if ! st=$(admin_state); then
        say "cannot read the Admin password state yet: $st"
        nap 5; continue
    fi
    case $st in
        custom)
            [ -e "$DONE" ] || { : > "$DONE"; say "Admin does not have the default password: nothing to do"; }
            nap 30 ;;
        noschema)
            say "waiting for the Zabbix server to create the schema"
            nap 2 ;;
        default)
            [ ! -e "$DONE" ] || { rm -f "$DONE"; log "Admin has the default password again: not ready until it is replaced"; }
            attempt || nap 2 ;;
        *)
            say "unexpected state '$st'"; nap 5 ;;
    esac
done
