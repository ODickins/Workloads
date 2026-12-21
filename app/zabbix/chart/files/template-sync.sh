#!/bin/sh
# template-sync: imports the Zabbix templates of a mounted folder (templates.folder) whenever the
# pod starts, and with ZBX_RESCAN_INTERVAL > 0 also when a file changes. Runs as the
# template-sync container next to the Zabbix server (full mode; it talks to the frontend's API
# through the web Service) or the proxy (remote mode, the central server's API), from the pinned
# curl image. It never stops on its own and never fails its pod: an error is logged (per file)
# and tried again later, so the main container's readiness and restarts don't depend on it.
#
# The folder: the files directly in ZBX_TEMPLATE_DIR (not in subfolders) named *.yaml, *.yml,
# *.xml or *.json (the format of configuration.import, from the extension). Other files and
# names starting with "." are skipped: a ConfigMap volume's "..data" and "..<timestamp>"
# entries, so each key is read once, through its own name. Files are imported in name order,
# in passes: one that links a template that doesn't exist yet (another file of the folder) is
# tried again after the others, until a pass imports nothing more; the rest are reported.
#
# Rounds: the first one imports every file. With ZBX_RESCAN_INTERVAL seconds > 0, the folder is
# read again that often, and only files whose content (SHA-256) changed since they were last
# imported, or that failed, are imported again; nothing changed = no API call at all. Files that
# failed are retried after a growing pause (from 30 s, doubling up to 10 minutes) whatever the
# interval, also with ZBX_RESCAN_INTERVAL 0 (which otherwise imports once per pod start). A
# deleted file changes nothing in Zabbix: templates are never deleted.
#
# Import rules as the template import Job (IMPORT_RULES in zabbix-api.sh). Authentication as the
# chart's Jobs: the API token (ZBX_API_TOKEN_FILE), or an Admin login with the admin Secret's
# password (ZBX_ADMIN_PASSWORD_FILE), once per round that has something to import, logged out
# afterwards. A refused Admin login is not tried again until the password file changes (the
# Secret was updated) or the pod restarts: each refused login counts against Admin, and Zabbix
# blocks Admin's logins after 5 in a row. Secrets are read from files and never logged.
set -u
umask 077

API=${ZBX_API_URL:?ZBX_API_URL is not set}
WORK=${ZBX_WORK_DIR:-/tmp}
PW_FILE=${ZBX_ADMIN_PASSWORD_FILE:-/run/secrets/zabbix-admin/password}
TOKEN_FILE=${ZBX_API_TOKEN_FILE:-}
DIR=${ZBX_TEMPLATE_DIR:-/var/lib/zabbix-templates}
RESCAN=${ZBX_RESCAN_INTERVAL:-0}
CA_FILE=${ZBX_API_CA_FILE:-}
# How long one round waits for the API before it gives up (and is tried again later).
TIMEOUT=${ZBX_SYNC_TIMEOUT:-600}
BACKOFF_MIN=${ZBX_SYNC_BACKOFF_MIN:-30}
BACKOFF_MAX=${ZBX_SYNC_BACKOFF_MAX:-600}

LOG_NAME=template-sync
# The API client shared by the chart's API scripts (files/zabbix-api.sh, in the same ConfigMap).
. "${ZBX_API_LIB:-$(dirname "$0")/zabbix-api.sh}"

case $BACKOFF_MIN in ''|*[!0-9]*|0) BACKOFF_MIN=30 ;; esac
case $BACKOFF_MAX in ''|*[!0-9]*|0) BACKOFF_MAX=600 ;; esac
case $RESCAN in
    ''|*[!0-9]*)
        log "ERROR: ZBX_RESCAN_INTERVAL must be a whole number of seconds, not \"$RESCAN\" (templates.folder.rescanInterval): importing only when the pod starts"
        RESCAN=0 ;;
esac

# Reads the folder: "<sha256> <file name>" of each file to import, in $WORK/scan; reports the
# skipped files when they change.
scan() {
    : > "$WORK/scan"
    skip=
    if [ ! -d "$DIR" ]; then
        [ "$skipped" = "<no folder>" ] || log "ERROR: the folder $DIR does not exist (templates.folder.volume, templates.folder.subPath): nothing to import"
        skipped="<no folder>"
        return
    fi
    for path in "$DIR"/*; do
        [ -e "$path" ] || continue
        name=${path##*/}
        if [ -d "$path" ]; then skip="$skip $name/"; continue; fi
        case $name in *[[:space:]]*) skip="$skip '$name'(space in the name)"; continue ;; esac
        if [ -z "$(import_format "$name")" ]; then skip="$skip $name"; continue; fi
        sum=$(sha256sum < "$path" 2>/dev/null | cut -d' ' -f1)
        if [ -z "$sum" ]; then skip="$skip $name(unreadable)"; continue; fi
        printf '%s %s\n' "$sum" "$name" >> "$WORK/scan"
    done
    if [ "$skip" != "$skipped" ]; then
        [ -z "$skip" ] || log "skipped (not *.yaml, *.yml, *.xml or *.json, or not readable):$skip"
        skipped=$skip
    fi
}

# One round: imports the files in $WORK/todo ("<sha256> <file name>"), in passes. Runs in a
# subshell (a failure there ends the round, not the container). Writes the files it imported
# to $WORK/imported, and "refused" to $WORK/round when the Admin login was refused.
round() {
    : > "$WORK/imported"
    rm -f "$WORK/login.refused"
    trap api_cleanup EXIT
    # Stopped (the container is): end the API session on the way out.
    trap 'exit 1' TERM
    api_wait "waiting for the API at $API"
    if [ -n "$TOKEN_FILE" ]; then
        api_token "$TOKEN_FILE" template.get '{"output":["templateid"],"limit":1}' \
            "nodeAgent.autoregistration.apiTokenSecret must hold an enabled, unexpired API token of a Super admin user."
    else
        api_login "$PW_FILE"
    fi
    pending=$(cut -d' ' -f2 "$WORK/todo")
    while [ -n "$pending" ]; do
        next=
        done_any=
        : > "$WORK/errors"
        set -f   # the names are split on blanks, never expanded as patterns
        for f in $pending; do
            set +f
            sum=$(awk -v f="$f" '$2 == f { print $1 }' "$WORK/todo")
            # The content may have changed since the scan: then it is imported again next time.
            import_file "$DIR/$f" "$(import_format "$f")"
            case $? in
                0) log "imported $f"; printf '%s %s\n' "$sum" "$f" >> "$WORK/imported"; done_any=1 ;;
                3) next="$next $f"; printf '%s: %s\n' "$f" "$import_error" >> "$WORK/errors" ;;
                2) log "ERROR: $f: $import_error (tried again later)"; exit 1 ;;
                *) log "ERROR: $f was not imported: $import_error (tried again when it changes, or later)" ;;
            esac
        done
        set +f
        [ -n "$next" ] || break
        if [ -z "$done_any" ]; then
            while IFS= read -r e; do log "ERROR: $e (tried again later)"; done < "$WORK/errors"
            break
        fi
        log "trying again after the templates imported in this pass:$next"
        pending=$next
    done
}

# minus <file> <other file>: the lines of the first file that are not in the other.
minus() { awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } !($0 in seen)' "$2" "$1"; }
# common <file> <other file>: the lines of the first file that are in the other too.
common() { awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } ($0 in seen)' "$2" "$1"; }

pw_stat() { stat -L -c '%i %Y %s' "$PW_FILE" 2>/dev/null; }

# The sync loop. It runs in a child process (started at the end): whatever ends it (an unexpected
# error), the script logs it and starts it again after a pause, so the container never exits
# on its own.
sync_loop() {
trap 'api_cleanup; rm -f "$WORK/todo" "$WORK/scan" "$WORK/state" "$WORK/failed" "$WORK/imported" "$WORK/errors"' EXIT
# Stopped: a running round is stopped too, and waited for, so it ends its API session.
round_pid=
trap '[ -z "$round_pid" ] || { kill "$round_pid" 2>/dev/null; wait "$round_pid"; }; exit 0' TERM INT

# $WORK/state: "<sha256> <file name>" of every file imported as it is now.
: > "$WORK/state"
refused=      # stat of the password file when Admin's login was refused
skipped=      # the names of skipped files, last reported
backoff=0     # the pause before failed files are tried again (0: none failed)
retry_at=0

while :; do
    scan
    # What changed (or failed) since it was last imported.
    minus "$WORK/scan" "$WORK/state" > "$WORK/todo"
    now=$(date +%s)
    ran=
    # None of the files that failed is still to do (deleted, or back to content imported
    # before): no retry is due any more.
    if [ "$backoff" -gt 0 ] && [ -z "$(common "$WORK/failed" "$WORK/todo")" ]; then
        backoff=0
        : > "$WORK/failed"
    fi
    if [ -s "$WORK/todo" ]; then
        if [ -n "$refused" ] && [ "$(pw_stat)" = "$refused" ]; then
            :   # wait for the Secret to change (said when it was refused)
        elif [ "$backoff" -gt 0 ] && [ "$now" -lt "$retry_at" ] && [ -z "$(minus "$WORK/todo" "$WORK/failed")" ]; then
            :   # only files that failed, and not yet time to try them again
        else
            refused=
            ran=1
            # In the background, so TERM reaches this loop (and the round) at once.
            ( round ) &
            round_pid=$!
            wait "$round_pid"
            round_pid=
            if [ -e "$WORK/login.refused" ]; then
                refused=$(pw_stat)
                log "the Admin login was refused: not trying again until the admin Secret changes (or the pod restarts), as each refused login counts towards Admin's lockout. Put Admin's current password in the Secret, or use an API token (nodeAgent.autoregistration.apiTokenSecret)."
            fi
            # Imported files are done; the others failed.
            cat "$WORK/imported" >> "$WORK/state" 2>/dev/null
            # Older entries of the files imported now go.
            awk '{ last[$2] = $0 } END { for (f in last) print last[f] }' "$WORK/state" > "$WORK/state.new" && mv "$WORK/state.new" "$WORK/state"
            minus "$WORK/todo" "$WORK/state" > "$WORK/failed"
            if [ -s "$WORK/failed" ]; then
                if [ "$backoff" -eq 0 ]; then backoff=$BACKOFF_MIN; else backoff=$(( backoff * 2 )); fi
                [ "$backoff" -le "$BACKOFF_MAX" ] || backoff=$BACKOFF_MAX
                retry_at=$(( $(date +%s) + backoff ))
                # (After a refused login: tried again when the Secret changes, said above.)
                [ -n "$refused" ] || log "$(wc -l < "$WORK/failed" | tr -d ' ') file(s) not imported: trying again in ${backoff}s$( [ "$RESCAN" -gt 0 ] && printf ', or when they change')"
            else
                backoff=0
                log "all templates in $DIR are imported"
            fi
        fi
    fi
    # The next round: after the rescan interval, or when failed files are due. With no rescan
    # interval and nothing left to import, the folder is not read again (until the pod restarts).
    # After a refused login only the password file (and, with the interval, the folder) is
    # checked, every BACKOFF_MIN seconds (or the interval, when shorter): no retry is due.
    if [ -n "$refused" ]; then
        wait_s=$BACKOFF_MIN
        if [ "$RESCAN" -gt 0 ] && [ "$RESCAN" -lt "$wait_s" ]; then wait_s=$RESCAN; fi
    elif [ "$RESCAN" -gt 0 ]; then
        wait_s=$RESCAN
        if [ "$backoff" -gt 0 ] && [ $(( retry_at - $(date +%s) )) -lt "$wait_s" ]; then wait_s=$(( retry_at - $(date +%s) )); fi
    elif [ "$backoff" -gt 0 ]; then
        wait_s=$(( retry_at - $(date +%s) ))
    else
        while :; do sleep 3600 & wait $!; done
    fi
    if [ "$wait_s" -lt 1 ]; then
        # Due now (the round was skipped just before retry_at): 1 s. Due already when this pass
        # started, yet no round ran: never a loop that reads the folder every second.
        if [ -z "$ran" ] && [ "$now" -ge "$retry_at" ]; then wait_s=$BACKOFF_MIN; else wait_s=1; fi
    fi
    # In the background, so TERM ends the container at once.
    sleep "$wait_s" & wait $!
done
}

log "importing the templates in $DIR$( [ "$RESCAN" -gt 0 ] && printf ', checking for changes every %ss' "$RESCAN")"
child=
# Stopped (TERM): the loop is stopped too, and given at most STOP_WAIT seconds to end a round's
# API session (user.logout waits at most 5 s), well within the pod's
# terminationGracePeriodSeconds (60 s by default).
STOP_WAIT=${ZBX_SYNC_STOP_WAIT:-10}
stop() {
    if [ -n "$child" ]; then
        kill "$child" 2>/dev/null
        ( sleep "$STOP_WAIT"; kill -KILL "$child" 2>/dev/null ) &
        timer=$!
        wait "$child"
        kill "$timer" 2>/dev/null
    fi
    exit 0
}
trap stop TERM INT
while :; do
    sync_loop &
    child=$!
    wait "$child"
    rc=$?
    child=
    log "ERROR: the sync loop ended unexpectedly (exit code $rc): starting it again in ${BACKOFF_MIN}s (every file is imported again)"
    sleep "$BACKOFF_MIN" & wait $!
done
