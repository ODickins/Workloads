#!/bin/sh
# proxy-register: registers this cluster's proxy (proxy.register, remote mode) on the central
# Zabbix server, over its JSON-RPC API with an API token. Runs as a Helm
# post-install/post-upgrade Job from the pinned curl image, before the node agents' setup Job.
# Idempotent: every run brings the central server to the same state, in place, without
# duplicates, and only touches what it owns:
#   - the record of which cluster registered the proxy: the global macro ZBX_PROXY_RECORD
#     ({$K8S.PROXY.CLUSTER:"<proxy name>"}) with the value ZBX_CLUSTER_NAME, created before the
#     proxy (see below);
#   - the proxy ZBX_PROXY_NAME (proxy.create, or proxy.update of the existing one): active mode,
#     and with ZBX_PSK=true "connections from proxy" with the PSK (identity and key from the
#     proxy's PSK Secret), else unencrypted. Its description, addresses, timeouts and proxy group
#     stay as they are;
#   - with ZBX_K8S=true the cluster's host ZBX_HOST_NAME: created monitored by that proxy, in the
#     group ZBX_HOST_GROUP (created when missing), with the template ZBX_TEMPLATE linked (fails,
#     naming it, if it is missing) and three host macros: {$KUBE.API.URL}, {$KUBE.API.TOKEN}
#     (secret text: the ServiceAccount token from ZBX_KUBE_TOKEN_FILE) and
#     {$HTTP.TLS.VERIFY:"Kubernetes Cluster"} = none (kube-state-metrics is plain HTTP). An
#     existing host is set back to "monitored by" that proxy; the group and the template are
#     added if missing (other groups and templates stay); the three macros are updated or
#     created by name (other macros stay). The token is written on every run, so a rotated
#     token flows through. An existing host monitored by another proxy is another cluster's
#     (clusterName used twice): the run is refused. One monitored by the server or a proxy group
#     (made by hand, or changed since) is refused unless ZBX_TAKEOVER=true
#     (proxy.register.takeOver).
#
# Proxy names are unique per central server, and two clusters with the same proxy.hostname would
# share (and fight over) one proxy: the second would replace the first one's PSK. So the record
# macro is the proxy's owner, and also the lock between concurrent runs (Zabbix allows one
# global macro of a name): a run refuses a proxy whose record names another cluster; it creates
# the record, when there is none, before it creates or changes the proxy, and a run whose create
# fails because another run created it first reads it again and goes on only if it names this
# cluster. An existing proxy without a record (made by hand, or by something else) is refused
# unless ZBX_TAKEOVER=true. A renamed proxy.hostname is a new name: rename the proxy on the
# central server first (Administration > Proxies; the id stays) and the record macro's context
# with it (Administration > Macros).
#
# Every check comes first (the PSK files, the proxy's record, the ServiceAccount token, the
# template, the host's proxy), so a refused or failed check changes nothing on the central
# server. A failure after the first write (e.g. no reply from the API) may leave part of the
# changes: the next run completes them.
#
# Secrets: the API token, the PSK and the ServiceAccount token are read from files and sent in
# request bodies and headers from files on the in-memory /tmp: never in arguments, the
# environment or the log. Names from the chart come JSON-encoded from Helm (toJson).
set -u
umask 077

API=${ZBX_API_URL:?ZBX_API_URL is not set}
WORK=${ZBX_WORK_DIR:-/tmp}
TOKEN_FILE=${ZBX_API_TOKEN_FILE:?ZBX_API_TOKEN_FILE is not set}
PSK_DIR=${ZBX_PSK_DIR:-/run/secrets/zabbix-proxy}
TIMEOUT=${ZBX_REGISTER_TIMEOUT:-300}
PROXY_NAME=${ZBX_PROXY_NAME:?}      # JSON string
RECORD=${ZBX_PROXY_RECORD:?}        # JSON string: the record macro's name
CLUSTER=${ZBX_CLUSTER_NAME:?}       # letters, digits, ".", "_", "-" (validated by the chart)
TAKEOVER=${ZBX_TAKEOVER:-false}     # proxy.register.takeOver
# The record macro's name for messages, without the JSON quoting.
RECORD_NAME=$(printf '%s' "$RECORD" | sed -e 's/^"//' -e 's/"$//' -e 's/\\"/"/g')
PSK=${ZBX_PSK:-false}
K8S=${ZBX_K8S:-false}
HOST_NAME=${ZBX_HOST_NAME:-}        # JSON string
HOST_GROUP=${ZBX_HOST_GROUP:-}      # JSON string
TEMPLATE=${ZBX_TEMPLATE:-}          # JSON string
KUBE_API_URL=${ZBX_KUBE_API_URL:-}  # JSON string
KUBE_TOKEN_FILE=${ZBX_KUBE_TOKEN_FILE:-/run/secrets/kubernetes/token}
# CA certificate(s) to verify the API's TLS certificate with (nodeAgent.autoregistration.caSecret),
# instead of the image's CA bundle.
CA_FILE=${ZBX_API_CA_FILE:-}

log() { printf 'proxy-register: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
# Last "<name>":"<value>" in a reply (the API's replies are compact JSON).
field() { sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p" "$WORK/reply"; }
count() { grep -o "\"$1\":\"[^\"]*\"" "$WORK/reply" | wc -l; }
first_id() { sed -n "s/.*\"$1\":\\[\"\\([0-9]*\\)\".*/\\1/p" "$WORK/reply"; }
api_error() {
    m=$(sed -n 's/.*"data":"\([^"]*\)".*/\1/p' "$WORK/reply")
    printf '%s' "${m:-$(head -c 300 "$WORK/reply")}"
}
curl_error() { tr '\n' ' ' < "$WORK/curl.err" 2>/dev/null | head -c 300; }

TOKEN_SET=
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
# call_file <method> <params file>: like call, with the parameters (that hold a secret) in a
# file, which is removed afterwards. The reply never echoes the secret back.
call_file() {
    p=$(cat "$2"); rm -f "$2"
    call "$1" "$p"
    unset p
}

# Every file that may hold a secret (token, PSK, ServiceAccount token) goes, however the script
# ends.
trap 'rm -f "$WORK/auth" "$WORK/req" "$WORK/reply" "$WORK/params"' EXIT
trap 'exit 1' TERM INT

[ -z "$CA_FILE" ] || [ -r "$CA_FILE" ] || die "no CA certificate file at $CA_FILE (nodeAgent.autoregistration.caSecret)"

# --- 1. Wait for the API ---
deadline=$(( $(date +%s) + TIMEOUT ))
said=
while :; do
    if rpc apiinfo.version '[]'; then
        log "Zabbix API $(sed -n 's/.*"result":"\([^"]*\)".*/\1/p' "$WORK/reply") at $API"
        break
    fi
    [ "$(date +%s)" -lt "$deadline" ] || die "the API at $API did not answer within ${TIMEOUT}s ($(curl_error)$(api_error))"
    [ -n "$said" ] || { log "waiting for the API at $API"; said=1; }
    sleep 5
done

# --- 2. API token ---
[ -r "$TOKEN_FILE" ] || die "no API token file at $TOKEN_FILE"
token=$(cat "$TOKEN_FILE")
case $token in ''|*[![:graph:]]*) die "the API token (nodeAgent.autoregistration.apiTokenSecret) must be printable ASCII without spaces, not empty" ;; esac
printf 'Authorization: Bearer %s\n' "$token" > "$WORK/auth"
unset token
TOKEN_SET=1
rpc proxy.get '{"output":["proxyid"],"limit":1}'
case $? in
    0) ;;
    2) die "no reply from $API: $(curl_error)" ;;
    *) die "the API refused the API token ($(api_error)). nodeAgent.autoregistration.apiTokenSecret must hold an enabled, unexpired API token of a Super admin user of the central server." ;;
esac
log "using the API token from the Secret"

# --- 3. Checks, read only: nothing on the central server changes until they all pass ---
# operating_mode 0 = active. tls_accept (connections from the proxy): 2 = PSK, 1 = unencrypted.
if [ "$PSK" = true ]; then
    [ -r "$PSK_DIR/identity" ] && [ -r "$PSK_DIR/psk" ] || die "no PSK files in $PSK_DIR"
    identity=$(cat "$PSK_DIR/identity")
    case $identity in ''|*[![:print:]]*) die "the proxy's PSK identity must be printable ASCII, not empty" ;; esac
    [ "${#identity}" -le 128 ] || die "the proxy's PSK identity must be at most 128 characters"
    key=$(cat "$PSK_DIR/psk")
    case $key in ''|*[!0-9a-fA-F]*) die "the proxy's PSK must be hex digits only" ;; esac
    [ "${#key}" -ge 32 ] && [ "${#key}" -le 512 ] && [ $(( ${#key} % 2 )) -eq 0 ] ||
        die "the proxy's PSK must be 32 to 512 hex digits (an even number)"
    unset key
fi
case $CLUSTER in ''|*[!0-9A-Za-z._-]*) die "ZBX_CLUSTER_NAME must be letters, digits, \".\", \"_\" or \"-\"" ;; esac
call proxy.get "{\"output\":[\"proxyid\"],\"filter\":{\"name\":[$PROXY_NAME]}}"
proxyid=$(field proxyid)

# The proxy's record: which cluster registered it ($recordid empty when there is none; $owner
# its value).
record_read() {
    call usermacro.get "{\"globalmacro\":true,\"output\":[\"globalmacroid\",\"value\"],\"filter\":{\"macro\":[$RECORD]}}"
    recordid=$(field globalmacroid)
    owner=$(field value)
}
# refuse_owner: fails the run: the record names another cluster.
refuse_owner() {
    die "proxy.hostname $PROXY_NAME is already registered by cluster \"$owner\" on this central server (global macro $RECORD_NAME), not by this cluster (\"$CLUSTER\"). Proxy names must be unique per central server: two clusters with one proxy name would share one proxy and replace each other's PSK. Give this cluster's proxy another proxy.hostname. If cluster \"$owner\" no longer uses that proxy, delete the macro (Administration > Macros) and run again (helm upgrade); if this is that cluster under a new clusterName, set the macro's value to \"$CLUSTER\". Nothing was changed."
}
record_read
if [ -n "$recordid" ]; then
    [ "$owner" = "$CLUSTER" ] || refuse_owner
elif [ -n "$proxyid" ]; then
    [ "$TAKEOVER" = true ] ||
        die "the proxy $PROXY_NAME exists on the central server ($proxyid), but no global macro $RECORD_NAME records which cluster registered it: it was made by hand or by something else. Taking it over would change its mode and PSK under whatever uses it. Nothing was changed. If it is this cluster's proxy, set proxy.register.takeOver=true for one upgrade (helm upgrade); if you renamed proxy.hostname and renamed the proxy on the central server (Administration > Proxies; the id stays), rename its record macro {\$K8S.PROXY.CLUSTER:\"<old name>\"} to $RECORD_NAME as well (Administration > Macros)."
    log "NOTE: proxy.register.takeOver: the proxy $PROXY_NAME ($proxyid), not registered by this chart (no $RECORD_NAME), is taken over by cluster \"$CLUSTER\""
fi

if [ "$K8S" = true ]; then
    # The ServiceAccount token (the token controller fills the Secret shortly after it is
    # created; a Secret volume follows within a minute or so).
    said=
    while :; do
        if [ -s "$KUBE_TOKEN_FILE" ]; then break; fi
        [ "$(date +%s)" -lt "$deadline" ] || die "the ServiceAccount token ($KUBE_TOKEN_FILE) stayed empty for ${TIMEOUT}s: is the token controller running? (kubectl get secret of kubernetesMonitoring)"
        [ -n "$said" ] || { log "waiting for the ServiceAccount token"; said=1; }
        sleep 5
    done
    kube_token=$(cat "$KUBE_TOKEN_FILE")
    case $kube_token in *[!A-Za-z0-9._-]*) die "the ServiceAccount token is not a JWT (unexpected characters)" ;; esac
    unset kube_token

    templateid=
    for by in host name; do
        call template.get "{\"output\":[\"templateid\"],\"filter\":{\"$by\":[$TEMPLATE]}}"
        n=$(count templateid)
        if [ "$n" -eq 1 ]; then templateid=$(field templateid); break; fi
        [ "$n" -eq 0 ] || die "template name $TEMPLATE matches $n templates"
    done
    [ -n "$templateid" ] || die "template $TEMPLATE not found on the central server (proxy.register.template: import it, or fix the name)"

    call hostgroup.get "{\"output\":[\"groupid\"],\"filter\":{\"name\":[$HOST_GROUP]}}"
    groupid=$(field groupid)

    # The cluster's host, if it exists: monitored by another proxy (monitored_by 1) means it is
    # another cluster's (clusterName used twice on one central server). Taking it over would
    # point that cluster's monitoring at this proxy and replace its token.
    # A host monitored by the server (0) or a proxy group (2) was made by hand, or changed
    # since: adopted only with ZBX_TAKEOVER.
    call host.get "{\"output\":[\"hostid\",\"monitored_by\",\"proxyid\"],\"filter\":{\"host\":[$HOST_NAME]}}"
    hostid=$(field hostid)
    if [ -n "$hostid" ]; then
        by=$(field monitored_by)
        if [ "$by" = 1 ]; then
            if [ "$(field proxyid)" != "$proxyid" ]; then
                die "the host $HOST_NAME on the central server is monitored by another proxy (id $(field proxyid)), not by $PROXY_NAME${proxyid:+ ($proxyid)}: it belongs to another cluster with the same clusterName. clusterName must be unique per central server: give this cluster another clusterName (or delete that host if nothing uses it). If you renamed proxy.hostname, rename the proxy on the central server first (Administration > Proxies; the id stays) and its record macro {\$K8S.PROXY.CLUSTER:\"<old name>\"} to $RECORD_NAME (Administration > Macros), then run again. Nothing was changed."
            fi
        elif [ "$TAKEOVER" = true ]; then
            log "NOTE: proxy.register.takeOver: the host $HOST_NAME ($hostid), monitored by $( [ "$by" = 2 ] && printf 'a proxy group' || printf 'the server'), is taken over: monitored by proxy $PROXY_NAME from now on"
        else
            die "the host $HOST_NAME exists on the central server ($hostid), monitored by $( [ "$by" = 2 ] && printf 'a proxy group' || printf 'the server'), not by proxy $PROXY_NAME: it was made by hand, or changed since. Taking it over would move its monitoring to this cluster's proxy and replace its macros {\$KUBE.API.URL} and {\$KUBE.API.TOKEN}. Nothing was changed. If it is this cluster's host, set proxy.register.takeOver=true for one upgrade (helm upgrade); otherwise give this cluster another clusterName, or delete or rename that host."
        fi
    fi
fi

# --- 4. The proxy's record (the lock), before the proxy changes ---
if [ -z "$recordid" ]; then
    desc="Set by the zabbix Helm chart's proxy register Job: the cluster (clusterName) that registered the proxy named in this macro's context. Register Jobs of other clusters refuse to change that proxy. Delete this macro only when that cluster no longer uses the proxy."
    rpc usermacro.createglobal "{\"macro\":$RECORD,\"value\":\"$CLUSTER\",\"description\":\"$desc\"}"
    case $? in
        0) log "recorded cluster \"$CLUSTER\" as the owner of proxy $PROXY_NAME in the global macro $RECORD_NAME" ;;
        2) die "usermacro.createglobal failed: no reply from $API: $(curl_error)" ;;
        *)
            # Another run created it since it was read: go on only if it names this cluster.
            err=$(api_error)
            record_read
            [ -n "$recordid" ] || die "usermacro.createglobal failed: $err"
            if [ "$owner" != "$CLUSTER" ]; then
                log "another run (another cluster installed at the same time?) recorded its cluster in $RECORD_NAME after this run had read it"
                refuse_owner
            fi
            log "another run of this cluster recorded it in $RECORD_NAME just now: going on"
            ;;
    esac
fi

# --- 5. The proxy ---
if [ "$PSK" = true ]; then
    key=$(cat "$PSK_DIR/psk")
    tls=$(printf '"tls_accept":2,"tls_psk_identity":"%s","tls_psk":"%s"' "$(json_escape "$identity")" "$key")
    unset key
else
    tls='"tls_accept":1'
fi
if [ -z "$proxyid" ]; then
    printf '{"name":%s,"operating_mode":0,%s}' "$PROXY_NAME" "$tls" > "$WORK/params"
    unset tls
    call_file proxy.create "$WORK/params"
    proxyid=$(first_id proxyids)
    [ -n "$proxyid" ] || die "proxy.create returned no id"
    log "created proxy $PROXY_NAME ($proxyid, active$( [ "$PSK" = true ] && printf ', PSK'))"
else
    printf '{"proxyid":"%s","operating_mode":0,%s}' "$proxyid" "$tls" > "$WORK/params"
    unset tls
    call_file proxy.update "$WORK/params"
    log "updated proxy $PROXY_NAME ($proxyid, active$( [ "$PSK" = true ] && printf ', PSK'))"
fi

if [ "$K8S" != true ]; then
    log "done: proxy $PROXY_NAME (kubernetesMonitoring is off: no cluster host)"
    exit 0
fi

# --- 6. Host group ---
if [ -z "$groupid" ]; then
    call hostgroup.create "{\"name\":$HOST_GROUP}"
    groupid=$(first_id groupids)
    [ -n "$groupid" ] || die "hostgroup.create returned no id"
    log "created host group $HOST_GROUP ($groupid)"
fi

# --- 7. The cluster's host, monitored by the proxy (monitored_by 1) ---
# The three macros it owns: name (JSON string), value (JSON string), type (0 text, 1 secret).
macro_url='"{$KUBE.API.URL}"'
macro_token='"{$KUBE.API.TOKEN}"'
macro_verify='"{$HTTP.TLS.VERIFY:\"Kubernetes Cluster\"}"'
# Writes the macro's JSON object (without the host) to stdout; the token from its file.
macro_json() {
    case $1 in
        url) printf '"macro":%s,"value":%s,"type":0' "$macro_url" "$KUBE_API_URL" ;;
        token) printf '"macro":%s,"value":"%s","type":1' "$macro_token" "$(cat "$KUBE_TOKEN_FILE")" ;;
        verify) printf '"macro":%s,"value":"none","type":0' "$macro_verify" ;;
    esac
}
if [ -z "$hostid" ]; then
    { printf '{"host":%s,"monitored_by":1,"proxyid":"%s","groups":[{"groupid":"%s"}],"templates":[{"templateid":"%s"}],"macros":[' \
          "$HOST_NAME" "$proxyid" "$groupid" "$templateid"
      printf '{%s},{%s},{%s}]}' "$(macro_json url)" "$(macro_json token)" "$(macro_json verify)"; } > "$WORK/params"
    call_file host.create "$WORK/params"
    hostid=$(first_id hostids)
    [ -n "$hostid" ] || die "host.create returned no id"
    log "created host $HOST_NAME ($hostid), monitored by proxy $PROXY_NAME, template $TEMPLATE, macros set"
else
    call host.update "{\"hostid\":\"$hostid\",\"monitored_by\":1,\"proxyid\":\"$proxyid\"}"
    # massadd adds only what is missing: the host's other groups and templates stay.
    call host.massadd "{\"hosts\":[{\"hostid\":\"$hostid\"}],\"groups\":[{\"groupid\":\"$groupid\"}],\"templates\":[{\"templateid\":\"$templateid\"}]}"
    for m in url token verify; do
        eval "name=\$macro_$m"
        call usermacro.get "{\"output\":[\"hostmacroid\"],\"hostids\":[\"$hostid\"],\"filter\":{\"macro\":[$name]}}"
        macroid=$(field hostmacroid)
        if [ -n "$macroid" ]; then
            printf '{"hostmacroid":"%s",%s}' "$macroid" "$(macro_json $m)" > "$WORK/params"
            call_file usermacro.update "$WORK/params"
        else
            printf '{"hostid":"%s",%s}' "$hostid" "$(macro_json $m)" > "$WORK/params"
            call_file usermacro.create "$WORK/params"
        fi
    done
    log "updated host $HOST_NAME ($hostid): monitored by proxy $PROXY_NAME, group $HOST_GROUP and template $TEMPLATE present, macros set"
fi

log "done: proxy $PROXY_NAME and host $HOST_NAME"
