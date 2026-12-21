#!/bin/sh
# template-import: imports Zabbix templates over the JSON-RPC API (configuration.import) and
# links templates to existing hosts. Runs as a Helm post-install/post-upgrade Job from the pinned
# curl image, before proxy.register and the node agents' setup Job, against the in-cluster
# frontend's API or, in remote mode, the central server's (nodeAgent.autoregistration.apiUrl).
# Idempotent: every run imports the same files again (unchanged templates stay as they are) and
# links what isn't linked yet.
#
# In this order:
#   1. the built-in templates (kubernetesMonitoring.templates.enabled), ZBX_BUILTIN_FILES in
#      their order: "Kubernetes PVC usage by HTTP", then the wrapper "Kubernetes Cluster by HTTP
#      (extended)", which links it and Zabbix's "Kubernetes Cluster by HTTP". That one must be
#      in Zabbix already (it ships with it): the run fails, before it imports anything, when it
#      isn't. Each built-in file carries a revision (its template tag chart-template-revision, a
#      whole number the chart raises whenever it changes the file). A built-in whose copy in
#      Zabbix has a higher revision (imported by a newer chart: another cluster's release on the
#      same central server, or before a rollback) is skipped, with a log line: an older file
#      would delete the items the newer one added, with their history. An equal or lower
#      revision, or none, is imported;
#   2. the user's templates (templates.import), ZBX_USER_FILES. A file that links a template
#      that doesn't exist yet (another file of this list) is tried again after the others, in
#      passes, until a pass imports nothing more; the files left fail the run, with Zabbix's
#      reason for each;
#   3. the links (templates.link), ZBX_LINKS: lines "<host>\t<template>" (JSON strings). Every
#      host and template is looked up first: a missing one fails the run before anything is
#      linked. The templates are added to the host's (host.massadd): the ones it has stay. Hosts
#      are never created. The exception is the cluster's host in remote mode (ZBX_REGISTER_HOST,
#      k8s-<clusterName>), which the proxy register Job creates after this Job: its templates
#      (ZBX_REGISTER_LINKS, JSON strings, one per line) are only checked to exist here, after the
#      imports, and that Job links them.
# Import rules (IMPORT_RULES in zabbix-api.sh): create and update; items, discovery rules,
# triggers and graphs the file no longer has are deleted from the template; template links and
# templates are never deleted.
#
# Authentication as the node agents' setup Job: the API token (ZBX_API_TOKEN_FILE), or a single
# Admin login with the admin Secret's password (ZBX_ADMIN_PASSWORD_FILE). Secrets are read from
# files and never logged.
set -u
# No file name globbing: the lists below are split on blanks, never expanded as patterns.
set -f
umask 077

API=${ZBX_API_URL:?ZBX_API_URL is not set}
WORK=${ZBX_WORK_DIR:-/tmp}
PW_FILE=${ZBX_ADMIN_PASSWORD_FILE:-/run/secrets/zabbix-admin/password}
TOKEN_FILE=${ZBX_API_TOKEN_FILE:-}
TIMEOUT=${ZBX_IMPORT_TIMEOUT:-600}
DIR=${ZBX_TEMPLATE_DIR:-/opt/zabbix-templates}
BUILTIN=${ZBX_BUILTIN_FILES:-}   # file names under $DIR/builtin, one per line, in order
USER_FILES=${ZBX_USER_FILES:-}   # file names under $DIR/import, one per line
LINKS=${ZBX_LINKS:-}             # "<host JSON string>\t<template JSON string>" per line
REG_HOST=${ZBX_REGISTER_HOST:-}  # JSON string: the cluster's host (the register Job links it)
REG_LINKS=${ZBX_REGISTER_LINKS:-} # its templates, JSON strings, one per line
VENDOR='"Kubernetes Cluster by HTTP"'
TAB=$(printf '\t')
CA_FILE=${ZBX_API_CA_FILE:-}

LOG_NAME=template-import
# The API client shared by the chart's API scripts (files/zabbix-api.sh, in the same ConfigMap).
. "${ZBX_API_LIB:-$(dirname "$0")/zabbix-api.sh}"

trap api_cleanup EXIT
trap 'exit 1' TERM INT

api_check_ca
for f in $BUILTIN; do [ -r "$DIR/builtin/$f" ] || die "no template file $DIR/builtin/$f"; done
for f in $USER_FILES; do [ -r "$DIR/import/$f" ] || die "no template file $DIR/import/$f"; done

# --- 1. Wait for the API, authenticate ---
api_wait "waiting for the API at $API"
if [ -n "$TOKEN_FILE" ]; then
    api_token "$TOKEN_FILE" template.get '{"output":["templateid"],"limit":1}' \
        "nodeAgent.autoregistration.apiTokenSecret must hold an enabled, unexpired API token of a Super admin user."
else
    api_login "$PW_FILE"
fi

# --- 2. Checks, read only ---
if [ -n "$BUILTIN" ]; then
    # By its technical name only: a template merely named so (visible name) is another one.
    call template.get "{\"output\":[\"templateid\"],\"filter\":{\"host\":[$VENDOR]}}"
    [ -n "$(field templateid)" ] || die "the template $VENDOR is not in Zabbix at $API: import Kubernetes Cluster by HTTP first (Data collection > Templates > Import, the file templates/app/kubernetes_cluster_http/template_kubernetes_cluster.yaml of Zabbix 8.0; it ships with Zabbix, so it was deleted or renamed), or with templates.import. Nothing was imported."
fi
hostids=
if [ -n "$LINKS" ]; then
    printf '%s\n' "$LINKS" > "$WORK/links"
    missing=
    : > "$WORK/linkids"
    while IFS="$TAB" read -r host tpl; do
        [ -n "$host" ] || continue
        call host.get "{\"output\":[\"hostid\"],\"filter\":{\"host\":[$host]}}"
        hid=$(field hostid)
        [ -n "$hid" ] || { missing="$missing host $host;"; continue; }
        printf '%s\t%s\t%s\n' "$hid" "$tpl" "$host" >> "$WORK/linkids"
    done < "$WORK/links"
    [ -z "$missing" ] || die "templates.link:$missing not found in Zabbix (by host name, the technical one). The Job links templates to existing hosts only: create the host first, or fix the name. Nothing was imported or linked."
fi

# --- 3. Built-in templates, in order ---
# file_revision <file>: the template's chart-template-revision tag in a built-in file (the
# template's own tags, indented 8); file_template <file>: its technical name.
file_revision() {
    awk '/^        - tag: chart-template-revision$/ { getline; if (match($0, /[0-9]+/)) print substr($0, RSTART, RLENGTH); exit }' "$1"
}
file_template() { sed -n "s/^      template: '\\(.*\\)'\$/\\1/p" "$1" | head -n 1; }
for f in $BUILTIN; do
    rev=$(file_revision "$DIR/builtin/$f")
    name=$(file_template "$DIR/builtin/$f")
    [ -n "$rev" ] && [ -n "$name" ] || die "the built-in template file $f has no template name or chart-template-revision tag"
    call template.get "{\"output\":[\"templateid\"],\"filter\":{\"host\":[\"$(json_escape "$name")\"]},\"selectTags\":[\"tag\",\"value\"]}"
    have=$(sed -n 's/.*"tag":"chart-template-revision","value":"\([0-9][0-9]*\)".*/\1/p' "$WORK/reply" | head -n 1)
    if [ -n "$have" ] && [ "$have" -gt "$rev" ]; then
        log "skipped $f: \"$name\" in Zabbix has revision $have (chart-template-revision tag), newer than this chart's $rev (a newer chart imported it, e.g. another cluster's release on the same server): importing the older file would delete what the newer one added. Upgrade this release's chart to import it again."
        continue
    fi
    import_file "$DIR/builtin/$f" "$(import_format "$f")" || die "configuration.import of $f failed: $import_error"
    log "imported $f"
done

# --- 4. The user's templates, in passes ---
pending=$USER_FILES
failed=
while [ -n "$pending" ]; do
    next=
    done_any=
    : > "$WORK/errors"
    for f in $pending; do
        format=$(import_format "$f"); format=${format:-yaml}
        import_file "$DIR/import/$f" "$format"
        case $? in
            0) log "imported $f ($format)"; done_any=1 ;;
            3) next="$next $f"; printf '%s: %s\n' "$f" "$import_error" >> "$WORK/errors" ;;
            *) failed="$failed $f"; log "ERROR: configuration.import of $f failed: $import_error" ;;
        esac
    done
    [ -n "$next" ] || break
    if [ -z "$done_any" ]; then
        while IFS= read -r e; do log "ERROR: configuration.import of $e"; done < "$WORK/errors"
        failed="$failed$next"
        break
    fi
    log "trying again after the templates imported in this pass:$next"
    pending=$next
done
[ -z "$failed" ] || die "these templates (templates.import) were not imported:$failed (see above). Nothing was linked."

# --- 5. Links ---
# The cluster's host: the proxy register Job (after this one) creates it and links these; its
# templates must exist by now.
if [ -n "$REG_LINKS" ]; then
    printf '%s\n' "$REG_LINKS" > "$WORK/reglinks"
    missing=
    while IFS= read -r tpl; do
        [ -n "$tpl" ] || continue
        template_id "$tpl"
        [ -n "$id" ] || missing="$missing $tpl;"
    done < "$WORK/reglinks"
    [ -z "$missing" ] || die "templates.link: template(s)$missing for host $REG_HOST not found in Zabbix (by technical or visible name). Import them (templates.import, templates.folder) or fix the names. Nothing was linked."
    log "templates.link of host $REG_HOST (the cluster's host): linked by the proxy register Job, which runs after this one and creates the host"
fi
if [ -n "$LINKS" ]; then
    # Every template first, then the links.
    : > "$WORK/linkpairs"
    missing=
    while IFS="$TAB" read -r hid tpl host; do
        template_id "$tpl"
        [ -n "$id" ] || { missing="$missing $tpl;"; continue; }
        printf '%s\t%s\t%s\t%s\n' "$hid" "$id" "$tpl" "$host" >> "$WORK/linkpairs"
    done < "$WORK/linkids"
    [ -z "$missing" ] || die "templates.link: template(s)$missing not found in Zabbix (by technical or visible name). Import them (templates.import, templates.folder) or fix the names. Nothing was linked."
    while IFS="$TAB" read -r hid tid tpl host; do
        call host.get "{\"output\":[\"hostid\"],\"hostids\":[\"$hid\"],\"selectParentTemplates\":[\"templateid\"]}"
        if grep -q "\"templateid\":\"$tid\"" "$WORK/reply"; then
            log "host $host has template $tpl"
            continue
        fi
        rpc host.massadd "{\"hosts\":[{\"hostid\":\"$hid\"}],\"templates\":[{\"templateid\":\"$tid\"}]}"
        case $? in
            0) log "linked template $tpl to host $host" ;;
            2) die "host.massadd failed: no reply from $API: $(curl_error)" ;;
            *)
                err=$(api_error)
                case $err in
                    *'would be linked twice'*) die "cannot link template $tpl to host $host: $err. The host has a template linked directly that $tpl links too (e.g. \"Kubernetes Cluster by HTTP\" and \"Kubernetes Cluster by HTTP (extended)\"): unlink that one from the host WITHOUT clearing (Data collection > Hosts > the host > Templates: Unlink, not Unlink and clear; its items and their history stay), then run again (helm upgrade). README, Templates." ;;
                esac
                die "cannot link template $tpl to host $host: $err" ;;
        esac
    done < "$WORK/linkpairs"
fi

log "done"
