# zabbix-api.sh: the Zabbix JSON-RPC API client shared by the chart's API scripts (the node
# agents' setup Job, the proxy register Job, the template import Job and the template-sync
# sidecar). Sourced, not run: busybox sh and curl, no other tools.
#
# The script that sources it sets, before it calls anything here:
#   LOG_NAME  prefix of every log line ("<LOG_NAME>: ...", on stderr)
#   API       the API's URL (.../api_jsonrpc.php)
#   WORK      a private directory for the request and reply files (the in-memory /tmp)
#   CA_FILE   CA certificate(s) to verify an https:// API with (curl --cacert), or empty
#   TIMEOUT   seconds api_wait waits for the API
#
# Secrets (the Admin password, API tokens, PSKs) are read from files and only ever written to
# files in $WORK, which api_cleanup removes: never in arguments, the environment or the log.
# Requests carry the Authorization header from the file $WORK/auth (curl -H @file).

log() { printf '%s: %s\n' "$LOG_NAME" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
# Last "<name>":"<value>" in a reply (the API's replies are compact JSON).
field() { sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p" "$WORK/reply"; }
count() { grep -o "\"$1\":\"[^\"]*\"" "$WORK/reply" | wc -l; }
first_id() { sed -n "s/.*\"$1\":\\[\"\\([0-9]*\\)\".*/\\1/p" "$WORK/reply"; }
# The API's error message ("data") of the last reply, JSON escapes of quotes, slashes and
# backslashes undone; else the reply's start.
api_error() {
    m=$(sed -n 's/.*"data":"\(\([^"\\]\|\\.\)*\)".*/\1/p' "$WORK/reply" | sed -e 's/\\"/"/g' -e 's/\\\//\//g' -e 's/\\\\/\\/g')
    printf '%s' "${m:-$(head -c 300 "$WORK/reply")}"
}
# curl's own error message of the last request (transport errors: DNS, connection, timeout).
curl_error() { tr '\n' ' ' < "$WORK/curl.err" 2>/dev/null | head -c 300; }

TOKEN_SET=
SESSION=
CURL_PID=
# rpc <method> <params JSON>: POSTs the request (with the auth header once set), the reply in
# $WORK/reply. Returns 2 on transport errors (curl_error says why), 1 on API errors.
rpc() {
    printf '{"jsonrpc":"2.0","method":"%s","params":%s,"id":1}' "$1" "$2" > "$WORK/req"
    rpc_send
}
# rpc_send [curl max time]: POSTs the request already in $WORK/req, as rpc does (for requests
# too large for an argument, e.g. a template's source). The default limit is 30 s. curl runs in
# the background and is waited for, so a trapped TERM is handled at once (api_cleanup stops it).
rpc_send() {
    if [ -n "$TOKEN_SET" ]; then
        set -- "${1:-30}" -H "@$WORK/auth"
    else
        set -- "${1:-30}"
    fi
    max=$1; shift
    [ -z "$CA_FILE" ] || set -- "$@" --cacert "$CA_FILE"
    : > "$WORK/reply"
    curl -sS --max-time "$max" -o "$WORK/reply" -H 'Content-Type: application/json-rpc' "$@" \
        --data-binary "@$WORK/req" "$API" 2>"$WORK/curl.err" &
    CURL_PID=$!
    wait "$CURL_PID"
    _rc=$?
    CURL_PID=
    rm -f "$WORK/req"
    [ "$_rc" -eq 0 ] || return 2
    if grep -q '"result"' "$WORK/reply"; then return 0; fi
    return 1
}
call() {
    rpc "$1" "$2"
    case $? in
        0) ;;
        2) die "$1 failed: no reply from $API: $(curl_error)" ;;
        *) die "$1 failed: $(api_error)" ;;
    esac
}
# call_file <method> <params file>: like call, with the parameters (that hold a secret) in a
# file, which is removed afterwards. The reply never echoes the secret back.
call_file() {
    p=$(cat "$2"); rm -f "$2"
    call "$1" "$p"
    unset p
}

# Logs out a session from user.login (an API token has no session to end), waiting at most 5 s
# for the reply (it also runs when the container is stopped).
api_logout() {
    [ -n "$SESSION" ] || return 0
    printf '{"jsonrpc":"2.0","method":"user.logout","params":[],"id":1}' > "$WORK/req"
    rpc_send 5 || log "WARNING: could not log out the API session ($(api_error)$(curl_error))"
    SESSION= TOKEN_SET=
    rm -f "$WORK/auth"
}
# Every file that may hold a secret (password, token, PSK, a request) goes.
api_cleanup() {
    # A request still running (TERM while waiting for it) is stopped first.
    [ -z "$CURL_PID" ] || kill "$CURL_PID" 2>/dev/null
    CURL_PID=
    api_logout
    rm -f "$WORK/auth" "$WORK/req" "$WORK/reply" "$WORK/params"
}

api_check_ca() {
    [ -z "$CA_FILE" ] || [ -r "$CA_FILE" ] || die "no CA certificate file at $CA_FILE (nodeAgent.autoregistration.caSecret)"
}

# api_wait [what to say while waiting]: waits until the API answers apiinfo.version, at most
# $TIMEOUT seconds (from now: sets $deadline); fails after that.
api_wait() {
    deadline=$(( $(date +%s) + TIMEOUT ))
    said=
    while :; do
        if rpc apiinfo.version '[]'; then
            log "Zabbix API $(sed -n 's/.*"result":"\([^"]*\)".*/\1/p' "$WORK/reply") at $API"
            break
        fi
        [ "$(date +%s)" -lt "$deadline" ] || die "the API at $API did not answer within ${TIMEOUT}s ($(curl_error)$(api_error))"
        [ -n "$said" ] || { log "${1:-waiting for the API at $API}"; said=1; }
        sleep 5
    done
}

# api_token <token file> <method> <params JSON> <what the token must be>: authenticates every
# request from now on with the API token in the file. The call (one that needs authentication)
# tells a refused token from a network error.
api_token() {
    [ -r "$1" ] || die "no API token file at $1"
    token=$(cat "$1")
    case $token in ''|*[![:graph:]]*) die "the API token (nodeAgent.autoregistration.apiTokenSecret) must be printable ASCII without spaces, not empty" ;; esac
    printf 'Authorization: Bearer %s\n' "$token" > "$WORK/auth"
    unset token
    TOKEN_SET=1
    rpc "$2" "$3"
    case $? in
        0) ;;
        2) die "no reply from $API: $(curl_error)" ;;
        *) die "the API refused the API token ($(api_error)). $4" ;;
    esac
    log "using the API token from the Secret"
}

# api_login <password file>: signs in once as Admin; the session authenticates every request
# from now on (api_logout ends it). A refused login fails (each one counts against Admin's
# failed logins); a network error is not a refused login and counts none.
api_login() {
    [ -r "$1" ] || die "no Admin password file at $1"
    pw=$(cat "$1")
    case $pw in *[![:print:]]*) die "the Admin password must be printable ASCII (no line breaks)" ;; esac
    printf '{"jsonrpc":"2.0","method":"user.login","params":{"username":"Admin","password":"%s"},"id":1}' \
        "$(json_escape "$pw")" > "$WORK/req"
    unset pw
    # As every request (rpc_send: curl in the background, so a trapped TERM stops it at once),
    # without an Authorization header yet; the request file goes afterwards.
    TOKEN_SET=
    rpc_send 30
    [ "$?" -ne 2 ] || die "user.login failed: no reply from $API: $(curl_error)"
    token=$(sed -n 's/.*"result":"\([0-9a-f]*\)".*/\1/p' "$WORK/reply")
    # (login.refused: tells template-sync that the password, not the network, was the problem.)
    [ -n "$token" ] || { : > "$WORK/login.refused"; die "the API refused the Admin login ($(api_error)). The admin Secret must hold Admin's current password: changed in the UI? Put the new password in the Secret, or use an API token (nodeAgent.autoregistration.apiTokenSecret)."; }
    printf 'Authorization: Bearer %s\n' "$token" > "$WORK/auth"
    unset token
    : > "$WORK/reply"
    TOKEN_SET=1 SESSION=1
    log "signed in as Admin"
}

# template_id <JSON string>: the id of the template with that technical name, else that visible
# name, in $id (empty when there is none). Fails when a visible name matches several.
template_id() {
    id=
    for by in host name; do
        call template.get "{\"output\":[\"templateid\"],\"filter\":{\"$by\":[$1]}}"
        n=$(count templateid)
        if [ "$n" -eq 1 ]; then id=$(field templateid); return 0; fi
        [ "$n" -eq 0 ] || die "template name $1 matches $n templates"
    done
}

# --- Template import (configuration.import) ---

# The rules of every import: new and changed templates, items, triggers, graphs, discovery
# rules, web scenarios, value maps, dashboards and template links are created and updated;
# items, discovery rules, triggers and graphs that the file no longer has are deleted from the
# template (with their history on the hosts). Template links and templates themselves are never
# deleted, and template groups are only created.
IMPORT_RULES='{"template_groups":{"createMissing":true},"templates":{"createMissing":true,"updateExisting":true},"items":{"createMissing":true,"updateExisting":true,"deleteMissing":true},"discoveryRules":{"createMissing":true,"updateExisting":true,"deleteMissing":true},"triggers":{"createMissing":true,"updateExisting":true,"deleteMissing":true},"graphs":{"createMissing":true,"updateExisting":true,"deleteMissing":true},"httptests":{"createMissing":true,"updateExisting":true},"valueMaps":{"createMissing":true,"updateExisting":true},"templateDashboards":{"createMissing":true,"updateExisting":true},"templateLinkage":{"createMissing":true}}'

# import_format <file name>: the configuration.import format of a file, from its extension
# (yaml, xml or json), or nothing for other files.
import_format() {
    case $1 in
        *.yaml|*.yml) printf yaml ;;
        *.xml) printf xml ;;
        *.json) printf json ;;
    esac
}

# import_file <file> <format>: imports the file with configuration.import and IMPORT_RULES.
# Returns 0 when imported, 3 when Zabbix refused it because a template it links doesn't exist
# (yet), 1 on any other refusal and 2 on a transport error; the reason in $import_error.
import_file() {
    import_error=
    if LC_ALL=C grep -q "$(printf '[\001-\010\013\014\016-\037]')" "$1"; then
        import_error="the file has control characters (only tabs and line breaks are allowed)"
        return 1
    fi
    # The file as a JSON string: \ " tab and CR escaped (with sed: awk's gsub treats backslashes in
    # the replacement differently from one awk to the next), each line ending in \n.
    _tab=$(printf '\t'); _cr=$(printf '\r')
    { printf '{"jsonrpc":"2.0","method":"configuration.import","params":{"format":"%s","rules":%s,"source":"' "$2" "$IMPORT_RULES"
      sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/$_tab/\\\\t/g" -e "s/$_cr/\\\\r/g" "$1" | awk '{ printf "%s\\n", $0 }'
      printf '"},"id":1}'; } > "$WORK/req" || { import_error="could not write the request to $WORK (too large for it?)"; return 1; }
    rpc_send 300
    case $? in
        0) return 0 ;;
        2) import_error="no reply from $API: $(curl_error)"; return 2 ;;
    esac
    import_error=$(api_error)
    case $import_error in
        *'linked template'*'does not exist'*) return 3 ;;
    esac
    return 1
}
