#!/bin/sh
# node-agent-setup: configures the in-cluster Zabbix for the node agents (nodeAgent), over the
# frontend's JSON-RPC API. Runs as a Helm post-install/post-upgrade Job from the pinned curl
# image. Idempotent: every run brings Zabbix to the same state, without duplicates:
#   - the host group ZBX_GROUP (created if missing);
#   - the templates ZBX_TEMPLATES, looked up by name (fails, naming them, if one is missing);
#   - the autoregistration action ZBX_ACTION_NAME (created, or updated in place): hosts whose
#     metadata contains ZBX_METADATA are added, put into the group and linked to the templates;
#   - with ZBX_PSK=true the global autoregistration PSK (identity and key from the PSK Secret),
#     with PSK added to the accepted connections; with ZBX_PSK=false unencrypted autoregistration
#     is allowed (what the agents then use).
#
# Order: wait until the API answers through the web Service. The Service only routes to ready
# web pods, and a web pod is ready only once the Admin password from the Secret is set (see
# admin-password.sh), so the login below doesn't count failed logins against Admin while the
# frontend still starts. Then authenticate: with ZBX_API_TOKEN_FILE (an API token,
# nodeAgent.autoregistration.apiTokenSecret) every request carries that token, with no login or
# logout; otherwise sign in once as Admin with the password file (the admin Secret, which must
# hold Admin's current password). A refused login fails the run (the Job's backoffLimit retries
# a few times, below Zabbix's limit of failed logins within one run; Zabbix keeps counting
# across runs until a login succeeds).
#
# Secrets: the password, the API token and the PSK are read from files and sent in request
# bodies and headers from files on the in-memory /tmp: never in arguments, the environment or
# the log. JSON values from the chart (names, metadata) come JSON-encoded from Helm (toJson).
set -u
umask 077

API=${ZBX_API_URL:?ZBX_API_URL is not set}
WORK=${ZBX_WORK_DIR:-/tmp}
PW_FILE=${ZBX_ADMIN_PASSWORD_FILE:-/run/secrets/zabbix-admin/password}
TOKEN_FILE=${ZBX_API_TOKEN_FILE:-}
PSK_DIR=${ZBX_PSK_DIR:-/run/secrets/zabbix-node-agent}
TIMEOUT=${ZBX_SETUP_TIMEOUT:-600}
GROUP=${ZBX_GROUP:?}            # JSON string
METADATA=${ZBX_METADATA:?}      # JSON string
ACTION_NAME=${ZBX_ACTION_NAME:?}  # JSON string
TEMPLATES=${ZBX_TEMPLATES:-}    # JSON strings, one per line
PSK=${ZBX_PSK:-false}

log() { printf 'node-agent-setup: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
# Last "<name>":"<value>" in a reply (the API's replies are compact JSON).
field() { sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p" "$WORK/reply"; }
count() { grep -o "\"$1\":\"[^\"]*\"" "$WORK/reply" | wc -l; }
api_error() {
    m=$(sed -n 's/.*"data":"\([^"]*\)".*/\1/p' "$WORK/reply")
    printf '%s' "${m:-$(head -c 300 "$WORK/reply")}"
}

# curl's own error message of the last request (transport errors: DNS, connection, timeout).
curl_error() { tr '\n' ' ' < "$WORK/curl.err" 2>/dev/null | head -c 300; }

TOKEN_SET=
SESSION=
# rpc <method> <params JSON>: POSTs the request (with the auth header once set), the reply in
# $WORK/reply. Returns 2 on transport errors (curl_error says why), 1 on API errors.
rpc() {
    printf '{"jsonrpc":"2.0","method":"%s","params":%s,"id":1}' "$1" "$2" > "$WORK/req"
    if [ -n "$TOKEN_SET" ]; then
        set -- -H "@$WORK/auth"
    else
        set --
    fi
    : > "$WORK/reply"
    curl -sS --max-time 30 -o "$WORK/reply" -H 'Content-Type: application/json-rpc' "$@" \
        --data-binary "@$WORK/req" "$API" 2>"$WORK/curl.err" || { rm -f "$WORK/req"; return 2; }
    rm -f "$WORK/req"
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

# Logs out a session from user.login (an API token has no session to end).
logout() {
    [ -n "$SESSION" ] || return 0
    rpc user.logout '[]' || log "WARNING: could not log out the API session ($(api_error)$(curl_error))"
    SESSION= TOKEN_SET=
    rm -f "$WORK/auth"
}
# Every file that may hold a secret (password, token, PSK) goes, however the script ends.
trap 'logout; rm -f "$WORK/auth" "$WORK/req" "$WORK/reply" "$WORK/params"' EXIT
trap 'exit 1' TERM INT

# --- 1. Wait for the API (through the Service: only ready web pods) ---
deadline=$(( $(date +%s) + TIMEOUT ))
said=
while :; do
    if rpc apiinfo.version '[]'; then
        log "Zabbix API $(sed -n 's/.*"result":"\([^"]*\)".*/\1/p' "$WORK/reply") at $API"
        break
    fi
    [ "$(date +%s)" -lt "$deadline" ] || die "the API at $API did not answer within ${TIMEOUT}s ($(curl_error)$(api_error))"
    [ -n "$said" ] || { log "waiting for the API at $API (the web pods become ready once the schema exists and the Admin password is set)"; said=1; }
    sleep 5
done

# --- 2. Authenticate: API token, or sign in as Admin (once) ---
if [ -n "$TOKEN_FILE" ]; then
    [ -r "$TOKEN_FILE" ] || die "no API token file at $TOKEN_FILE"
    token=$(cat "$TOKEN_FILE")
    case $token in ''|*[![:graph:]]*) die "the API token (nodeAgent.autoregistration.apiTokenSecret) must be printable ASCII without spaces, not empty" ;; esac
    printf 'Authorization: Bearer %s\n' "$token" > "$WORK/auth"
    unset token
    TOKEN_SET=1
    # A first call that needs authentication: tells a refused token from a network error.
    rpc hostgroup.get '{"output":["groupid"],"limit":1}'
    case $? in
        0) ;;
        2) die "no reply from $API: $(curl_error)" ;;
        *) die "the API refused the API token ($(api_error)). nodeAgent.autoregistration.apiTokenSecret must hold an enabled, unexpired API token of a Super admin user." ;;
    esac
    log "using the API token from the Secret"
else
    [ -r "$PW_FILE" ] || die "no Admin password file at $PW_FILE"
    pw=$(cat "$PW_FILE")
    case $pw in *[![:print:]]*) die "the Admin password must be printable ASCII (no line breaks)" ;; esac
    printf '{"jsonrpc":"2.0","method":"user.login","params":{"username":"Admin","password":"%s"},"id":1}' \
        "$(json_escape "$pw")" > "$WORK/req"
    unset pw
    : > "$WORK/reply"
    curl -sS --max-time 30 -o "$WORK/reply" -H 'Content-Type: application/json-rpc' \
        --data-binary "@$WORK/req" "$API" 2>"$WORK/curl.err"
    rc=$?
    rm -f "$WORK/req"
    # A network error is not a refused password (and counts no failed login).
    [ "$rc" -eq 0 ] || die "user.login failed: no reply from $API: $(curl_error)"
    token=$(sed -n 's/.*"result":"\([0-9a-f]*\)".*/\1/p' "$WORK/reply")
    [ -n "$token" ] || die "the API refused the Admin login ($(api_error)). The admin Secret must hold Admin's current password: changed in the UI? Put the new password in the Secret, or use an API token (nodeAgent.autoregistration.apiTokenSecret)."
    printf 'Authorization: Bearer %s\n' "$token" > "$WORK/auth"
    unset token
    : > "$WORK/reply"
    TOKEN_SET=1 SESSION=1
    log "signed in as Admin"
fi

# --- 3. Host group ---
call hostgroup.get "{\"output\":[\"groupid\"],\"filter\":{\"name\":[$GROUP]}}"
groupid=$(field groupid)
if [ -z "$groupid" ]; then
    call hostgroup.create "{\"name\":$GROUP}"
    groupid=$(sed -n 's/.*"groupids":\["\([0-9]*\)".*/\1/p' "$WORK/reply")
    [ -n "$groupid" ] || die "hostgroup.create returned no id"
    log "created host group $GROUP ($groupid)"
else
    log "host group $GROUP exists ($groupid)"
fi

# --- 4. Templates, by technical or visible name ---
optemplate=
missing=
printf '%s\n' "$TEMPLATES" > "$WORK/templates"
while IFS= read -r t; do
    [ -n "$t" ] || continue
    id=
    for by in host name; do
        call template.get "{\"output\":[\"templateid\"],\"filter\":{\"$by\":[$t]}}"
        n=$(count templateid)
        if [ "$n" -eq 1 ]; then id=$(field templateid); break; fi
        [ "$n" -eq 0 ] || die "template name $t matches $n templates"
    done
    if [ -z "$id" ]; then missing="$missing $t"; continue; fi
    optemplate="$optemplate${optemplate:+,}{\"templateid\":\"$id\"}"
done < "$WORK/templates"
rm -f "$WORK/templates"
[ -z "$missing" ] || die "template(s) not found:$missing (nodeAgent.templates: import them, or fix the names)"

# --- 5. Autoregistration action (eventsource 2) ---
# Condition: host metadata (conditiontype 24) contains (operator 2) the metadata.
# Operations: add host (2), add to host group (4), link templates (6).
filter="{\"evaltype\":0,\"conditions\":[{\"conditiontype\":24,\"operator\":2,\"value\":$METADATA}]}"
ops="{\"operationtype\":2},{\"operationtype\":4,\"opgroup\":[{\"groupid\":\"$groupid\"}]}"
[ -z "$optemplate" ] || ops="$ops,{\"operationtype\":6,\"optemplate\":[$optemplate]}"
call action.get "{\"output\":[\"actionid\",\"eventsource\",\"status\"],\"filter\":{\"name\":[$ACTION_NAME]}}"
actionid=$(field actionid)
if [ -z "$actionid" ]; then
    call action.create "{\"name\":$ACTION_NAME,\"eventsource\":2,\"status\":0,\"filter\":$filter,\"operations\":[$ops]}"
    log "created autoregistration action $ACTION_NAME ($(sed -n 's/.*"actionids":\["\([0-9]*\)".*/\1/p' "$WORK/reply"))"
else
    [ "$(field eventsource)" = 2 ] || die "an action named $ACTION_NAME exists, but is not an autoregistration action: rename or delete it"
    disabled=$(field status)
    # The action belongs to the chart: its condition and operations are set back to the chart's
    # on every run (UI changes to them are lost; README). Only its status is left alone.
    call action.update "{\"actionid\":\"$actionid\",\"filter\":$filter,\"operations\":[$ops]}"
    log "updated autoregistration action $ACTION_NAME ($actionid)"
    [ "$disabled" != 1 ] || log "NOTE: the action is disabled in Zabbix (left as it is): new nodes are not added until it is enabled"
fi

# --- 6. Autoregistration encryption (global setting) ---
# tls_accept is a bit mask: 1 = unencrypted, 2 = PSK. The bit the agents need is added, the
# others are kept (other agents may rely on them).
call autoregistration.get '{"output":"extend"}'
accept=$(field tls_accept)
case $accept in ''|*[!0-9]*) die "unexpected autoregistration.get reply: $(head -c 200 "$WORK/reply")" ;; esac
if [ "$PSK" = true ]; then
    [ -r "$PSK_DIR/identity" ] && [ -r "$PSK_DIR/psk" ] || die "no PSK files in $PSK_DIR"
    identity=$(cat "$PSK_DIR/identity")
    case $identity in ''|*[![:print:]]*) die "the PSK identity must be printable ASCII, not empty" ;; esac
    [ "${#identity}" -le 128 ] || die "the PSK identity must be at most 128 characters"
    key=$(cat "$PSK_DIR/psk")
    case $key in ''|*[!0-9a-fA-F]*) die "the PSK must be hex digits only" ;; esac
    [ "${#key}" -ge 32 ] && [ "${#key}" -le 512 ] && [ $(( ${#key} % 2 )) -eq 0 ] ||
        die "the PSK must be 32 to 512 hex digits (an even number)"
    printf '{"tls_accept":%d,"tls_psk_identity":"%s","tls_psk":"%s"}' $(( accept | 2 )) "$(json_escape "$identity")" "$key" > "$WORK/params"
    unset key
    call autoregistration.update "$(cat "$WORK/params")"
    rm -f "$WORK/params"
    log "autoregistration accepts PSK (identity and key from the Secret; tls_accept $accept -> $(( accept | 2 )))"
else
    if [ $(( accept & 1 )) -eq 0 ]; then
        call autoregistration.update "{\"tls_accept\":$(( accept | 1 ))}"
        log "autoregistration now also accepts unencrypted connections (nodeAgent.psk.enabled=false)"
    else
        log "autoregistration accepts unencrypted connections"
    fi
fi

log "done: nodes with host metadata containing $METADATA register into $GROUP"
