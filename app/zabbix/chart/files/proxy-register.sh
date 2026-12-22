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
#     created by name (other macros stay). With ZBX_TEMPLATE_REPLACES (a template that
#     ZBX_TEMPLATE links: kubernetesMonitoring.templates.enabled links the wrapper "Kubernetes
#     Cluster by HTTP (extended)" instead of the vendor template), a host linked to that one
#     directly is moved to ZBX_TEMPLATE, unlinked without clearing so its items and history stay.
#     The reverse when the built-in templates are turned off again: a host with the wrapper,
#     which links ZBX_TEMPLATE (the vendor template), is moved back to it the same way; a host
#     that has ZBX_TEMPLATE through another template it links is left as it is.
#     A host that has the replaced template only through another template it links (not
#     directly) is left as it is, without ZBX_TEMPLATE: Zabbix would refuse to link it twice.
#     The templates of ZBX_EXTRA_TEMPLATES (templates.link of this host: the template import Job
#     runs before this one, when the host may not exist yet) are added after the host's own,
#     like the import Job's links: the host's other templates stay, and one the host has already,
#     directly or through another template, is left as it is. One of them that links
#     ZBX_TEMPLATE itself (e.g. the administrator's own template that wraps the vendor template)
#     brings it to the host: ZBX_TEMPLATE is then not linked directly (on a new host neither),
#     and the host is not moved between ZBX_TEMPLATE_REPLACES, the wrapper and ZBX_TEMPLATE.
#     The token is written on every run, so a rotated
#     token flows through. An existing host monitored by another proxy is another cluster's
#     (clusterName used twice): the run is refused. One monitored by the server or a proxy group
#     (made by hand, or changed since) is refused unless ZBX_TAKEOVER=true
#     (proxy.register.takeOver).
#     With ZBX_MACROS (proxy.register.macros and hideDiscoveredNodes) the host's extra macros
#     (step 9): each one created or updated by name (other macros stay), and recorded in the host
#     macro {$K8S.REGISTER.MACROS}, so that a later run deletes one that is no longer wanted only
#     if this Job set it and it is unchanged since.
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
# JSON string, or empty: a template that ZBX_TEMPLATE links, which a host linked to it directly
# is moved off (kubernetesMonitoring.templates.enabled: the vendor template, see step 7).
REPLACES=${ZBX_TEMPLATE_REPLACES:-}
replacesid=
# JSON strings, one per line: templates.link of the cluster's host, linked after it (step 8).
EXTRA=${ZBX_EXTRA_TEMPLATES:-}
TAB=$(printf '\t')
# The cluster's host's extra macros, one per line, tab-separated: kind (text, secret or default),
# name (JSON string), value (text and default: a JSON string; secret: the file with the value,
# from a Secret) and description (JSON string, or empty: left as it is). See step 9.
MACROS=${ZBX_MACROS:-}
# The chart's wrapper (technical name): a host that has it while ZBX_TEMPLATE is the vendor
# template it links (kubernetesMonitoring.templates turned off again) is moved back (step 7).
WRAPPER='"Kubernetes Cluster by HTTP extended"'
KUBE_API_URL=${ZBX_KUBE_API_URL:-}  # JSON string
KUBE_TOKEN_FILE=${ZBX_KUBE_TOKEN_FILE:-/run/secrets/kubernetes/token}
# CA certificate(s) to verify the API's TLS certificate with (nodeAgent.autoregistration.caSecret),
# instead of the image's CA bundle.
CA_FILE=${ZBX_API_CA_FILE:-}

LOG_NAME=proxy-register
# The API client shared by the chart's API scripts (files/zabbix-api.sh, in the same ConfigMap).
. "${ZBX_API_LIB:-$(dirname "$0")/zabbix-api.sh}"

# Every file that may hold a secret (token, PSK, ServiceAccount token) goes, however the script
# ends.
trap api_cleanup EXIT
trap 'exit 1' TERM INT

api_check_ca

# links_template <template id> <wanted id>: true when the template links the wanted one, at any
# depth (template.get of each level's parents, at most 10 levels).
links_template() {
    _seen=" $1 " _front=$1 _depth=0
    while [ -n "$_front" ] && [ "$_depth" -lt 10 ]; do
        _ids=$(printf '"%s",' $_front)
        call template.get "{\"output\":[\"templateid\"],\"templateids\":[${_ids%,}],\"selectParentTemplates\":[\"templateid\"]}"
        _next=
        for _t in $(grep -o '"templateid":"[0-9]*"' "$WORK/reply" | sed 's/.*:"\([0-9]*\)"/\1/'); do
            [ "$_t" != "$2" ] || return 0
            case $_seen in *" $_t "*) ;; *) _seen="$_seen$_t " _next="$_next $_t" ;; esac
        done
        _front=$_next _depth=$(( _depth + 1 ))
    done
    return 1
}

# plain <JSON string>: the string for messages, without its quotes and the JSON escapes of
# quotes, slashes and backslashes (also for a string as the API returns it, without quotes).
plain() { printf '%s' "$1" | sed -e 's/^"//' -e 's/"$//' -e 's/\\"/"/g' -e 's/\\\//\//g' -e 's/\\\\/\\/g'; }

# host_templates: the ids of the templates linked to the host $hostid directly, in $linked.
host_templates() {
    call host.get "{\"output\":[\"hostid\"],\"hostids\":[\"$hostid\"],\"selectParentTemplates\":[\"templateid\"]}"
    linked=$(grep -o '"templateid":"[0-9]*"' "$WORK/reply" | sed 's/.*:"\([0-9]*\)"/\1/')
}

# --- 1. Wait for the API ---
api_wait

# --- 2. API token ---
api_token "$TOKEN_FILE" proxy.get '{"output":["proxyid"],"limit":1}' \
    "nodeAgent.autoregistration.apiTokenSecret must hold an enabled, unexpired API token of a Super admin user of the central server."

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

    template_id "$TEMPLATE"; templateid=$id
    if [ -n "$REPLACES" ]; then
        [ -n "$templateid" ] || die "template $TEMPLATE not found on the central server: the template import Job (kubernetesMonitoring.templates.enabled) runs before this one and imports it; see its log (kubectl logs job/<release>-zabbix-template-import)"
        template_id "$REPLACES"; replacesid=$id
    else
        [ -n "$templateid" ] || die "template $TEMPLATE not found on the central server (proxy.register.template: import it, or fix the name)"
    fi

    # templates.link of the host: the template import Job checked that they exist.
    : > "$WORK/extraids"
    if [ -n "$EXTRA" ]; then
        printf '%s\n' "$EXTRA" > "$WORK/extra"
        while IFS= read -r tpl; do
            [ -n "$tpl" ] || continue
            template_id "$tpl"
            [ -n "$id" ] || die "templates.link: template $tpl for host $HOST_NAME not found on the central server: the template import Job runs before this one and checks it; see its log (kubectl logs job/<release>-zabbix-template-import). Nothing was changed."
            printf '%s\t%s\n' "$id" "$tpl" >> "$WORK/extraids"
        done < "$WORK/extra"
    fi
    # The ones that link ZBX_TEMPLATE (at any depth): they bring it to the host (step 7).
    extra_via=
    while IFS="$TAB" read -r tid tpl; do
        [ -n "$tid" ] || continue
        if links_template "$tid" "$templateid"; then extra_via="$extra_via $tpl"; fi
    done < "$WORK/extraids"

    # The secret macros' values (proxy.register.macros, type secret): readable, one line.
    printf '%s\n' "$MACROS" > "$WORK/macros"
    while IFS="$TAB" read -r kind name val desc; do
        [ "$kind" = secret ] || continue
        [ -r "$val" ] || die "no file $val with the value of macro $(plain "$name") (proxy.register.macros: its Secret and key)"
        v=$(cat "$val")
        case $v in *[[:cntrl:]]*) die "the value of macro $(plain "$name") (proxy.register.macros, from its Secret) must be one line without control characters" ;; esac
        # Characters, as Zabbix counts them: the bytes that don't continue a UTF-8 character.
        [ "$(printf '%s' "$v" | LC_ALL=C tr -d '\200-\277' | wc -c)" -le 2048 ] || die "the value of macro $(plain "$name") (proxy.register.macros, from its Secret) is longer than the 2048 characters Zabbix allows"
        unset v
    done < "$WORK/macros"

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
# A template of templates.link that links ZBX_TEMPLATE: linking ZBX_TEMPLATE as well would make
# step 8 fail ("would be linked twice"), so that template brings it.
extra_note="templates.link of host $HOST_NAME has$extra_via, which links $TEMPLATE: not linking $TEMPLATE directly (it comes through that template) and not moving the host between templates"
if [ -z "$hostid" ]; then
    if [ -n "$extra_via" ]; then
        tpls=
        log "$extra_note"
    else
        tpls="{\"templateid\":\"$templateid\"}"
    fi
    { printf '{"host":%s,"monitored_by":1,"proxyid":"%s","groups":[{"groupid":"%s"}],"templates":[%s],"macros":[' \
          "$HOST_NAME" "$proxyid" "$groupid" "$tpls"
      printf '{%s},{%s},{%s}]}' "$(macro_json url)" "$(macro_json token)" "$(macro_json verify)"; } > "$WORK/params"
    call_file host.create "$WORK/params"
    hostid=$(first_id hostids)
    [ -n "$hostid" ] || die "host.create returned no id"
    log "created host $HOST_NAME ($hostid), monitored by proxy $PROXY_NAME$( [ -n "$tpls" ] && printf ', template %s' "$TEMPLATE"), macros set"
else
    call host.update "{\"hostid\":\"$hostid\",\"monitored_by\":1,\"proxyid\":\"$proxyid\"}"
    # massadd adds only what is missing: the host's other groups and templates stay.
    # A host linked to ZBX_TEMPLATE_REPLACES directly (the vendor template, before
    # kubernetesMonitoring.templates.enabled) moves to ZBX_TEMPLATE, which links it: Zabbix
    # refuses to link a template twice. host.update with the full list unlinks it without
    # clearing, so its items (and their history) stay and are linked again through ZBX_TEMPLATE.
    # A host that has ZBX_TEMPLATE_REPLACES (or ZBX_TEMPLATE) only through another template it
    # links (the administrator's) can't get ZBX_TEMPLATE as well ("would be linked twice"): it
    # is left as it is, with a log line.
    tpl_link=1
    if [ -n "$extra_via" ]; then
        tpl_link=
        log "$extra_note"
    elif [ -n "$replacesid" ]; then
        host_templates
        if ! printf '%s\n' "$linked" | grep -qx "$templateid"; then
            if printf '%s\n' "$linked" | grep -qx "$replacesid"; then
                list=
                for t in $linked; do [ "$t" = "$replacesid" ] || list="$list{\"templateid\":\"$t\"},"; done
                call host.update "{\"hostid\":\"$hostid\",\"templates\":[$list{\"templateid\":\"$templateid\"}]}"
                log "moved host $HOST_NAME ($hostid) from template $REPLACES to $TEMPLATE, which links it (unlinked without clearing: the items and their history stay)"
            else
                via=
                for t in $linked; do
                    if links_template "$t" "$replacesid" || links_template "$t" "$templateid"; then via="$via $t"; fi
                done
                if [ -n "$via" ]; then
                    tpl_link=
                    log "WARNING: host $HOST_NAME ($hostid) has template $REPLACES through another template it links (template ids:$via), not directly: not linking $TEMPLATE, which links it too (Zabbix refuses to link a template twice). The host has no PVC usage items. To get them, link \"Kubernetes PVC usage by HTTP\" to the host (templates.link), or replace that template on the host with $TEMPLATE (Data collection > Hosts > the host > Templates: Unlink, not Unlink and clear, so its items and their history stay) and run again (helm upgrade)."
                fi
            fi
        fi
    fi
    # The reverse: ZBX_TEMPLATE (the vendor template, kubernetesMonitoring.templates turned off
    # again) that the host already has through a template it links (the wrapper). Zabbix
    # refuses to link it a second time ("would be linked twice"). The chart's wrapper is
    # replaced by ZBX_TEMPLATE in one host.update, without clearing: the vendor template's
    # items (and their history) stay and are linked again to it; the PVC template's items stay
    # on the host, no longer linked (delete them by hand when not wanted). Another template
    # that links it (the administrator's) stays, and ZBX_TEMPLATE is not linked directly.
    if [ -z "$extra_via" ] && [ -z "$replacesid" ]; then
        host_templates
        if ! printf '%s\n' "$linked" | grep -qx "$templateid"; then
            via=
            for t in $linked; do
                if links_template "$t" "$templateid"; then via="$via $t"; fi
            done
            if [ -n "$via" ]; then
                template_id "$WRAPPER"; wrapperid=$id
                if [ -n "$wrapperid" ] && [ "$via" = " $wrapperid" ]; then
                    list=
                    for t in $linked; do [ "$t" = "$wrapperid" ] || list="$list{\"templateid\":\"$t\"},"; done
                    call host.update "{\"hostid\":\"$hostid\",\"templates\":[$list{\"templateid\":\"$templateid\"}]}"
                    log "moved host $HOST_NAME ($hostid) from template $WRAPPER back to $TEMPLATE (kubernetesMonitoring.templates is off; unlinked without clearing: the items and their history stay, the PVC usage template's items stay on the host unlinked)"
                else
                    tpl_link=
                    log "host $HOST_NAME ($hostid) has template $TEMPLATE through another template it links (template ids:$via): not linking it directly"
                fi
            fi
        fi
    fi
    if [ -n "$tpl_link" ]; then
        call host.massadd "{\"hosts\":[{\"hostid\":\"$hostid\"}],\"groups\":[{\"groupid\":\"$groupid\"}],\"templates\":[{\"templateid\":\"$templateid\"}]}"
    else
        call host.massadd "{\"hosts\":[{\"hostid\":\"$hostid\"}],\"groups\":[{\"groupid\":\"$groupid\"}]}"
    fi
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

# --- 8. templates.link of the host ---
# Added to the host's templates (host.massadd): the ones it has stay. One it has already,
# directly or through another template, is left as it is.
while IFS="$TAB" read -r tid tpl; do
    [ -n "$tid" ] || continue
    host_templates
    if printf '%s\n' "$linked" | grep -qx "$tid"; then
        log "host $HOST_NAME has template $tpl (templates.link)"
        continue
    fi
    via=
    for t in $linked; do
        if links_template "$t" "$tid"; then via="$via $t"; fi
    done
    if [ -n "$via" ]; then
        log "host $HOST_NAME has template $tpl (templates.link) through another template it links (template ids:$via): not linking it directly"
        continue
    fi
    rpc host.massadd "{\"hosts\":[{\"hostid\":\"$hostid\"}],\"templates\":[{\"templateid\":\"$tid\"}]}"
    case $? in
        0) log "linked template $tpl to host $HOST_NAME (templates.link)" ;;
        2) die "host.massadd failed: no reply from $API: $(curl_error)" ;;
        *)
            err=$(api_error)
            case $err in
                *'would be linked twice'*) die "cannot link template $tpl (templates.link) to host $HOST_NAME: $err. $tpl links a template that the host has already (e.g. \"Kubernetes Cluster by HTTP\", which \"Kubernetes Cluster by HTTP (extended)\" links): remove it from templates.link, or unlink that one from the host WITHOUT clearing (Data collection > Hosts > the host > Templates: Unlink, not Unlink and clear; its items and their history stay), then run again (helm upgrade). README, Templates." ;;
            esac
            die "cannot link template $tpl (templates.link) to host $HOST_NAME: $err" ;;
    esac
done < "$WORK/extraids"

# --- 9. The host's extra macros (proxy.register.macros, hideDiscoveredNodes) ---
# Each macro of ZBX_MACROS is created, or updated by name (the host's other macros stay): kind
# text with its value, secret (secret text) with the value from its file, both with their
# description when given. A macro named in proxy.register.macros is this Job's from then on,
# even one made by hand before: it is overwritten on every run. Kind default (hideDiscoveredNodes:
# {$KUBE.LLD.FILTER.NODE.NOT_MATCHES} = .*) is softer: a macro of that name that this Job didn't
# set, or that was changed since it did, is left as it is (an entry in proxy.register.macros sets
# it whatever it is). One this Job set and that is unchanged since (e.g. by an entry of
# proxy.register.macros that is gone now) is set to .* again; a secret one it set is left and
# dropped from the record instead (its value can't be checked). One that has the value .* and the
# description this Job gives it is taken as this Job's (a run that failed between creating it and
# recording it).
#
# A name with a context is also found in its other spelling ({$X:a} and {$X:"a"}, which Zabbix
# takes as the same macro), for a context without quotes, backslashes, "}" and a leading space;
# likewise {$X:regex:a} and {$X:regex:"a"}. A quoted context starting with regex: has no other
# spelling ({$X:"regex:a"} is a context, {$X:regex:a} the regular expression a: two macros).
#
# The record of what this Job set is the host macro {$K8S.REGISTER.MACROS}: one entry per macro,
# "<hostmacroid>:<name hash>:<value hash>", space-separated (the first 16 hex digits of the
# SHA-256 of the name and of the value as the API returns them; "-" for a secret value, which the
# API doesn't return). A recorded macro that ZBX_MACROS no longer has is deleted only if its name
# and value are still the ones this Job set. One changed by hand, and every secret one (its value
# can't be checked), is left as it is and dropped from the record, with a log line. A macro this
# Job didn't record (set by hand) is never deleted. Those no longer wanted are dealt with first,
# so the record never lists more than one entry per macro of ZBX_MACROS (at most 31 entries of
# at most 55 characters: within the 2048 of a macro value). The record is saved right after each
# macro this Job creates or changes, so a run that fails halfway leaves at most the one it was
# writing unrecorded, which later runs then take as set by hand (never deleted).
set -f
REC_MACRO='"{$K8S.REGISTER.MACROS}"'
REC_DESC="Set by the zabbix Helm chart's proxy register Job: the macros of this host that it set (proxy.register.macros, hideDiscoveredNodes), as hostmacroid:name hash:value hash. When one is no longer wanted the Job deletes it only if it is listed here and unchanged. Without this macro the Job deletes none."
# jfield <name>: the JSON string "<name>":"..." of the last reply, as the API escapes it.
jfield() { sed -n 's/.*"'"$1"'":"\(\([^"\\]\|\\.\)*\)".*/\1/p' "$WORK/reply"; }
h16() { printf '%s' "$1" | sha256sum | cut -c1-16; }
# macro_entry: the macro of the last usermacro.get reply: $m_id (empty when there is none),
# $m_name (as the API escapes it), $m_desc (its description, plain) and its record entry
# $m_entry.
macro_entry() {
    m_id=$(field hostmacroid) m_name=$(jfield macro) m_desc=$(plain "$(jfield description)")
    if [ "$(field type)" = 0 ]; then m_value=$(jfield value) _vh=$(h16 "$(jfield value)"); else m_value= _vh=-; fi
    m_entry="$m_id:$(h16 "$m_name"):$_vh"
}
# macro_get <filter JSON>: usermacro.get of this host's macro, then macro_entry.
macro_get() {
    call usermacro.get "{\"output\":[\"hostmacroid\",\"macro\",\"value\",\"type\",\"description\"],\"hostids\":[\"$hostid\"],$1}"
    macro_entry
}
# alt_name <name JSON>: the other spelling of a name with a simple context, {$X:a} <->
# {$X:"a"}, or {$X:regex:a} <-> {$X:regex:"a"}, as a JSON string; empty for any other name. A
# quoted context that starts with regex: ({$X:"regex:a"}) has none: unquoted, {$X:regex:a} is
# the regular expression a, another macro. Nor has an unquoted regex: whose expression isn't
# simple ({$X:regex: a}): never taken as the context "regex: a".
alt_name() {
    printf '%s' "$1" | sed -n \
        -e '/^"{\$[A-Z0-9_.]*:\\"regex:/d' \
        -e 's/^"\({\$[A-Z0-9_.]*:regex:\)\\"\([^" \\}][^"\\}]*\)\\"}"$/"\1\2}"/p' -e t \
        -e 's/^"\({\$[A-Z0-9_.]*:regex:\)\([^" \\}][^"\\}]*\)}"$/"\1\\"\2\\"}"/p' -e t \
        -e '/^"{\$[A-Z0-9_.]*:regex:/d' \
        -e 's/^"\({\$[A-Z0-9_.]*:\)\\"\([^" \\}][^"\\}]*\)\\"}"$/"\1\2}"/p' -e t \
        -e 's/^"\({\$[A-Z0-9_.]*:\)\([^" \\}][^"\\}]*\)}"$/"\1\\"\2\\"}"/p'
}
# macro_get_name <name JSON>: macro_get of the macro of that name, in either spelling.
macro_get_name() {
    _alt=$(alt_name "$1")
    macro_get "\"filter\":{\"macro\":[$1${_alt:+,$_alt}]}"
}
# rec_save <entries>: writes the record (deletes it when there are none).
rec_save() {
    set -- $1
    if [ "$*" = "$rec_stored" ]; then return 0; fi
    if [ "$#" -gt 0 ]; then
        if [ -n "$rec_id" ]; then
            call usermacro.update "{\"hostmacroid\":\"$rec_id\",\"value\":\"$*\"}"
        else
            call usermacro.create "{\"hostid\":\"$hostid\",\"macro\":$REC_MACRO,\"value\":\"$*\",\"type\":0,\"description\":\"$(json_escape "$REC_DESC")\"}"
            rec_id=$(first_id hostmacroids)
            [ -n "$rec_id" ] || die "usermacro.create returned no id"
        fi
    else
        call usermacro.delete "[\"$rec_id\"]"
        rec_id=
    fi
    rec_stored=$*
}
# rec_union: the entries of this run, and the old ones of the other wanted macros (not checked
# yet).
rec_union() {
    _u=$rec_new
    for _e in $rec_old; do
        case " $rec_new " in *" ${_e%%:*}:"*) ;; *) _u="$_u $_e" ;; esac
    done
    printf '%s' "$_u"
}

call usermacro.get "{\"output\":[\"hostmacroid\",\"value\"],\"hostids\":[\"$hostid\"],\"filter\":{\"macro\":[$REC_MACRO]}}"
rec_id=$(field hostmacroid)
rec_stored=$(field value)
# The host's macros now: recorded ones deleted since (by hand) are forgotten.
call usermacro.get "{\"output\":[\"hostmacroid\"],\"hostids\":[\"$hostid\"]}"
ids=" $(grep -o '"hostmacroid":"[0-9]*"' "$WORK/reply" | sed 's/.*:"\([0-9]*\)"/\1/' | tr '\n' ' ')"
# Only well-formed entries count (the record may have been edited by hand).
rec_old=
for e in $rec_stored; do
    printf '%s' "$e" | grep -qxE '[0-9]+:[0-9a-f]{16}:([0-9a-f]{16}|-)' || continue
    case $ids in *" ${e%%:*} "*) rec_old="$rec_old $e" ;; esac
done

# The ids of the wanted macros that exist (by name).
wanted=' '
while IFS="$TAB" read -r kind name val desc; do
    [ -n "$kind" ] || continue
    macro_get_name "$name"
    [ -z "$m_id" ] || wanted="$wanted$m_id "
done < "$WORK/macros"

# The recorded macros that are no longer wanted.
keep=
for e in $rec_old; do
    id=${e%%:*}
    case $wanted in *" $id "*) keep="$keep $e"; continue ;; esac
    macro_get "\"hostmacroids\":[\"$id\"]"
    # Deleted since: nothing to do.
    [ -n "$m_id" ] || continue
    what="macro $(plain "$m_name") on host $HOST_NAME"
    if [ "${e##*:}" = - ]; then
        log "NOTE: left the secret $what as it is: neither proxy.register.macros nor hideDiscoveredNodes has it any more, but a secret value can't be read back through the API to check that it is still the one this Job set. Delete it by hand (Data collection > Hosts > the host > Macros) if nothing needs it; no longer recorded"
    elif [ "$m_entry" != "$e" ]; then
        log "left $what as it is: neither proxy.register.macros nor hideDiscoveredNodes has it any more, but it was changed by hand since this Job set it; no longer recorded"
    else
        call usermacro.delete "[\"$id\"]"
        log "deleted $what: this Job had set it, and neither proxy.register.macros nor hideDiscoveredNodes has it any more"
    fi
done
rec_old=$keep
rec_save "$rec_old"

# The wanted macros.
rec_new=
while IFS="$TAB" read -r kind name val desc; do
    [ -n "$kind" ] || continue
    what="macro $(plain "$name") on host $HOST_NAME"
    if [ "$kind" = default ]; then by=proxy.register.hideDiscoveredNodes; else by=proxy.register.macros; fi
    macro_get_name "$name"
    old=
    if [ -n "$m_id" ]; then
        for e in $rec_old; do case $e in "$m_id":*) old=$e ;; esac; done
        if [ "$kind" = default ]; then
            if [ -z "$old" ] && [ "$m_value" = "$(plain "$val")" ] && [ -n "$desc" ] && [ "$m_desc" = "$(plain "$desc")" ]; then
                # This Job's own (its value and description): created by a run that failed
                # before it recorded it.
                rec_new="$rec_new $m_entry"
                rec_save "$(rec_union)"
                log "recorded $what as set by this Job ($by): it has the value and description this Job gives it"
                continue
            elif [ -z "$old" ]; then
                log "left $what as it is: set by hand, not by this Job ($by doesn't change it; an entry in proxy.register.macros would)"
                continue
            elif [ "$old" != "$m_entry" ]; then
                log "left $what as it is: changed by hand since this Job set it ($by doesn't change it; an entry in proxy.register.macros would); no longer recorded"
                continue
            elif [ "${old##*:}" = "$(h16 "$(plain "$val")")" ]; then
                rec_new="$rec_new $old"
                continue
            elif [ "${old##*:}" = - ]; then
                # A secret this Job set (an entry of proxy.register.macros that is gone now): its
                # value can't be read back, so it may have been changed by hand since.
                log "NOTE: left the secret $what as it is: this Job set it (proxy.register.macros no longer has it), but a secret value can't be read back through the API to check that it is still the one this Job set, so $by doesn't change it. Delete it by hand (Data collection > Hosts > the host > Macros) to let $by set it; no longer recorded"
                continue
            fi
            # This Job's, unchanged since, with another value (an entry of
            # proxy.register.macros that is gone now): set as hideDiscoveredNodes wants it.
        fi
    fi
    { printf '{'
      if [ -n "$m_id" ]; then printf '"hostmacroid":"%s"' "$m_id"; else printf '"hostid":"%s","macro":%s' "$hostid" "$name"; fi
      if [ "$kind" = secret ]; then
          printf ',"value":"%s","type":1' "$(json_escape "$(cat "$val")")"
      else
          printf ',"value":%s,"type":0' "$val"
      fi
      [ -z "$desc" ] || printf ',"description":%s' "$desc"
      printf '}'; } > "$WORK/params"
    if [ -n "$m_id" ]; then
        call_file usermacro.update "$WORK/params"
        done_what=updated
    else
        call_file usermacro.create "$WORK/params"
        m_id=$(first_id hostmacroids)
        [ -n "$m_id" ] || die "usermacro.create returned no id"
        done_what=created
    fi
    macro_get "\"hostmacroids\":[\"$m_id\"]"
    [ -n "$m_id" ] || die "the $what is gone right after usermacro.$( [ "$done_what" = created ] && printf create || printf update)"
    rec_new="$rec_new $m_entry"
    # Recorded at once: a run that fails later still has this one in the record.
    [ "$m_entry" = "$old" ] || rec_save "$(rec_union)"
    log "$done_what $what ($by)"
done < "$WORK/macros"
rec_save "$rec_new"
set +f

log "done: proxy $PROXY_NAME and host $HOST_NAME"
