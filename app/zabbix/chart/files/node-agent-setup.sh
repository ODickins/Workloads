#!/bin/sh
# node-agent-setup: configures Zabbix for the node agents (nodeAgent), over the frontend's
# JSON-RPC API: the in-cluster Zabbix, or in remote mode the central server
# (nodeAgent.autoregistration.apiUrl, with an API token). Runs as a Helm
# post-install/post-upgrade Job from the pinned curl image. Idempotent: every run brings Zabbix
# to the same state, without duplicates:
#   - the host group ZBX_GROUP (created if missing);
#   - the templates ZBX_TEMPLATES, looked up by name (fails, naming them, if one is missing);
#   - the autoregistration action ZBX_ACTION_NAME (created, or updated in place): hosts whose
#     metadata contains ZBX_METADATA are added, put into the group and linked to the templates;
#     with ZBX_PROXY_NAME (remote mode) only hosts that register through that proxy (condition
#     "Proxy"; Zabbix creates them monitored by the proxy they came through), so one central
#     server keeps one action per cluster. The proxy must not be another cluster's: its record
#     ZBX_PROXY_RECORD (the global macro {$K8S.PROXY.CLUSTER:"<proxy name>"} that proxy.register
#     creates) must name this cluster, ZBX_CLUSTER_NAME (a proxy made by hand has no record:
#     then there is nothing to check);
#     with ZBX_METADATA_MATCH (a regular expression, set with clusterName in full mode) the
#     metadata must match it instead ("matches"), so this action doesn't also take the agents
#     of other clusters, whose metadata contains this one's;
#   - with ZBX_PSK=true the global autoregistration PSK (identity and key from the PSK Secret),
#     with PSK added to the accepted connections; with ZBX_PSK=false unencrypted autoregistration
#     is allowed (what the agents then use).
#
# The autoregistration PSK is one global setting, and Zabbix's API doesn't return it (neither the
# identity nor the key). So the script records the PSK it set in the global macro
# {$K8S.NODE.AUTOREG.PSK.IDENTITY}: the identity as its value, and the SHA-256 of the key
# (of its lowercase hex digits, as "sha256:<64 hex digits>") in its description, never the key
# itself. Another install (another cluster, or this server's own node agents) registers its
# agents with that PSK, and overwriting it would lock out their new nodes, so the script refuses
# to set a PSK that differs from the recorded one (another identity, or the same identity with
# another key), unless ZBX_PSK_ROTATE=true (nodeAgent.autoregistration.rotatePsk: replace it on
# purpose). It also refuses to replace a PSK that the server has but nothing recorded (set by
# hand, or by something else), unless ZBX_PSK_TAKEOVER=true
# (nodeAgent.autoregistration.takeOverPsk). Every install that sets the autoregistration PSK on
# one server must use the same identity and key (nodeAgent.psk.existingSecret).
#
# The macro is also the lock between concurrent runs (e.g. two clusters installed at once): a
# run that finds no macro creates it before it changes anything else, and Zabbix allows only
# one global macro of a name. A run whose create fails because another run created it first
# reads it again and goes on only if it records the same PSK. A run that is refused, or fails a
# check, changes nothing on the server: every check (the recorded PSK, the proxy and its owner,
# the templates, the action's owner) comes first, then the macro, then the host group, the action
# and the PSK. A failure after the first write (e.g. no reply from the API) may leave part of the
# changes: the next run completes them. Right before it sets the autoregistration settings, the
# run reads them and the marker again: the accepted connections are added to the current ones
# (not to those read at the start), and a marker changed meanwhile (another release rotated the
# PSK) fails the run instead of writing the old PSK back.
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
PROXY_NAME=${ZBX_PROXY_NAME:-}  # JSON string, or empty
PROXY_RECORD=${ZBX_PROXY_RECORD:-}  # JSON string (the proxy's record macro), or empty
CLUSTER=${ZBX_CLUSTER_NAME:-}       # with ZBX_PROXY_RECORD
PSK=${ZBX_PSK:-false}
MATCH=${ZBX_METADATA_MATCH:-}   # JSON string (a regular expression), or empty
TAKEOVER=${ZBX_PSK_TAKEOVER:-false}  # nodeAgent.autoregistration.takeOverPsk
ROTATE=${ZBX_PSK_ROTATE:-false}      # nodeAgent.autoregistration.rotatePsk
# CA certificate(s) to verify the API's TLS certificate with (nodeAgent.autoregistration.caSecret),
# instead of the image's CA bundle.
CA_FILE=${ZBX_API_CA_FILE:-}
# The global macro that records the autoregistration PSK (see above).
MARKER='{$K8S.NODE.AUTOREG.PSK.IDENTITY}'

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
    [ -z "$CA_FILE" ] || set -- "$@" --cacert "$CA_FILE"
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

[ -z "$CA_FILE" ] || [ -r "$CA_FILE" ] || die "no CA certificate file at $CA_FILE (nodeAgent.autoregistration.caSecret)"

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
    if [ -n "$CA_FILE" ]; then set -- --cacert "$CA_FILE"; else set --; fi
    curl -sS --max-time 30 -o "$WORK/reply" -H 'Content-Type: application/json-rpc' "$@" \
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

# --- 3. Checks, read only: nothing on the server changes until they all pass ---
# tls_accept is a bit mask: 1 = unencrypted, 2 = PSK.
call autoregistration.get '{"output":"extend"}'
accept=$(field tls_accept)
case $accept in ''|*[!0-9]*) die "unexpected autoregistration.get reply: $(head -c 200 "$WORK/reply")" ;; esac

# --- 3a. The autoregistration PSK against the one recorded in the marker macro ---
markerid=
rotate=
if [ "$PSK" = true ]; then
    [ -r "$PSK_DIR/identity" ] && [ -r "$PSK_DIR/psk" ] || die "no PSK files in $PSK_DIR"
    identity=$(cat "$PSK_DIR/identity")
    case $identity in ''|*[![:print:]]*) die "the PSK identity must be printable ASCII, not empty" ;; esac
    [ "${#identity}" -le 128 ] || die "the PSK identity must be at most 128 characters"
    key=$(cat "$PSK_DIR/psk")
    case $key in ''|*[!0-9a-fA-F]*) die "the PSK must be hex digits only" ;; esac
    [ "${#key}" -ge 32 ] && [ "${#key}" -le 512 ] && [ $(( ${#key} % 2 )) -eq 0 ] ||
        die "the PSK must be 32 to 512 hex digits (an even number)"
    # What the marker records of the key: its SHA-256, of the lowercase hex digits (printf is a
    # shell builtin: the key is in no process's arguments).
    keyhash=$(printf '%s' "$key" | tr 'A-F' 'a-f' | sha256sum | cut -d' ' -f1)
    unset key
    case $keyhash in *[!0-9a-f]*|'') die "could not hash the PSK (sha256sum)" ;; esac
    [ "${#keyhash}" -eq 64 ] || die "could not hash the PSK (sha256sum)"

    # marker_read: the marker's id ($markerid, empty when there is none), the identity it records
    # ($recorded, JSON escapes undone, for messages only) and the key's SHA-256 recorded in its
    # description ($recorded_hash, empty when there is none).
    marker_read() {
        call usermacro.get "{\"globalmacro\":true,\"output\":[\"globalmacroid\",\"value\",\"description\"],\"filter\":{\"macro\":[\"$MARKER\"]}}"
        markerid=$(field globalmacroid)
        recorded=$(sed -n 's/.*"value":"\(\([^"\\]\|\\.\)*\)".*/\1/p' "$WORK/reply" | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g')
        recorded_hash=$(grep -o 'sha256:[0-9a-f]\{64\}' "$WORK/reply" | tail -n 1 | cut -d: -f2)
    }
    # marker_compare: sets $differs to what differs between the marker (just read) and this
    # release's PSK: "identity", "nokey" (no key hash recorded), "key", or empty. The identity is
    # compared by the API itself (an exact filter on the value), not by parsing its reply.
    marker_compare() {
        call usermacro.get "{\"globalmacro\":true,\"output\":[\"globalmacroid\"],\"filter\":{\"macro\":[\"$MARKER\"],\"value\":[\"$(json_escape "$identity")\"]}}"
        if [ -z "$(field globalmacroid)" ]; then differs=identity
        elif [ -z "$recorded_hash" ]; then differs=nokey
        elif [ "$recorded_hash" != "$keyhash" ]; then differs=key
        else differs=
        fi
    }
    # refuse <what differs>: fails the run, saying why and what to do.
    refuse() {
        case $1 in
            identity) die "the global autoregistration PSK on the server at $API was set with the identity \"$recorded\" (recorded in the global macro $MARKER), and this release's PSK has the identity \"$identity\". Zabbix has one autoregistration PSK for every agent that registers there: replacing it would lock out the new nodes of whatever registers with \"$recorded\" (another cluster, or this server's own node agents). Nothing was changed. Use one shared nodeAgent.psk.existingSecret (the same identity and key) in every release that registers node agents on this server (README, Node agents in a remote cluster). If nothing uses \"$recorded\" any more, delete the global macro $MARKER (Administration > Macros) and run again (helm upgrade); to replace that PSK on purpose, set nodeAgent.autoregistration.rotatePsk=true for one upgrade (README, PSK)." ;;
            nokey) die "the global macro $MARKER on the server at $API records the autoregistration PSK identity \"$recorded\" but not its key (no sha256:<64 hex digits> in its description), so this release can't tell whether its key is the one set there. Nothing was changed. If this release's Secret holds that PSK, add the key's SHA-256 to the macro's description (README, PSK); to replace the PSK on purpose, set nodeAgent.autoregistration.rotatePsk=true for one upgrade." ;;
            key) die "the global autoregistration PSK on the server at $API has the identity \"$identity\", like this release's, but another key (the SHA-256 recorded in the global macro $MARKER differs). Zabbix has one autoregistration PSK for every agent that registers there: replacing the key would lock out the new nodes of whatever registers with the recorded one (another cluster, or this server's own node agents). Nothing was changed. Use one shared nodeAgent.psk.existingSecret (the same identity and key) in every release that registers node agents on this server; to change the key on purpose, set nodeAgent.autoregistration.rotatePsk=true for one upgrade (README, PSK)." ;;
        esac
    }

    marker_read
    if [ -n "$markerid" ]; then
        marker_compare
        if [ -z "$differs" ]; then
            log "the autoregistration PSK (identity and key) matches the one recorded in $MARKER"
        elif [ "$ROTATE" = true ]; then
            rotate=1
            log "NOTE: nodeAgent.autoregistration.rotatePsk: the PSK recorded in $MARKER (identity \"$recorded\") is replaced with this release's (identity \"$identity\"): agents that still use the old one can no longer register new nodes"
        else
            refuse "$differs"
        fi
    elif [ $(( accept & 2 )) -ne 0 ]; then
        [ "$TAKEOVER" = true ] ||
            die "the server at $API already has an autoregistration PSK (Administration > General > Autoregistration), but no global macro $MARKER records which: it was set by hand or by something else, and replacing it would lock out the new nodes of the agents that use it. Nothing was changed. If it is the PSK of this release's Secret, or nothing uses it any more, set nodeAgent.autoregistration.takeOverPsk=true (or create the macro by hand with this release's identity and its key's SHA-256: README, PSK) and run again (helm upgrade)."
        log "NOTE: nodeAgent.autoregistration.takeOverPsk: the autoregistration PSK set before, not by this chart (no $MARKER), is replaced with this release's"
    fi
fi

# --- 3b. The proxy the agents register through (remote mode) ---
proxyid=
if [ -n "$PROXY_NAME" ]; then
    call proxy.get "{\"output\":[\"proxyid\",\"operating_mode\"],\"filter\":{\"name\":[$PROXY_NAME]}}"
    proxyid=$(field proxyid)
    [ -n "$proxyid" ] || die "proxy $PROXY_NAME not found on the server at $API: create it (Administration > Proxies, the name of proxy.hostname) or enable proxy.register, then upgrade again"
    log "proxy $PROXY_NAME exists ($proxyid)"
    if [ -n "$PROXY_RECORD" ]; then
        record_name=$(printf '%s' "$PROXY_RECORD" | sed -e 's/^"//' -e 's/"$//' -e 's/\\"/"/g')
        call usermacro.get "{\"globalmacro\":true,\"output\":[\"globalmacroid\",\"value\"],\"filter\":{\"macro\":[$PROXY_RECORD]}}"
        if [ -n "$(field globalmacroid)" ]; then
            owner=$(field value)
            [ "$owner" = "$CLUSTER" ] ||
                die "the proxy $PROXY_NAME on the server at $API is registered by cluster \"$owner\" (global macro $record_name), not by this cluster (\"$CLUSTER\"): its node agents' action would take over that cluster's node agents. Proxy names must be unique per central server: give this cluster's proxy another proxy.hostname. If cluster \"$owner\" no longer uses that proxy, delete the macro (Administration > Macros) and run again; if this is that cluster under a new clusterName, set the macro's value to \"$CLUSTER\". Nothing was changed."
        else
            log "no record of which cluster registered proxy $PROXY_NAME ($record_name: made by hand?): nothing to check"
        fi
    fi
fi

# --- 3c. Host group (created below, when missing) ---
call hostgroup.get "{\"output\":[\"groupid\"],\"filter\":{\"name\":[$GROUP]}}"
groupid=$(field groupid)

# --- 3d. Templates, by technical or visible name ---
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

# --- 3e. The action, if it exists: an autoregistration action, and this release's ---
call action.get "{\"output\":[\"actionid\",\"eventsource\",\"status\"],\"filter\":{\"name\":[$ACTION_NAME]}}"
actionid=$(field actionid)
if [ -n "$actionid" ]; then
    [ "$(field eventsource)" = 2 ] || die "an action named $ACTION_NAME exists, but is not an autoregistration action: rename or delete it"
    disabled=$(field status)
    # Its "Proxy" conditions (conditiontype 20; value = proxyid) must be this release's: none
    # with the in-cluster server, exactly this cluster's proxy in remote mode. Anything else is
    # another cluster's action of the same name (clusterName used twice on one central server,
    # or a central release named like a remote cluster): updating it would take over that
    # cluster's node agents.
    call action.get "{\"output\":[\"actionid\"],\"actionids\":[\"$actionid\"],\"selectFilter\":\"extend\"}"
    proxies=$(tr '{' '\n' < "$WORK/reply" | grep '"conditiontype":"20"' | sed -n 's/.*"value":"\([^"]*\)".*/\1/p' | sort -u | tr '\n' ' ')
    proxies=${proxies% }
    if [ "$proxies" != "$proxyid" ]; then
        if [ -n "$proxyid" ]; then
            if [ -n "$proxies" ]; then names="another proxy (id $proxies)"; else names="no proxy"; fi
            die "the autoregistration action $ACTION_NAME on the server at $API is not this cluster's: its condition \"Proxy\" names $names, not $PROXY_NAME ($proxyid). Updating it would take over another cluster's node agents. clusterName must be unique per central server: give this cluster another clusterName (or delete that action if nothing uses it). If you renamed proxy.hostname, rename the proxy on the central server first (Administration > Proxies; the id stays, and so does the action's condition) and its record macro {\$K8S.PROXY.CLUSTER:\"<old name>\"} with it (Administration > Macros), then run again. Nothing was changed."
        fi
        die "the autoregistration action $ACTION_NAME on the server at $API is not this release's: it has the condition \"Proxy\" (id $proxies), so it belongs to a remote cluster that registers through a proxy. Updating it would take over that cluster's node agents. Install this release under another name, or rename that cluster (clusterName must be unique per central server). Nothing was changed."
    fi
fi

# --- 4. The record of the autoregistration PSK (the lock), before anything else changes ---
if [ "$PSK" = true ]; then
    desc="Set by the zabbix Helm chart's node agents' setup Job: the identity (value) and the key's SHA-256 (sha256:$keyhash) of the global autoregistration PSK (Administration > General > Autoregistration), never the key itself. Setup Jobs with another PSK refuse to replace it (unless nodeAgent.autoregistration.rotatePsk). Delete this macro only when no agents use that PSK any more."
    if [ -z "$markerid" ]; then
        printf '{"macro":"%s","value":"%s","description":"%s"}' "$MARKER" "$(json_escape "$identity")" "$desc" > "$WORK/params"
        rpc usermacro.createglobal "$(cat "$WORK/params")"
        rc=$?
        rm -f "$WORK/params"
        case $rc in
            0) log "recorded the PSK (identity and the key's SHA-256) in the global macro $MARKER" ;;
            2) die "usermacro.createglobal failed: no reply from $API: $(curl_error)" ;;
            *)
                # Another run created it since it was read (one global macro per name): go on
                # only if it records the same PSK.
                err=$(api_error)
                marker_read
                [ -n "$markerid" ] || die "usermacro.createglobal failed: $err"
                marker_compare
                if [ -n "$differs" ]; then
                    log "another run (another release installed at the same time?) recorded a PSK in $MARKER after this run had read it"
                    refuse "$differs"
                fi
                log "another run recorded the same PSK in $MARKER just now: going on"
                ;;
        esac
    elif [ -n "$rotate" ]; then
        printf '{"globalmacroid":"%s","value":"%s","description":"%s"}' "$markerid" "$(json_escape "$identity")" "$desc" > "$WORK/params"
        call usermacro.updateglobal "$(cat "$WORK/params")"
        rm -f "$WORK/params"
        log "recorded this release's PSK (identity and the key's SHA-256) in the global macro $MARKER (rotatePsk)"
    fi
fi

# --- 5. Host group ---
if [ -z "$groupid" ]; then
    call hostgroup.create "{\"name\":$GROUP}"
    groupid=$(sed -n 's/.*"groupids":\["\([0-9]*\)".*/\1/p' "$WORK/reply")
    [ -n "$groupid" ] || die "hostgroup.create returned no id"
    log "created host group $GROUP ($groupid)"
else
    log "host group $GROUP exists ($groupid)"
fi

# --- 6. Autoregistration action (eventsource 2) ---
# Condition: host metadata (conditiontype 24) contains (operator 2) the metadata; in remote mode
# also: proxy (conditiontype 20) equals (operator 0) the cluster's proxy (and/or, evaltype 0:
# conditions of different types must all match).
# Operations: add host (2), add to host group (4), link templates (6).
# With ZBX_METADATA_MATCH: matches (operator 8) that regular expression instead.
if [ -n "$MATCH" ]; then
    conditions="{\"conditiontype\":24,\"operator\":8,\"value\":$MATCH}"
else
    conditions="{\"conditiontype\":24,\"operator\":2,\"value\":$METADATA}"
fi
[ -z "$proxyid" ] || conditions="$conditions,{\"conditiontype\":20,\"operator\":0,\"value\":\"$proxyid\"}"
filter="{\"evaltype\":0,\"conditions\":[$conditions]}"
ops="{\"operationtype\":2},{\"operationtype\":4,\"opgroup\":[{\"groupid\":\"$groupid\"}]}"
[ -z "$optemplate" ] || ops="$ops,{\"operationtype\":6,\"optemplate\":[$optemplate]}"
if [ -z "$actionid" ]; then
    call action.create "{\"name\":$ACTION_NAME,\"eventsource\":2,\"status\":0,\"filter\":$filter,\"operations\":[$ops]}"
    log "created autoregistration action $ACTION_NAME ($(sed -n 's/.*"actionids":\["\([0-9]*\)".*/\1/p' "$WORK/reply"))"
else
    # The action belongs to the chart: its condition and operations are set back to the chart's
    # on every run (UI changes to them are lost; README). Only its status is left alone.
    call action.update "{\"actionid\":\"$actionid\",\"filter\":$filter,\"operations\":[$ops]}"
    log "updated autoregistration action $ACTION_NAME ($actionid)"
    [ "$disabled" != 1 ] || log "NOTE: the action is disabled in Zabbix (left as it is): new nodes are not added until it is enabled"
fi

# --- 7. Autoregistration encryption (global setting) ---
# The bit the agents need is added, the others are kept (other agents may rely on them): read
# again now, not at the start, so a bit another run added meanwhile isn't dropped.
autoreg_read() {
    call autoregistration.get '{"output":"extend"}'
    accept=$(field tls_accept)
    case $accept in ''|*[!0-9]*) die "unexpected autoregistration.get reply: $(head -c 200 "$WORK/reply")" ;; esac
}
if [ "$PSK" = true ]; then
    # The marker again, just before the PSK is written: another release may have rotated it
    # since this run compared (or wrote) it. Writing this release's PSK then would undo that
    # rotation and lock out the agents that use the new one.
    marker_read
    [ -n "$markerid" ] || die "the global macro $MARKER on the server at $API was deleted while this run was going (another release, or an administrator): the autoregistration PSK was not set. The host group and the action are set. Run again (helm upgrade)."
    marker_compare
    [ -z "$differs" ] ||
        die "the autoregistration PSK recorded in the global macro $MARKER on the server at $API changed while this run was going (now identity \"$recorded\"; another release rotated it?). This run did not set the autoregistration PSK: writing this release's would undo that change and lock out the agents that use the new PSK. The host group and the action are set. Use the PSK recorded there (the same nodeAgent.psk.existingSecret in every release) and run again (helm upgrade); README, PSK."
    autoreg_read
    key=$(cat "$PSK_DIR/psk")
    case $key in ''|*[!0-9a-fA-F]*) die "the PSK must be hex digits only" ;; esac
    printf '{"tls_accept":%d,"tls_psk_identity":"%s","tls_psk":"%s"}' $(( accept | 2 )) "$(json_escape "$identity")" "$key" > "$WORK/params"
    unset key
    call autoregistration.update "$(cat "$WORK/params")"
    rm -f "$WORK/params"
    log "autoregistration accepts PSK (identity and key from the Secret; tls_accept $accept -> $(( accept | 2 )))"
else
    autoreg_read
    if [ $(( accept & 1 )) -eq 0 ]; then
        call autoregistration.update "{\"tls_accept\":$(( accept | 1 ))}"
        log "autoregistration now also accepts unencrypted connections (nodeAgent.psk.enabled=false)"
    else
        log "autoregistration accepts unencrypted connections"
    fi
fi

log "done: nodes with host metadata containing $METADATA register into $GROUP"
