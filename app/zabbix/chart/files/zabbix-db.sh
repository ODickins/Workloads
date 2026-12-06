#!/bin/sh
# zabbix-db: database preparation for the Zabbix pods. Runs as the "db" init container (from the
# pinned postgres image, for psql) in the server and web pods.
#
#   1. prepare  Reads the connection from the mounted Secret (separate keys such as CloudNativePG's
#               <cluster>-app Secret, or a postgresql:// URI) and writes it, normalised, to
#               $ZDB_OUT (an in-memory emptyDir) for the Zabbix containers:
#                 env       non-secret settings, sourced by the containers' start command
#                 user      database user      (POSTGRES_USER_FILE)
#                 password  database password  (POSTGRES_PASSWORD_FILE)
#                 pgpass    libpq password file, for psql here and in upgrade hooks
#   2. check    Connects, runs SELECT 1 and reports the server version, whether TLS is in use and
#               whether the Zabbix schema exists yet (dbversion). Waits up to $ZDB_TIMEOUT
#               seconds for the database to come up; fails at once on errors that waiting
#               can't fix (wrong password, unknown database, TLS problems).
#   3. migrate  Runs the upgrade hooks, in name order (server pod only):
#                 /opt/zabbix-chart/hook-*.sh   shipped with the chart (none yet)
#                 /opt/zabbix-hooks/*.sh        from dbInit.hooksConfigMap
#               This is where steps for future upgrades (e.g. Zabbix 8 -> 9) plug in. Hooks run
#               before the Zabbix server starts, with sh, and get the connection in the
#               environment: plain `psql` works (PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSFILE,
#               PGSSLMODE, ...). Also set: ZBX_DB_SCHEMA, ZBX_DB_SCHEMA_EXISTS (true|false),
#               ZBX_DB_MANDATORY / ZBX_DB_OPTIONAL (dbversion, empty without a schema) and
#               ZBX_TARGET_VERSION (the Zabbix version being deployed). A hook must be
#               idempotent (it runs at every pod start) and exit non-zero to stop the start.
#
# The password is never put in arguments or logs: it goes from the Secret to files on the
# in-memory volume (mode 0600), and psql reads it from the pgpass file.
#
# Settings (env): ZDB_SOURCE_DIR, ZDB_FORMAT (auto|uri|fields), ZDB_URI_KEY, ZDB_HOST, ZDB_PORT,
# ZDB_NAME, ZDB_USER (defaults for "fields"), ZDB_SCHEMA, ZDB_SSLMODE (overrides the URI's),
# ZDB_CA_FILE, ZDB_CERT_FILE, ZDB_KEY_FILE, ZDB_TIMEOUT, ZDB_OUT, ZDB_CHECK, ZDB_MIGRATE,
# ZDB_ADMIN_STATE.
set -eu
umask 077

OUT=${ZDB_OUT:-/run/zabbix-db}
SRC=${ZDB_SOURCE_DIR:-/run/secrets/zabbix-db}
FORMAT=${ZDB_FORMAT:-auto}
URI_KEY=${ZDB_URI_KEY:-uri}
SCHEMA=${ZDB_SCHEMA:-public}
TIMEOUT=${ZDB_TIMEOUT:-300}
CA=${ZDB_CA_FILE:-}
CERT=${ZDB_CERT_FILE:-}
KEY=${ZDB_KEY_FILE:-}
# Hash of "zabbix", the Admin password in a new Zabbix database (data.sql). A test checks it
# against the pinned server image.
DEFAULT_ADMIN_HASH='$2y$10$92nDno4n0Zm7Ej7Jfsz8WukBfgSS/U0QkIuu8WkJPihXBb2A1UrEK'

log() { printf 'zabbix-db: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# Value of a Secret key, or empty when the key is absent.
key() { if [ -f "$SRC/$1" ]; then cat "$SRC/$1"; fi; }

# Percent-decodes $2 into the variable named $1. Refuses encoded control characters (%00-%1F,
# %7F): they would be dropped or cut off silently. $3 names the part, for the error message
# (which never shows the value).
pct_decode() {
    case $2 in
        *%[01][0-9A-Fa-f]*|*%7[Ff]*) die "the $3 in the connection URI contains an encoded control character (%00-%1F, %7F)" ;;
    esac
    # The trailing "x" keeps trailing characters that $(...) would strip.
    _v=$(printf '%bx' "$(printf '%s' "$2" | sed -e 's/\\/\\\\/g' -e 's/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')")
    eval "$1=\${_v%x}"
}

# Single-quoted for the env file.
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# postgresql://[user[:password]@]host[:port][/dbname][?param=value&...]
# The user information ends at the last "@", so a password may contain / ? # @ unencoded; "@" in
# query parameters must be encoded (%40). Messages never show values from the URI, except the
# host, port, user and database name once they are known to be valid.
parse_uri() {
    rest=$1
    case $rest in
        postgresql://*) rest=${rest#postgresql://} ;;
        postgres://*) rest=${rest#postgres://} ;;
        *) die "the connection URI must start with postgresql:// or postgres://" ;;
    esac
    userinfo=
    case $rest in *@*) userinfo=${rest%@*}; rest=${rest##*@} ;; esac
    case $rest in *\#*) rest=${rest%%\#*} ;; esac
    query=
    case $rest in *\?*) query=${rest#*\?}; rest=${rest%%\?*} ;; esac
    path=
    case $rest in */*) path=${rest#*/}; rest=${rest%%/*} ;; esac
    case $userinfo in
        *:*) pct_decode user "${userinfo%%:*}" user; pct_decode pass "${userinfo#*:}" password ;;
        ?*) pct_decode user "$userinfo" user ;;
    esac
    case $rest in
        *,*) die "the connection URI lists several hosts: only one is supported" ;;
        \[*\]:*) host=${rest%%\]*}; host=${host#\[}; port=${rest##*\]:} ;;
        \[*\]) host=${rest#\[}; host=${host%\]} ;;
        *:*) host=${rest%%:*}; port=${rest#*:} ;;
        *) host=$rest ;;
    esac
    [ -z "$path" ] || pct_decode dbname "$path" "database name"
    set -f
    old_ifs=$IFS
    IFS='&'
    for kv in $query; do
        k=${kv%%=*}
        pct_decode v "${kv#*=}" "parameter value"
        case $k in
            sslmode) uri_sslmode=$v ;;
            user) user=$v ;;
            password) pass=$v ;;
            dbname) dbname=$v ;;
            host) host=$v ;;
            port) port=$v ;;
            '') ;;
            *)
                case $k in
                    *[!a-z_]*) log "ignoring an unknown URI parameter" ;;
                    *) log "ignoring URI parameter '$k' (use the chart's database.external.tls settings)" ;;
                esac ;;
        esac
    done
    IFS=$old_ifs
    set +f
    case $host in *[!A-Za-z0-9.:_-]*) die "the host in the connection URI is not a valid host name or address" ;; esac
}

prepare() {
    host=${ZDB_HOST:-} port=${ZDB_PORT:-} dbname=${ZDB_NAME:-} user=${ZDB_USER:-} pass= uri_sslmode=
    [ -d "$SRC" ] || die "no connection Secret mounted at $SRC"
    if [ "$FORMAT" = auto ]; then
        if [ -f "$SRC/password" ]; then FORMAT=fields
        elif [ -f "$SRC/$URI_KEY" ]; then FORMAT=uri
        else die "the database Secret has neither a 'password' key nor a '$URI_KEY' key"
        fi
    fi
    case $FORMAT in
        fields)
            [ -f "$SRC/password" ] || die "the database Secret has no 'password' key"
            pass=$(key password)
            [ -z "$(key host)" ] || host=$(key host)
            [ -z "$(key port)" ] || port=$(key port)
            [ -z "$(key dbname)" ] || dbname=$(key dbname)
            [ -z "$(key user)" ] || user=$(key user)
            [ -z "$(key username)" ] || [ -n "$(key user)" ] || user=$(key username)
            ;;
        uri)
            [ -f "$SRC/$URI_KEY" ] || die "the database Secret has no '$URI_KEY' key"
            parse_uri "$(key "$URI_KEY")"
            ;;
        *) die "unknown format '$FORMAT' (auto, uri or fields)" ;;
    esac
    port=${port:-5432}
    [ -n "$host" ] || die "no database host (Unix sockets are not supported)"
    case $host in *[!A-Za-z0-9.:_-]*) die "the database host is not a valid host name or address" ;; esac
    case $port in ''|*[!0-9]*) die "the database port is not a number" ;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "the database port is out of range"
    [ -n "$user" ] || die "no database user"
    [ -n "$dbname" ] || die "no database name"
    # Control characters would be cut off or change meaning in the files written below.
    for part in user dbname pass; do
        eval "val=\$$part"
        if [ "$(printf '%s' "$val" | tr -d '\001-\037\177' | wc -c)" -ne "$(printf '%s' "$val" | wc -c)" ]; then
            case $part in pass) part=password ;; dbname) part="database name" ;; esac
            die "the database $part contains a control character (line break, tab, ...)"
        fi
    done
    [ -n "$pass" ] || log "WARNING: empty database password"

    sslmode=${ZDB_SSLMODE:-$uri_sslmode}
    case $sslmode in
        ''|disable|allow|prefer|require) ;;
        verify-ca|verify-full)
            [ -n "$CA" ] || die "sslmode $sslmode needs the server's CA certificate (database.external.tls.caSecret)" ;;
        *) die "unknown sslmode (disable, allow, prefer, require, verify-ca or verify-full)" ;;
    esac
    for f in "$CA" "$CERT" "$KEY"; do
        [ -z "$f" ] || [ -r "$f" ] || die "TLS file $f is missing or unreadable"
    done

    mkdir -p "$OUT"
    printf '%s' "$user" > "$OUT/user"
    printf '%s' "$pass" > "$OUT/password"
    esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/:/\\:/g'; }
    printf '*:*:*:%s:%s\n' "$(esc "$user")" "$(esc "$pass")" > "$OUT/pgpass"

    case $sslmode in
        require) tls=required ;;
        verify-ca) tls=verify_ca ;;
        verify-full) tls=verify_full ;;
        *) tls= ;;
    esac
    {
        echo "# Written by zabbix-db (init container). Secrets are in the files next to this one."
        echo "export DB_SERVER_HOST=$(q "$host") DB_SERVER_PORT=$(q "$port") POSTGRES_DB=$(q "$dbname") DB_SERVER_SCHEMA=$(q "$SCHEMA")"
        echo "export POSTGRES_USER_FILE=$(q "$OUT/user") POSTGRES_PASSWORD_FILE=$(q "$OUT/password")"
        echo "unset POSTGRES_USER POSTGRES_PASSWORD DB_SERVER_USER DB_SERVER_PASS ZBX_DB_PASSWORD"
        if [ -n "$tls" ]; then
            # Server: DBTLSConnect and files. Frontend: encryption on, host check for verify-full,
            # CA (verify-ca/verify-full only: with a CA the frontend always verifies it).
            echo "export ZBX_DBTLSCONNECT=$tls ZBX_DB_ENCRYPTION=true"
            if [ "$sslmode" = verify-full ]; then echo "export ZBX_DB_VERIFY_HOST=true"; else echo "export ZBX_DB_VERIFY_HOST=false"; fi
            if [ -n "$CA" ] && [ "$sslmode" != require ]; then
                echo "export ZBX_DBTLSCAFILE=$(q "$CA") ZBX_DB_CA_FILE=$(q "$CA")"
                # The server refuses DBTLSCertFile/KeyFile without DBTLSCAFile (and the frontend
                # ignores its cert settings without a CA): without a CA, the client certificate
                # reaches libpq through PGSSLCERT/PGSSLKEY below.
                if [ -n "$CERT" ] && [ -n "$KEY" ]; then
                    echo "export ZBX_DBTLSCERTFILE=$(q "$CERT") ZBX_DBTLSKEYFILE=$(q "$KEY") ZBX_DB_CERT_FILE=$(q "$CERT") ZBX_DB_KEY_FILE=$(q "$KEY")"
                fi
            fi
        else
            echo "export ZBX_DB_ENCRYPTION=false"
        fi
        # libpq settings. The frontend (php-fpm keeps the environment) only passes its own TLS
        # options when ZBX_DB_ENCRYPTION is on and a CA is set, so without these it would ignore
        # sslmode=require and the client certificate. The server's libpq reads them too.
        echo "unset PGSSLMODE PGSSLROOTCERT PGSSLCERT PGSSLKEY"
        [ -z "$sslmode" ] || echo "export PGSSLMODE=$(q "$sslmode")"
        [ -z "$CA" ] || [ "$sslmode" = require ] || echo "export PGSSLROOTCERT=$(q "$CA")"
        if [ -n "$CERT" ] && [ -n "$KEY" ]; then echo "export PGSSLCERT=$(q "$CERT") PGSSLKEY=$(q "$KEY")"; fi
    } > "$OUT/env.tmp"
    mv "$OUT/env.tmp" "$OUT/env"

    export PGHOST="$host" PGPORT="$port" PGDATABASE="$dbname" PGUSER="$user" PGPASSFILE="$OUT/pgpass"
    export PGAPPNAME=zabbix-db-init PGCONNECT_TIMEOUT=5
    unset PGPASSWORD
    [ -z "$sslmode" ] || export PGSSLMODE="$sslmode"
    [ -z "$CA" ] || [ "$sslmode" = require ] || export PGSSLROOTCERT="$CA"
    if [ -n "$CERT" ] && [ -n "$KEY" ]; then export PGSSLCERT="$CERT" PGSSLKEY="$KEY"; fi
    log "connection: $user@$host:$port/$dbname (schema $SCHEMA, sslmode ${sslmode:-prefer})"
}

sql() { psql -X -w -q -A -t -v ON_ERROR_STOP=1 -v schema="$SCHEMA" "$@"; }

check() {
    start=$(date +%s)
    last=
    while :; do
        if out=$(echo 'SELECT 1' | sql 2>&1); then break; fi
        out=$(printf '%s' "$out" | tr '\n' ' ' | sed 's/  */ /g')
        # Fail fast on errors that waiting cannot fix: credentials, grants, names and TLS
        # configuration. Everything else (refused, timeouts, "SSL SYSCALL error", resets while
        # the server starts) is retried until the timeout.
        case $out in
            *"password authentication failed"*|*"no pg_hba.conf entry"*|*"no password supplied"*|\
            *"database \""*"\" does not exist"*|*"role \""*"\" does not exist"*|*"permission denied"*|\
            *"certificate verify failed"*|*"does not match host name"*|*"root certificate file"*|\
            *"certificate file"*"does not exist"*|*"private key file"*|*"server does not support SSL"*|\
            *"certificate authentication failed"*|*"connection requires a valid client certificate"*|\
            *"could not load private key"*|*"could not read certificate"*|*"could not load"*"certificate"*)
                die "cannot use database $dbname on $host:$port as $user: $out" ;;
        esac
        if [ $(( $(date +%s) - start )) -ge "$TIMEOUT" ]; then
            die "database $host:$port not reachable after ${TIMEOUT}s: $out"
        fi
        [ "$out" = "$last" ] || log "waiting for the database: $out"
        last=$out
        sleep 2
    done
    version=$(echo 'SHOW server_version' | sql)
    ssl=$(echo 'SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()' | sql)
    log "connected: PostgreSQL $version, TLS $( [ "$ssl" = t ] && echo on || echo off )"

    ZBX_DB_SCHEMA_EXISTS=false ZBX_DB_MANDATORY= ZBX_DB_OPTIONAL=
    exists=$(echo "SELECT to_regclass(format('%I.dbversion', :'schema')) IS NOT NULL" | sql)
    if [ "$exists" = t ]; then
        ZBX_DB_SCHEMA_EXISTS=true
        row=$(echo "SELECT mandatory || ' ' || optional FROM :\"schema\".dbversion LIMIT 1" | sql)
        ZBX_DB_MANDATORY=${row%% *}
        ZBX_DB_OPTIONAL=${row#* }
        log "Zabbix schema present: dbversion mandatory $ZBX_DB_MANDATORY, optional $ZBX_DB_OPTIONAL"
    else
        log "Zabbix schema not created yet: the server creates it on its first start"
    fi
    export ZBX_DB_SCHEMA="$SCHEMA" ZBX_DB_SCHEMA_EXISTS ZBX_DB_MANDATORY ZBX_DB_OPTIONAL
}

# Web pod: logs whether Admin still has the default password (and records it in admin-state,
# for debugging). The admin-password container reads the state from the database itself.
admin_state() {
    state=noschema
    if [ "$ZBX_DB_SCHEMA_EXISTS" = true ]; then
        hash=$(echo "SELECT passwd FROM :\"schema\".users WHERE username = 'Admin'" | sql)
        if [ -z "$hash" ]; then state=absent
        elif [ "$hash" = "$DEFAULT_ADMIN_HASH" ]; then state=default
        else state=custom
        fi
    fi
    printf '%s\n' "$state" > "$OUT/admin-state"
    log "Admin password: $state"
}

migrate() {
    export ZBX_TARGET_VERSION="${ZBX_TARGET_VERSION:-}"
    n=0
    for f in /opt/zabbix-chart/hook-*.sh /opt/zabbix-hooks/*.sh; do
        [ -f "$f" ] || continue
        n=$((n + 1))
        log "running upgrade hook ${f##*/}"
        sh "$f" || die "upgrade hook ${f##*/} failed (exit $?)"
    done
    [ "$n" -gt 0 ] || log "no upgrade hooks to run"
}

prepare
if [ "${ZDB_CHECK:-true}" = true ]; then
    check
    [ "${ZDB_ADMIN_STATE:-false}" != true ] || admin_state
    [ "${ZDB_MIGRATE:-false}" != true ] || migrate
else
    log "database check disabled (dbInit.enabled=false)"
    [ "${ZDB_ADMIN_STATE:-false}" != true ] || printf 'unknown\n' > "$OUT/admin-state"
fi
log "done"
