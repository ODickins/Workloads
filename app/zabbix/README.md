# zabbix

[← All workloads](../../README.md)

[Zabbix](https://www.zabbix.com) 8.0 LTS monitoring, from the official Alpine images, hardened to
the Kubernetes "restricted" Pod Security Standard: non-root, read-only root filesystem, no
capabilities.

- **Server** with its own **agent 2** next to it (so the default "Zabbix server" host works out
  of the box), and optionally the **Java gateway** (JMX) and an **SNMP trap receiver**.
- **Web frontend** (nginx + PHP-FPM) as its own Deployment, optionally behind an Ingress.
- **Database:** an external PostgreSQL, for example a [CloudNativePG](https://cloudnative-pg.io)
  cluster (just name its `<cluster>-app` Secret, or give a `postgresql://` connection string),
  with TLS; or a single bundled PostgreSQL managed by the chart.
- **No default login:** the frontend's `Admin` / `zabbix` is replaced with a generated (or your
  own) password on first start, before the frontend takes traffic.
- **Upgrade-ready:** an init container checks database access before the server starts, and is
  where steps for future upgrades plug in.
- **Node agents (opt-in):** `nodeAgent.enabled: true` runs agent 2 on every node (DaemonSet); each
  node registers itself and is monitored with the Linux template, without manual steps. It can
  also send to a remote Zabbix server. Needs a namespace that allows privileged pods (see
  [Node agents](#node-agents)).
- **Remote mode (opt-in):** `server.enabled: false` and `proxy.enabled: true` install only a
  Zabbix proxy (and optionally the node agents) in a cluster that a central Zabbix server
  elsewhere monitors: the proxy connects out, nothing connects in (see
  [Remote cluster](#remote-cluster)).
- **Kubernetes monitoring (opt-in):** `kubernetesMonitoring.enabled: true` gives Zabbix's
  "Kubernetes Cluster by HTTP" template the API access it needs (see
  [Kubernetes monitoring](#kubernetes-monitoring)).
- **SAML single sign-on (opt-in):** `web.saml` mounts the IdP certificate (and the SP key and
  certificate) from Secrets into the frontend; the rest is set up in the UI (see [SAML](#saml)).
- **Zabbix templates (opt-in):** imported over the Zabbix API by a hook Job (the chart's PVC
  usage templates, your own files, links to hosts) or from a mounted folder by a sidecar (see
  [Templates](#templates)).

| | |
|---|---|
| Chart | `oci://ghcr.io/odickins/workloads/charts/zabbix` |
| Images | Upstream, unmodified, pinned by tag and digest in [chart/values.yaml](chart/values.yaml): `zabbix/zabbix-server-pgsql`, `zabbix-web-nginx-pgsql`, `zabbix-agent2`, `zabbix-java-gateway`, `zabbix-snmptraps`, `zabbix-proxy-sqlite3` (`alpine-8.0.0`), `postgres:18-alpine`, `curlimages/curl` (hook Jobs, template-sync) |
| Versions | The chart's `appVersion` is the Zabbix version it deploys. Pin the chart with `--version`. |

This app builds no image of its own. The upstream images run under the restricted policy as they
are: what they write at start goes to `emptyDir` volumes (see [How it runs](#how-it-runs)).

## How it runs

| Pod | Workload | Containers |
|---|---|---|
| `<release>-zabbix-server` | `workload.kind` (Deployment, StatefulSet or Singleton), always 1 replica | init `db` (checks the database, runs upgrade hooks), init `agent-config`; `server`, `agent` (agent 2, 127.0.0.1:10050), `java-gateway` (optional, 127.0.0.1:10052), `snmptraps` (optional, 1162/udp, own Service `<release>-zabbix-snmptraps`) |
| `<release>-zabbix-web` | Deployment, `web.replicas` | init `db` (checks the database and the Admin password), init `web-config`; `web` (8080), `admin-password` |
| `<release>-zabbix-postgresql` | `workload.kind`, 1 replica (bundled mode only) | `postgresql` |
| `<release>-zabbix-node-agent` | DaemonSet, one pod per node (`nodeAgent.enabled` only) | init `agent-config`; `agent` (agent 2, active checks only, host network and PID namespace) |
| `<release>-zabbix-node-agent-setup` | Job, Helm post-install/post-upgrade hook (`nodeAgent` with the in-cluster server, or the proxy and `nodeAgent.autoregistration.apiUrl`) | `setup` (curl: configures Zabbix over its API) |
| `<release>-zabbix-proxy` | `workload.kind`, 1 replica (remote mode, `proxy.enabled` only) | `proxy` (zabbix-proxy-sqlite3, active mode, 10051) |
| `<release>-zabbix-proxy-register` | Job, Helm post-install/post-upgrade hook (`proxy.register.enabled` only) | `register` (curl: registers the proxy and the cluster's host on the central server) |

In remote mode (`server.enabled: false`) only the proxy, the node agents and their Jobs run: no
server, web frontend or database.

- **Server pod.** The agent, Java gateway and trap receiver only make sense next to the server:
  the default "Zabbix server" host polls an agent at `127.0.0.1:10050`, the server reaches the
  Java gateway at `127.0.0.1:10052`, and snmptrapd hands traps to the server through a shared
  file. They all talk over the pod's loopback, and only the trapper port (10051) and the trap
  port are reachable from outside the pod. Only one server may run against a database (the chart
  doesn't use Zabbix's HA mode), so the server pod has one replica and is replaced with
  `Recreate`; `workload.kind: Singleton` adds failover between nodes.
- **Web pod.** The frontend is stateless (sessions live in the database), so it is a separate
  Deployment you can scale and roll independently of the server. When a web pod stops (rollout,
  scale-down, drain), a preStop sleep of `web.preStopSleepSeconds` (20 s) keeps it serving while
  Endpoints, Ingress controllers and load balancers stop routing to it; only then do nginx and
  PHP-FPM get SIGTERM. It needs Kubernetes 1.30+ (the kubelet's built-in sleep action); set it
  to 0 to turn it off, and keep it below `terminationGracePeriodSeconds` (60 s).
- **Read-only images.** The server and frontend images' entrypoints render their configuration
  at start. The server's needs nothing writable but `/tmp`; the frontend and agent rewrite files
  in `/etc`, so init containers copy those directories to `emptyDir`s first.
- **Database settings.** The `db` init container (from the pinned `postgres` image, for `psql`)
  reads the connection from the Secret, writes it to an in-memory volume (password and user in
  0600 files the images read through `POSTGRES_*_FILE`), and the `server` and `web` containers
  load it at start. Nothing secret is in a ConfigMap or a command line.
- **Names.** Resource names are based on `<release>-zabbix` cut to 41 characters (so that
  `<name>-postgresql` stays a valid StatefulSet name). With `workload.kind: StatefulSet` the
  chart adds headless Services (`-server-headless`, `-postgresql-headless`) as the StatefulSets'
  `serviceName`.

## Example: CloudNativePG behind ingress-nginx with cert-manager

This example uses:

- **CloudNativePG** for the database: a 3-instance cluster `zabbix-db`, TLS verified with the
  cluster's CA.
- **ingress-nginx** with a cert-manager `ClusterIssuer` named `letsencrypt`.
- **Hostname** `zabbix.example.com` for the frontend.

### 1. Namespace

```powershell
kubectl create namespace zabbix
kubectl label namespace zabbix pod-security.kubernetes.io/enforce=restricted
```

### 2. Database (CloudNativePG)

`database.yaml`. Zabbix 8.0 supports PostgreSQL 15 to 18:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: zabbix-db
  namespace: zabbix
spec:
  instances: 3
  imageName: ghcr.io/cloudnative-pg/postgresql:18
  bootstrap:
    initdb:
      database: zabbix
      owner: zabbix
  storage:
    size: 50Gi                    # history and trends grow with the number of items
```

```powershell
kubectl apply -f database.yaml
```

CloudNativePG creates the Secret `zabbix-db-app` (keys `host`, `port`, `dbname`, `user`,
`password`, `uri`, ...) and the CA Secret `zabbix-db-ca`. The chart reads both directly.

### 3. Values

`values.yaml`. Everything else keeps the chart defaults (see [chart/values.yaml](chart/values.yaml)):

```yaml
database:
  mode: external
  external:
    existingSecret: zabbix-db-app     # CloudNativePG's app Secret: host, port, dbname, user, password
    tls:
      sslmode: verify-full            # encrypted, and the server's name checked against its certificate
      caSecret: zabbix-db-ca
      caKey: ca.crt

ingress:
  enabled: true
  className: nginx
  host: zabbix.example.com
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt
  tls:
    - secretName: zabbix-example-com-tls
      hosts: [zabbix.example.com]

web:
  timezone: Europe/London
  serverName: Production

networkPolicy:
  webFrom:                            # only the ingress controller reaches the frontend
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: ingress-nginx
  databaseTo:                         # the server and frontend may only reach the database pods
    - podSelector:                    # (a podSelector alone means: in the release's namespace)
        matchLabels:
          cnpg.io/cluster: zabbix-db
  serverEgress:                       # what the server monitors
    - ports:
        - { port: 10050, protocol: TCP }    # Zabbix agents (passive checks)
        - { port: 161, protocol: UDP }      # SNMP
        - { port: 443, protocol: TCP }      # HTTP agent items, webhooks
        - { port: 587, protocol: TCP }      # e-mail alerts
```

If CloudNativePG runs its own NetworkPolicies, allow ingress to the database pods from the
`zabbix` pods there too.

**Database in another namespace.** A Secret can only be mounted in its own namespace, so the
`<cluster>-app` Secret works only when the cluster runs in the release's namespace (as above).
For a cluster elsewhere, put a connection URI with the full service name into a Secret in the
`zabbix` namespace (`zabbix-db-rw.<namespace>.svc`, which is also in the certificate CloudNativePG
issues), copy the CA certificate (`<cluster>-ca`, key `ca.crt`) next to it, and allow the other
namespace in `databaseTo`:

```yaml
database:
  mode: external
  external:
    existingSecret: zabbix-db-uri     # uri: postgresql://zabbix:<password>@zabbix-db-rw.databases.svc:5432/zabbix
    format: uri
    tls:
      sslmode: verify-full
      caSecret: zabbix-db-ca          # copy of the cluster's <cluster>-ca Secret
networkPolicy:
  databaseTo:
    - namespaceSelector:              # namespaceSelector and podSelector in one entry: both must match
        matchLabels:
          kubernetes.io/metadata.name: databases
      podSelector:
        matchLabels:
          cnpg.io/cluster: zabbix-db
```

A connection string works as well, from a Secret of your own (key `uri`). Percent-encode special
characters in the user and database name; the password may contain `/ ? # @ :` unencoded (the
user information ends at the last `@`), and encoded control characters (`%00`-`%1F`, `%7F`) are
refused rather than silently dropped:

```powershell
kubectl -n zabbix create secret generic zabbix-db-uri `
  --from-literal=uri='postgresql://zabbix:<password>@db.example.net:5432/zabbix?sslmode=verify-full'
```

```yaml
database:
  mode: external
  external:
    existingSecret: zabbix-db-uri
    format: uri
    tls:
      caSecret: db-ca                 # sslmode comes from the URI; tls.sslmode overrides it
```

`sslmode: require` (encrypted, server certificate not checked) needs no CA. A client certificate
(`tls.clientCertSecret`, a `kubernetes.io/tls` Secret) works with every sslmode, also for
certificate-only authentication. The server and the frontend both use these settings: the chart
also hands them to libpq as `PGSSLMODE`, `PGSSLROOTCERT`, `PGSSLCERT` and `PGSSLKEY`, because the
frontend only passes its own TLS options when a CA is set.

### 4. Install or upgrade

The same command does both:

```powershell
helm upgrade --install zabbix oci://ghcr.io/odickins/workloads/charts/zabbix `
  --version 0.3.0 -n zabbix -f values.yaml
```

The first start creates the schema in the empty database (about a minute). The web pod becomes
ready once that is done and the Admin password is set. The notes printed after install show the
URLs and warn about risky settings, for example an Ingress without TLS.

### 5. Sign in

Open `https://zabbix.example.com` and sign in as `Admin`. The password was generated into the
`zabbix-admin` Secret:

```powershell
kubectl -n zabbix get secret zabbix-admin -o jsonpath='{.data.password}' |
  ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) }
```

Zabbix's default login `Admin` / `zabbix` does not work.

## Example: bundled database, run by the Singleton operator

For a small installation without a PostgreSQL operator, the chart runs one PostgreSQL 18 pod
with its data on a PersistentVolumeClaim and a generated password. Zabbix connects as its own
role (`database.bundled.username`), the owner of its database but not a superuser, so a flaw
in the frontend can't run programs in the database pod. The bootstrap superuser `postgres`
gets a random password at the first start that nobody keeps: use it locally
(`kubectl -n zabbix exec <pod> -- psql -U postgres`). With
`workload.kind: Singleton` the [Singleton operator](https://github.com/ODickins/SingletonOperator)
runs both the server and the database pod and moves them when a node fails:

```yaml
workload:
  kind: Singleton
  singleton:
    nodeLossRecovery:
      enabled: true
      timeoutSeconds: 60
  pvcRetentionWhenDeleted: Retain

database:
  mode: bundled
  bundled:
    persistence:
      size: 20Gi
      storageClassName: longhorn      # storage that can follow the pod to another node

ingress:
  enabled: true
  className: nginx
  host: zabbix.example.com
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt
  tls:
    - secretName: zabbix-example-com-tls
      hosts: [zabbix.example.com]
```

```powershell
helm upgrade --install zabbix oci://ghcr.io/odickins/workloads/charts/zabbix `
  --version 0.3.0 -n zabbix -f values.yaml
```

The database password is generated into the `zabbix-postgresql` Secret and kept across upgrades.

The database Singleton's one `spec.storage` entry is the claim `zabbix-postgresql-data` (or
`existingClaim`), mounted at `/var/lib/postgresql`; `persistence.*` and
`workload.pvcRetentionWhenDeleted` map onto it as described in the
[repo README](../../README.md#singleton-storage). The operator mounts a claim into every
container of the pod, and the database pod has only the `postgresql` container (the role
script runs inside it), so nothing else sees the data. The server Singleton has no storage.
For a new install on storage that supports it, `database.bundled.persistence.accessModes:
[ReadWriteOncePod]` also keeps any other pod (a debug pod, a backup job) off the claim.

With GitOps tools that render without cluster access (Argo CD, `helm template`), create the
Secrets yourself and set `database.bundled.existingSecret` and `admin.existingSecret`: otherwise
every render makes new passwords.

### Changing the database password

The PostgreSQL pod sets the Zabbix role's password from the Secret at every start (and creates
the role and database if they are missing). To rotate it, or after the Secret was lost and
generated again while the volume was kept (e.g. uninstall and reinstall), change the Secret,
then restart the database and, once it is ready, the Zabbix pods, which read the password at
start:

```powershell
kubectl -n zabbix rollout restart deployment zabbix-postgresql   # statefulset with workload.kind: StatefulSet
kubectl -n zabbix rollout status deployment zabbix-postgresql
kubectl -n zabbix rollout restart deployment zabbix-server zabbix-web
```

(With a Singleton: `kubectl -n zabbix delete pod -l app.kubernetes.io/instance=zabbix,app.kubernetes.io/component=postgresql`,
then the same for `server` and `web`.) Until then, server and web pods that start fail in their
`db` init container with "password authentication failed" and retry. The password is never in
the database log: the role script turns statement logging off for its session.

### Changing workload.kind

The kinds keep the bundled database on differently named claims: `zabbix-postgresql-data` for
Deployment and Singleton, `data-zabbix-postgresql-0` for StatefulSet. Switching between
StatefulSet and the others would start PostgreSQL on a new, empty volume, and Zabbix would create
a new schema there, so the chart refuses the upgrade when it finds the other kind's claim.

To move the data along with `database.bundled.persistence.existingClaim`, **stop the old
database and server first and wait until their pods are gone**. Helm creates the new workload
before it deletes the old one, so otherwise two PostgreSQL servers can run on the same data at
once (on one node a ReadWriteOnce volume doesn't prevent that), which corrupts it. The chart
refuses an `existingClaim` upgrade while the old workload would still run a pod, while any
database pod of the release that the new workload doesn't own still exists (terminating ones
included), while the old StatefulSet would delete its claims (`whenDeleted: Delete`), and while
the claim is owned by a Singleton (`pvcRetentionWhenDeleted: Delete`) that the upgrade deletes.
Back up first (see Backups).

Every switch below ends with the same wait before the upgrade:

```powershell
kubectl -n zabbix wait --for=delete pod -l app.kubernetes.io/instance=zabbix,app.kubernetes.io/component=postgresql --timeout=10m
kubectl -n zabbix wait --for=delete pod -l app.kubernetes.io/instance=zabbix,app.kubernetes.io/component=server --timeout=10m
```

- **StatefulSet → Deployment or Singleton:** stop both, wait (above), then upgrade:
  ```powershell
  kubectl -n zabbix scale statefulset zabbix-postgresql zabbix-server --replicas=0
  # ...wait as above...
  helm upgrade zabbix oci://ghcr.io/odickins/workloads/charts/zabbix --version 0.3.0 -n zabbix -f values.yaml `
    --set workload.kind=Deployment --set database.bundled.persistence.existingClaim=data-zabbix-postgresql-0
  ```
  Keep `existingClaim` set from then on. (For a Singleton, the claim must also be labelled for
  it, as below.)
- **Singleton → Deployment:** the Deployment would create `zabbix-postgresql-data`, which the
  Singleton already made, so use it as `existingClaim`. Suspend both Singletons (the operator
  then stops their pods and keeps the claims), wait (above), then upgrade with
  `workload.kind: Deployment` and `existingClaim: zabbix-postgresql-data`; Helm then deletes the
  Singletons (with `pvcRetentionWhenDeleted: Retain`, the default, the claim stays):
  ```powershell
  kubectl -n zabbix patch singleton zabbix-postgresql zabbix-server --type merge -p '{"spec":{"suspend":true}}'
  ```
  With `pvcRetentionWhenDeleted: Delete` the claim is owned by the Singleton
  (`retainOnDelete: false`) and would be deleted with it, so the chart refuses the switch. Upgrade
  once more with `workload.kind: Singleton` and `pvcRetentionWhenDeleted: Retain` first; the
  operator then removes the owner reference (this prints nothing once it has):
  ```powershell
  kubectl -n zabbix get pvc zabbix-postgresql-data -o jsonpath='{.metadata.ownerReferences}'
  ```
- **Deployment → Singleton:** both use `zabbix-postgresql-data`, so no `existingClaim` is
  needed. Upgrade with `workload.kind: Singleton`; Helm deletes the Deployment but keeps the
  claim (`resource-policy: keep`). The Singleton operator only mounts a claim labelled for it, so
  the new database pod waits (`ClaimNameConflict`) until you label it, **after** the old pod is
  gone (wait as above, then):
  ```powershell
  kubectl -n zabbix label pvc zabbix-postgresql-data odickins.github.io/singleton=zabbix-postgresql
  ```
- **Deployment or Singleton → StatefulSet:** dump the database, install with the new kind, and
  restore (see Backups); StatefulSets always create their own claims.

**Don't use `helm rollback`, `--atomic` or `--rollback-on-failure` across a `workload.kind`
change:** a rollback re-applies the stored manifests without these checks, and creates the old
workload before it deletes the new one. As a last line of defence the database container takes
an exclusive lock on its volume before PostgreSQL starts (`.zabbix-postgres.lock` next to
`PGDATA`), so a second database pod on the same node and claim waits ("another PostgreSQL holds
this volume") instead of starting, but the rollback then hangs until the other pod is gone. To
go back, follow the steps above in the other direction.

These checks use `helm lookup`, so renders without cluster access (Argo CD, `helm template`)
can't make them: follow the steps above by hand there. The bundled database's Deployment always
uses the `Recreate` strategy, so a normal upgrade never runs two database pods.

**Interrupted first start.** The database container marks the volume when it initialises a new
database (`.zabbix-initdb-started` next to `PGDATA`, holding the new cluster's system
identifier) and when that is complete, with the Zabbix role and database created
(`.zabbix-initdb-complete`). If the first start is interrupted (pod killed, node lost, the
server refusing `database.bundled.args`), the next start logs it, empties `PGDATA` and
initialises again, but only if `PGDATA` holds no cluster yet or the very cluster that start
made (same system identifier; if it was killed before the identifier was recorded, a cluster
whose identifier says it was made within five minutes after that start began). Any other cluster is left alone and the container stops with an
error. So **delete `.zabbix-initdb-started` before you restore files into `PGDATA`** on such a
volume, and keep the database stopped while you copy: a start in the middle of the copy, before
`global/pg_control` is there, would empty the partly restored files (the backup itself is not
touched). Once the copy is complete the start refuses, safely; delete the marker then to have the
cluster used. If you set `POSTGRES_INITDB_WALDIR` (WAL outside `PGDATA`), empty that directory
too after an interrupted first start. A
non-empty `PGDATA` without these marks is used if it holds a complete database cluster (data
from an older chart version, a restore or an `existingClaim`); otherwise the container stops
with an error and leaves the files alone, since the chart didn't create them. `PGDATA` must be
a directory below `/var/lib/postgresql` (the image's default is `/var/lib/postgresql/18/docker`).

## Agents, proxies and SNMP

- **Agents and proxies** connect to the trapper port on the `zabbix-server` Service (10051).
  Inside the cluster that is `zabbix-server.zabbix.svc:10051`. To reach it from outside, set
  `server.service.type: LoadBalancer` (or NodePort) and protect agents and proxies with PSK or
  certificates (configured per host or proxy in the UI): the protocol is unencrypted otherwise.
  Limit who may connect with `networkPolicy.trapperFrom`.
- **Passive checks** go from the server to agents on port 10050: allowed by the default
  `networkPolicy.serverEgress`. Add the ports your other checks and alerts use.
- **SNMP traps:** `snmptraps.enabled: true` adds the receiver and its own Service,
  `zabbix-snmptraps` (UDP `snmptraps.service.port`, 162), so traps can be exposed with
  `snmptraps.service.type: LoadBalancer` without exposing the trapper port
  (`externalTrafficPolicy: Local` keeps the senders' addresses, which Zabbix matches to hosts).
  It accepts traps from anyone that reaches it: limit with `networkPolicy.snmptrapsFrom`. The
  trap file is on an in-memory volume (`snmptraps.sizeLimit`, 64Mi, counted against the
  container's memory limit) and is not rotated: once it is full, new traps are lost until the
  server pod restarts.
- **Cluster nodes:** see [Node agents](#node-agents).
- **The cluster itself** (Kubernetes API, kube-state-metrics, node-exporter): see
  [Kubernetes monitoring](#kubernetes-monitoring).
- **Other clusters:** install this chart there in remote mode; its proxy connects to this
  server's trapper (see [Remote cluster](#remote-cluster)).
- **JMX:** `javaGateway.enabled: true`. Add your JMX ports to `networkPolicy.serverEgress`.
- **ICMP:** pings work without capabilities: the pod copies `fping` to a plain file and sets the
  safe sysctl `net.ipv4.ping_group_range`. NetworkPolicy can't describe ICMP, so whether pings
  leave the pod depends on the CNI plugin. `server.icmpPing: false` turns this off.

## Node agents

`nodeAgent.enabled: true` (off by default) adds the DaemonSet `<release>-zabbix-node-agent`:
zabbix-agent2 (the same pinned image as the server's agent) on every node, so each node shows up
in Zabbix as a monitored host with no manual steps:

1. Each agent starts with the node's name as its Zabbix host name (`spec.nodeName`) and the
   host metadata `nodeAgent.hostMetadata` (`k8s-node`), and connects to the trapper of the
   `zabbix-server` Service (active checks only: the agents open no port, so nothing connects to
   them).
2. Zabbix's autoregistration adds the host (with the node's InternalIP as its agent interface). The setup Job (a Helm post-install/post-upgrade hook,
   see below) made the autoregistration action `k8s node agents (<release>)`: host metadata
   contains `nodeAgent.hostMetadata` → add the host, add it to `nodeAgent.hostGroup`
   (`Kubernetes nodes`) and link `nodeAgent.templates` (`Linux by Zabbix agent active`).
3. Data arrives within a minute or two. (Zabbix also puts every host it adds by autoregistration
   into its group for discovered hosts, "Discovered hosts" by default: Administration > General >
   Other.)

```yaml
nodeAgent:
  enabled: true
  nodeCidrs: [10.0.0.0/24]          # your nodes' addresses (needed with networkPolicy.enabled)
```

```powershell
kubectl label namespace zabbix pod-security.kubernetes.io/enforce=privileged --overwrite
helm upgrade --install zabbix oci://ghcr.io/odickins/workloads/charts/zabbix `
  --version 0.3.0 -n zabbix -f values.yaml --timeout 15m
```

### Pod Security: a deliberate exception

To see the node rather than their container, the agents use the host's network namespace
(`hostNetwork`: the node's interfaces and traffic, its host name), the host's PID namespace
(`hostPID`: all the node's processes) and a read-only `hostPath` mount of the host's `/` at
`/host`. The Pod Security levels "restricted" **and "baseline"** forbid all three, so **with
`nodeAgent.enabled` the release namespace must allow privileged pods**
(`pod-security.kubernetes.io/enforce=privileged`, or no label). This is a deliberate exception to
the repo's restricted convention, for the node agents only; it is why `nodeAgent` is off by
default. In a restricted namespace the DaemonSet is created but makes no pods (its events say
why).

Within that, the agent keeps the least privileges it needs: it runs as a non-root user and group
of its own (`nodeAgent.podSecurityContext`, 10050/10050; not the Zabbix pods' 1997/1995, see
below), with a read-only root filesystem, all capabilities dropped (none added), no
privilege escalation, the `RuntimeDefault` seccomp profile and no service account token. It is
not `privileged`. The host mount is read-only and uses `mountPropagation: HostToContainer` (as
node-exporter does): mounts made or removed on the node after the agent started show up and go
away in the agent's view too. Without it the agent's mount namespace would keep a private copy of
every node mount from its start (other pods' volumes, their network namespaces), and the node
couldn't release those until the agent restarted: deleted pods' network namespaces would leak and
CSI block volumes couldn't be unstaged ("device busy"). Kubernetes allows `recursiveReadOnly`
only without propagation, so the read-only flag covers the mount of `/` itself; submounts (e.g.
`/host/dev/shm`, a tmpfs `/host/tmp`) keep their own flags, and the agent's non-root user can
write where any non-root user of the node may. Every other pod of the chart, the setup Job
included, stays restricted-compliant.

### Who can read the nodes, and what they can reach

The agent runs whatever item keys Zabbix asks of it, with the node's view. Anyone who may edit
items or templates of these hosts in Zabbix (or the templates linked to them) can therefore:

- **read files:** every file of the node that is readable by any user (under `/host`), and the
  command lines of all its processes (`hostPID`, e.g. `proc.get`), which may include secrets
  passed as arguments;
- **read other processes with the agent's own user and group:** the kernel lets a process read
  `/proc/<pid>/environ` and reach `/proc/<pid>/root/...` (that process's whole filesystem: its
  mounted Secrets, configuration files) of any process whose real, effective and saved uid **and**
  gid all equal its own, without any capability. With `hostPID` that is every such process of the
  node, in any pod. Processes of other users stay closed (their environment, root and open files;
  supplementary groups such as `fsGroup` don't count). This is why the agents run with a user and
  group of their own, `nodeAgent.podSecurityContext` (10050/10050): with the Zabbix image's user
  (1997/1995) they could read the database and Admin passwords out of the server and web pods.
  The render fails if the ids are missing, 0, or the same as `podSecurityContext` or
  `postgresqlPodSecurityContext`, and if the chart-wide container `securityContext` sets
  `runAsUser` or `runAsGroup` (it applies to the agent's containers too and would override these
  ids; set ids per pod instead). **The pair must be unique in the whole cluster**: any other
  workload that runs as 10050/10050 (or what you set) would be exposed the same way; pick other
  ids if one does;
- **read the agents' PSK:** the agent itself must read its PSK file
  (`/run/secrets/zabbix-node-agent/psk`), so `vfs.file.contents` on that path returns it. With
  `nodeAgent.psk.enabled` every node host gets the same key (the autoregistration PSK is copied
  to each host Zabbix registers), so whoever reads it can send data as, or register, any node
  host. Treat the right to edit items of these hosts as access to the PSK;
- **connect from the node's network** (`hostNetwork`): keys that connect to an address given in
  the key (`web.page.get`, `net.tcp.port`, `net.tcp.service`, `net.dns.record`, the database
  plugins, ...) would
  reach what the node reaches, not what a pod reaches: the cloud's instance metadata service
  (`169.254.169.254`, with the node's cloud credentials; an IMDSv2 hop limit doesn't stop
  host-network pods), services listening on the node only (`127.0.0.1`), and pods or
  endpoints that let nodes in. `nodeAgent.denyKeys` refuses those keys by default (the agent's
  `DenyKey`, below).

So limit who has write access to these hosts and their templates in Zabbix. On the agent side:

`nodeAgent.denyKeys` lists item key patterns the agents refuse (they report "Unsupported item
key"). The default covers the keys that connect elsewhere: `web.page.*` (HTTP requests, the page
is returned), `web.certificate.get`, `net.tcp.port`, `net.tcp.service*`, `net.udp.service*`,
`net.dns*` (`net.dns`, `net.dns.record`, `net.dns.perf`, `net.dns.get`: DNS queries to the
server given in the key, e.g. `net.dns.perf[169.254.169.254,x]`), `zabbix.stats`, and the agent 2
plugins that take a URI (`redis.*`, `memcached.*`, `mysql.*`, `pgsql.*`, `mongodb.*`, `mssql.*`,
`oracle.*`, `ceph.*`, `mqtt.get`, `modbus.get`, `ember.get`). A `key[*]` pattern doesn't match
the key without parameters, so the keys that also run without them have the bare key as a
second pattern: `zabbix.stats` (Zabbix's own statistics from `127.0.0.1:10051`), `ember.get`,
`redis.*`, `memcached.*`, `mysql.*`, `pgsql.*`, `mongodb.*`, `mssql.*`, `oracle.*` and `ceph.*`
(localhost or the plugin's default URI). The others fail without parameters and have only the
`key[*]` pattern. None of them is used by "Linux by Zabbix agent active" (checked against its
items, discovery rules and item prototypes in Zabbix 8.0.0). `system.run` stays refused, as the agent does by default. Add patterns to the list, or set
`[]` to refuse nothing more than `system.run`:

```yaml
nodeAgent:
  denyKeys:
    - web.page.*[*]
    # ... the defaults you keep, then your own:
    - vfs.dir.get[*]
```

The chart passes them as `ZBX_DENYKEY_0`, `ZBX_DENYKEY_1`, ... in list order (the agent 2 image
wants numbered variables without gaps; `ZBX_DENYKEY` alone is refused), so they can't be set in
`nodeAgent.extraEnv` (the render fails if it has `ZBX_DENYKEY` or `ZBX_DENYKEY_<n>`).
`ZBX_ALLOWKEY_<n>` and `ZBX_DENYKEY_REGEXP_<n>` can go there. File reads can't be refused in a
reliable way: the template reads `vfs.file.contents[/sys/block/<dev>/stat]`, and a path pattern
such as `vfs.file.contents[/proc/*]` is passed by `vfs.file.contents[/sys/../proc/1/environ]`
or by adding a second parameter. What the agent can read is limited by its user and group and
the read-only host mount instead.

### What the agent sees (Linux template)

Agent 2 reads `/proc` and `/sys` at fixed paths: it has no setting to read them, or the
filesystem list, from another root. So:

| Template items | On the node agent |
|---|---|
| CPU, memory, swap, load, uptime, boot time (`/proc/stat`, `/proc/meminfo`, ...) | The node's: these files are not per container. |
| Processes (`proc.num`, ...) | The node's: `hostPID` shows every process. |
| Network interfaces (`net.if.*`), host name | The node's: `hostNetwork`. |
| Block devices (`vfs.dev.*`: `/proc/diskstats`, `/sys/block`) | The node's. |
| Filesystems (`vfs.fs.*`, discovery) | The node's filesystems under `/host` (`/host`, `/host/boot`, ...): their names have the `/host` prefix. The discovery also lists a few of the container's own mounts that the kubelet bind-mounts from the node's disk (`/etc/hosts`, `/etc/hostname`, `/etc/resolv.conf`): they show the size of the node's kubelet filesystem. The container's root (overlay) and its in-memory volumes are skipped by the template's filters. Filesystems mounted on the node later show up at the next discovery (mount propagation). Mounts the agent's non-root user can't reach (e.g. other pods' volumes under `/var/lib/kubelet/pods`: `/var/lib/kubelet` is root's with mode 0700 on common setups, `pods` 0750) are not listed; others may be: see the filter below. |
| Operating system (`system.sw.os.get`), installed packages, `vfs.file.*[/etc/passwd]` | **The container's** (Alpine), not the node's: they read files at fixed paths in `/etc`. The kernel version (`system.sw.os`, from `/proc/version`) is the node's. For your own items use the node's files under `/host`, e.g. `vfs.file.cksum[/host/etc/passwd,sha256]`. |
| Logged-in users (`system.users.num`) | 0 (the container's utmp). |

The non-root agent can't read files only root may read (under `/host`), nor the
`/proc/<pid>/` details of processes of other users (environment, root, open files): items that
need them become "not supported". It can read those of processes with its own user and group,
hence the dedicated ids (above).

#### Filesystem discovery filter

The template's filter `{$VFS.FS.FSNAME.NOT_MATCHES}` (default `^(/dev|/sys|/run|/proc|.+/shm$)`)
doesn't know the `/host` prefix: the discovery can pick up the kubelet's bind mounts
(`/etc/hosts`, `/etc/hostname`, `/etc/resolv.conf`, also under `/host/etc` where the node itself
runs in a container, as with kind), and volumes the agent can reach under
`/host/var/lib/kubelet/...` (CSI and other pod volumes). The setup Job can't fix this for you:
an autoregistration action can't set macros on the hosts it adds, a global macro has no effect
(the template's own value of the macro takes precedence over a global one), and the chart
doesn't change the stock template. Set it as a **host macro** on the node hosts:

```text
{$VFS.FS.FSNAME.NOT_MATCHES} = ^(/dev|/sys|/run|/proc|.+/shm$|(/host)?/etc/(hosts|hostname|resolv\.conf)$|/host/(dev|sys|proc|run)(/|$)|/host/var/lib/(kubelet|containerd|docker)/)
```

Data collection > Hosts, filter on the group `Kubernetes nodes`, select all, Mass update >
Macros > Add (or `usermacro.create` with each `hostid` over the API). It applies to those hosts
only; nodes that join later register without it, so add it to them too (filesystems
already discovered are removed by a later discovery, once the rule's "Delete lost resources"
period has passed). The node's own filesystems (`/host`, `/host/boot`, `/host/var/lib/kubelet`
when it is its own filesystem, ...) stay.

### PSK

With `nodeAgent.psk.enabled: true` (default) the agents encrypt their connection with a
pre-shared key: identity and a 32-byte key are generated once into the Secret
`<release>-zabbix-node-agent-psk` (keys `identity` and `psk`; kept across upgrades and on
uninstall, like the other generated Secrets), or taken from `nodeAgent.psk.existingSecret`. The
agent reads the identity and the key from files of that Secret (`ZBX_TLSPSKIDENTITY` is set from
the identity file at start, `ZBX_TLSPSKFILE` points at the key); trailing line breaks of the
identity are dropped, by the agents and the setup Job alike, so a Secret made from a file with a
final newline still matches.

The agents read the PSK only when they start. A new generated key (e.g. after you deleted the
Secret) changes the pod template's `checksum/psk` annotation, so the agents restart with it. With
`existingSecret` the checksum comes from the Secret as `helm upgrade` finds it (lookup; with
tools that render without cluster access there is none): after changing that Secret, run
`helm upgrade` or restart the agents
(`kubectl -n zabbix rollout restart daemonset/zabbix-node-agent`).

**The setup Job sets this as Zabbix's autoregistration PSK, a global Zabbix setting**
(Administration > General > Autoregistration): every agent that autoregisters with PSK must use
that one identity and key. It adds "PSK" to the accepted connections and leaves "No encryption"
as it is (on by default, for other agents); untick it in the UI if every agent uses PSK, the
Job won't turn it back on. Zabbix copies the PSK to each host it registers: if you change the
key later, update the hosts already registered (Mass update > Encryption) or delete them so they
register again. `nodeAgent.psk.enabled: false` makes the agents connect unencrypted (the Job
then makes sure "No encryption" is accepted: anyone who reaches the trapper can then register a
host without a key).

Zabbix's API doesn't return the autoregistration PSK (`autoregistration.get` only returns
`tls_accept`; `tls_psk_identity` and `tls_psk` are write-only). So the Job records the PSK it set
in the global macro **`{$K8S.NODE.AUTOREG.PSK.IDENTITY}`** (Administration > Macros): the
identity as its value, and the **SHA-256 of the key** (of its hex digits in lowercase) in its
description, as `sha256:<64 hex digits>`, never the key itself. On every later run it **refuses,
before it changes anything, to set a PSK that differs from the recorded one**: another identity,
or the same identity with another key. The Job fails and its log says which (both identities;
never a key or hash). That happens when two releases with different PSKs register node agents on
one server (e.g. this server's own node agents with their generated key, and a remote cluster
with its `existingSecret`): each upgrade would otherwise overwrite the other's PSK and lock out
its new nodes. Give every such release the same `nodeAgent.psk.existingSecret` (same identity
and key). If a PSK is no longer used anywhere, delete the macro and run the Job again
(`helm upgrade`); the next run records the new one.

**A PSK the server has but no macro records** (set by hand, or by something else) is refused
too: replacing it would lock out the agents that use it. If it is the PSK of this release's
Secret anyway, or nothing uses it any more, either

- set `nodeAgent.autoregistration.takeOverPsk: true`: the Job replaces it with this release's
  and records it (once the macro exists the value has no effect, so it may stay), or
- create the macro by hand with this release's identity and key hash, which says "this is the
  PSK of that Secret"; the Job then finds it matching and sets the same PSK:

  ```powershell
  $s = kubectl -n zabbix get secret zabbix-autoreg-psk -o json | ConvertFrom-Json
  $identity = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s.data.identity)).TrimEnd("`r", "`n")
  $key = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s.data.psk)).Trim().ToLowerInvariant()
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($key))).ToLowerInvariant()
  # Administration > Macros: macro {$K8S.NODE.AUTOREG.PSK.IDENTITY}, value $identity,
  # description "sha256:$hash" (or usermacro.createglobal over the API)
  "value: $identity`ndescription: sha256:$hash"
  ```

A server without an autoregistration PSK (the default: only "No encryption" accepted) needs
neither: the first run sets this release's and records it.

**Rotating the key.** To change the shared PSK on purpose, create the new Secret (a new key, and
a new identity if you like: Zabbix refuses one identity with two keys on hosts it registered),
then upgrade **one** release that registers node agents on that server with it and
`nodeAgent.autoregistration.rotatePsk: true`: its Job replaces the recorded PSK and the server's
with the new one (the notes warn while the value is set). Remove `rotatePsk` again, and upgrade
every other release with the new Secret (their Jobs then match the record). Until an agent has
the new key it can't register new nodes; hosts registered before keep the PSK Zabbix copied to
them (Mass update > Encryption to change it). Don't leave `rotatePsk` on: every upgrade of that
release would then overwrite whatever another release set.

**Two releases at once.** The macro is also a lock: a Job that finds no macro creates it
(Zabbix allows one global macro of a name) before it changes anything else, so when two clusters
are installed at the same time with different PSKs, exactly one records its PSK and the other
fails without having changed anything (its log says another run recorded a PSK after it had
read it). With the same PSK both go on. Right before it writes the autoregistration settings
(at the end), a Job reads the macro again: if another release rotated the PSK meanwhile, it fails
instead of writing the old PSK back (its host group and action are set by then; run it again
with the new Secret), and it adds the accepted connections to the settings as they are then, not
as it read them at the start.

### The setup Job

`<release>-zabbix-node-agent-setup` runs after every install and upgrade, from the pinned
`curlimages/curl` image (no shell tools beyond busybox; `files/node-agent-setup.sh`). It waits
for the frontend's API through the `zabbix-web` Service (`nodeAgent.setup.timeoutSeconds`,
600: on a new install the schema and the Admin password come first), authenticates (an API token, or one Admin login, below), then:

- creates the host group `nodeAgent.hostGroup` if it is missing;
- looks up `nodeAgent.templates` by name (technical or visible) and fails, naming them, if one
  is missing;
- creates the action `k8s node agents (<release>)`, or updates it in place (its condition and
  operations; if you disabled it in the UI it stays disabled). **The action belongs to the
  chart: every run sets its condition and operations back to the chart's values, so changes
  you make to them in the UI are lost at the next `helm upgrade`.** For more operations (e.g.
  setting the inventory mode, more templates by another condition, a notification), create an
  autoregistration action of your own next to it; change the chart's through `nodeAgent.*`;
- sets the autoregistration PSK (above).

Every check comes first (the recorded PSK, the templates, that the action is this release's),
so a Job that fails one of them has changed nothing in Zabbix. An action of that name with a
"Proxy" condition belongs to a remote cluster (see [Remote cluster](#node-agents-in-a-remote-cluster)):
the Job refuses to take it over.

**Give Helm more time than the Job.** The Job runs for at most `activeDeadlineSeconds`
(`timeoutSeconds` + 300 s for the calls: 900 s, 15 minutes, by default). Helm waits for a hook
Job for at most `--timeout`, **5 minutes by default**, and when that runs out first it marks the
release failed although the Job goes on (and may still succeed; with `--atomic` Helm rolls the
release back in the meantime). So install and upgrade with `--timeout 15m` (or more than the
Job's limit if you raise `timeoutSeconds`).

Running it again changes nothing that is already right: no second group or action. It never
logs the password, the API token, the API session or the key, and logs its session out. A
failed Job is kept for its log (`kubectl -n zabbix logs job/zabbix-node-agent-setup`) until the
next run, or for a day (`ttlSecondsAfterFinished: 86400`; Helm doesn't delete hook resources on
`helm uninstall`, so a failed Job left behind goes after that day). It is retried up to
`nodeAgent.setup.backoffLimit` (2; 0 to 3, the render fails otherwise) times, each attempt with
one login, so a wrong admin Secret fails at most 4 logins in one run: below the 5 failed logins
in a row after which Zabbix blocks Admin's logins for a while (`login_block`, 30 seconds by
default). Zabbix counts failed logins across runs, though, until one succeeds: with the default
2 retries a second run with the wrong Secret (the next `helm upgrade`, 3 + 3 logins) gets Admin
blocked, also for you in the UI. Fix the Secret, or use an API token, after the first failed
run. A network error is
reported with curl's message, not as a refused password. `nodeAgent.setup.enabled: false`
leaves the Job out: then set up the action yourself, as for a remote server.

**Credentials.** By default the Job signs in as Admin with the admin Secret, so **the Secret
must hold Admin's current password**: if you change it in the UI, put the new one in the Secret
as well, or every later `helm upgrade` fails in this hook (the release is marked failed). The
recommended way is an API token, which the Job sends instead (no login, no logout, no admin
Secret needed):

1. In Zabbix, Users > API tokens > Create API token, for a user with the Super admin role (e.g.
   Admin; the Job changes the global autoregistration settings, which only a Super admin may).
   Set no expiry, or renew it in time.
2. Store it in a Secret in the release namespace and point the chart at it:

```powershell
$token = Read-Host 'API token' -MaskInput
kubectl -n zabbix create secret generic zabbix-api-token --from-literal=token=$token
```

```yaml
nodeAgent:
  autoregistration:
    apiTokenSecret: { name: zabbix-api-token, key: token }
```

The Job needs `nodeAgent.autoregistration.apiTokenSecret`, `admin.setPassword` or
`admin.existingSecret` (the render fails otherwise).

### NetworkPolicy and the node addresses

The agents use the host network, so their connections to the trapper come from the nodes'
addresses, which no `podSelector` matches. With `networkPolicy.enabled` (default) the chart lets
`nodeAgent.nodeCidrs` in to the trapper port (an `ipBlock` per CIDR) and **fails without them**.
Traffic from a pod's own node is always allowed (Kubernetes NetworkPolicy semantics), so the
agent next to the server pod gets through even without them; the agents on other nodes need
them as soon as `networkPolicy.trapperFrom` restricts the trapper (with the default `[]` it is
open to all, and the rule only keeps the nodes in once you restrict it). Use the range(s) your
nodes' InternalIPs are in:

```powershell
kubectl get nodes -o custom-columns=NAME:.metadata.name,IP:.status.addresses[0].address
```

CNI plugins differ in the source address of node-to-pod traffic: with Calico in IPIP or VXLAN
mode it is the node's tunnel address (from the pod CIDR), so add the pod CIDR (or the tunnel
addresses); Cilium doesn't match `ipBlock` to nodes unless `policy-cidr-match-mode: nodes` is
set (otherwise allow the `remote-node`/`host` entities with a CiliumNetworkPolicy). The setup
Job gets its own policy (nothing in; the frontend's API and DNS out), and the frontend lets it in
on 8080. NetworkPolicies don't apply to the agents themselves (host network), so their egress
isn't limited by the chart.

### Remote Zabbix server

To send the nodes' data straight to another Zabbix server, set `nodeAgent.serverActive` (its
trapper, `host:port`, several comma separated). (With a proxy in this cluster, remote mode, the
agents send to the proxy instead: see [Remote cluster](#remote-cluster).) Then **the
authentication must be chosen explicitly**, or the render fails:

```yaml
nodeAgent:
  enabled: true
  serverActive: zabbix.example.net:10051
  psk:
    enabled: true
    existingSecret: zabbix-node-psk     # keys identity and psk: the remote server's autoregistration PSK
```

```powershell
kubectl -n zabbix create secret generic zabbix-node-psk `
  --from-literal=identity=<identity> --from-literal=psk=<64 hex digits>
```

or `psk.enabled: false` for unencrypted connections, a deliberate choice (the notes warn about
it). A generated key would never match the remote server's, so `psk.enabled: true` without
`existingSecret` is refused.

In this mode the chart doesn't configure any Zabbix (no setup Job) and `nodeCidrs` isn't
needed. On the remote server, set up:

- **Autoregistration PSK** (Administration > General > Autoregistration): "PSK" accepted, with the
  same identity and key as the Secret (with `psk.enabled: false`: "No encryption" accepted, which
  lets anyone who reaches that server's trapper register hosts without a key);
- **host group** (e.g. `Kubernetes nodes`) and the **templates** (e.g. Linux by Zabbix agent active);
- **an autoregistration action** (Alerts > Actions > Autoregistration actions): condition "Host
  metadata contains `k8s-node`" (`nodeAgent.hostMetadata`), operations "Add host", "Add to host
  group" and "Link templates".

The remote server's trapper must be reachable from the nodes (their addresses, not pod
addresses), through any firewall in between.

### Removed nodes

Autoregistration never deletes hosts: a node that leaves the cluster stays in Zabbix, its agent
"not available" (the template's trigger fires) with its history. The chart doesn't clean up on
its own: deleting hosts automatically is destructive (history goes with them), a node that is
only unreachable for a while would be deleted too, and a recurring job would keep the Admin
credentials in a pod around the clock. Disable or delete them yourself, by hand in the UI
(Data collection > Hosts, group `Kubernetes nodes`) or with the API, for example every node host
whose agent hasn't been in touch (`active_available` 2 = not available):

```powershell
$api = 'https://zabbix.example.com/api_jsonrpc.php'
$password = Read-Host 'Admin password' -MaskInput
function Invoke-Zabbix($Method, $Params, $Token) {
    $h = @{}; if ($Token) { $h.Authorization = "Bearer $Token" }
    (Invoke-RestMethod $api -Method Post -ContentType 'application/json-rpc' -Headers $h `
        -Body (@{ jsonrpc = '2.0'; method = $Method; params = $Params; id = 1 } | ConvertTo-Json -Depth 5)).result
}
$token = Invoke-Zabbix 'user.login' @{ username = 'Admin'; password = $password }
$group = (Invoke-Zabbix 'hostgroup.get' @{ filter = @{ name = @('Kubernetes nodes') } } $token).groupid
$nodes = kubectl get nodes -o jsonpath='{.items[*].metadata.name}'
$gone = Invoke-Zabbix 'host.get' @{ groupids = @($group); output = @('hostid', 'host', 'active_available') } $token |
    Where-Object { $_.active_available -eq '2' -and $_.host -notin ($nodes -split ' ') }
$gone | Format-Table host
# Disable them (status 1), or delete them with host.delete (their history is lost):
foreach ($h in $gone) { Invoke-Zabbix 'host.update' @{ hostid = $h.hostid; status = 1 } $token | Out-Null }
Invoke-Zabbix 'user.logout' @() $token | Out-Null
```

### Values

| Value | Default | |
|---|---|---|
| `nodeAgent.enabled` | `false` | The DaemonSet, its PSK Secret and the setup Job. Needs a namespace that allows privileged pods. |
| `nodeAgent.serverActive` | `""` | Empty: this release's server, `<release>-zabbix-server.<namespace>.svc:<server.service.port>`. Else a remote server (`host:port`, comma separated): no setup Job, the auth must be explicit. |
| `nodeAgent.hostMetadata` | `k8s-node` | Sent by the agents at registration; the action matches hosts whose metadata contains it (with `clusterName`: `<hostMetadata> <clusterName>`, matched exactly). |
| `nodeAgent.hostGroup` | `Kubernetes nodes` | Host group for the nodes (created when missing). |
| `nodeAgent.templates` | `[Linux by Zabbix agent active]` | Linked to every node, by name. `[]` = none. |
| `nodeAgent.psk.enabled` | `true` | Encrypt with a PSK. Remote server: `true` needs `existingSecret`; `false` = unencrypted. |
| `nodeAgent.psk.existingSecret` | `""` | Secret with keys `identity` and `psk` (32-512 hex digits). Empty: generated and kept (in-cluster server only). |
| `nodeAgent.nodeCidrs` | `[]` | Node address ranges let in to the trapper. Required with `networkPolicy.enabled` and the in-cluster server. Each must be a network address (`10.0.0.0/24`, not `10.0.0.5/24`) or one `/32` (`/128`) per node. |
| `nodeAgent.autoregistration.apiTokenSecret` | `{name: "", key: token}` | Secret with an API token of a Super admin for the setup Job (recommended). Empty name: the Job signs in as Admin with the admin Secret. |
| `nodeAgent.autoregistration.takeOverPsk` | `false` | `true`: replace an autoregistration PSK that no `{$K8S.NODE.AUTOREG.PSK.IDENTITY}` macro records (refused otherwise). See [PSK](#psk). |
| `nodeAgent.autoregistration.rotatePsk` | `false` | `true`: replace the recorded autoregistration PSK (another identity or key) with this release's. For one upgrade only, see [PSK](#psk). |
| `clusterName` | `""` | Full mode: set on a central server that remote clusters register node agents on; the agents then send `<hostMetadata> <clusterName>` and the action matches exactly that. |
| `nodeAgent.setup.enabled` | `true` | The setup Job (in-cluster server only). Kept for a day when it fails (`ttlSecondsAfterFinished`). |
| `nodeAgent.setup.timeoutSeconds` | `600` | How long the Job waits for the API. The Job's limit is this + 300 s (+ 120 s instead with the central API): give Helm a longer `--timeout`. |
| `nodeAgent.setup.backoffLimit` | `2` | Retries of a failed Job, 0 to 3 (one Admin login each; failed logins add up across runs, see above). |
| `nodeAgent.setup.resources` | 10m/16Mi, limits 200m/64Mi | The Job's container. |
| `nodeAgent.tolerations` | `[{operator: Exists}]` | Every node, control plane included. |
| `nodeAgent.nodeSelector`, `nodeAgent.affinity` | `{}` | Which nodes get an agent (the top-level `nodeSelector`, `tolerations` and `affinity` are for the server and web pods). |
| `nodeAgent.priorityClassName` | `""` | e.g. `system-node-critical`. |
| `nodeAgent.denyKeys` | keys that connect elsewhere (`web.page.*[*]`, `net.tcp.port[*]`, `net.dns*[*]`, `zabbix.stats`, plugins, ...) | Item key patterns the agents refuse (`ZBX_DENYKEY_<n>`). `[]` = none but `system.run`. |
| `nodeAgent.extraEnv` | `[]` | More agent settings (`ZBX_*` variables of the agent 2 image), e.g. `ZBX_REFRESHACTIVECHECKS`. Not `ZBX_DENYKEY`/`ZBX_DENYKEY_<n>` (use `denyKeys`). |
| `nodeAgent.resources` | 10m/32Mi, limits 500m/256Mi | The agent container, and its init container that copies `/etc/zabbix`. |
| `nodeAgent.podSecurityContext` | 10050/10050 (user, group, fsGroup), non-root, `RuntimeDefault` | The agents' own ids: must differ from the other pods' and be unused in the cluster (see above). |
| `image.curl` | `curlimages/curl:8.23.0`, pinned by digest | Image of the setup Job. |

The agents' Zabbix settings come from the agent 2 image's variables: `ZBX_HOSTNAME`,
`ZBX_METADATA`, `ZBX_HOSTINTERFACE` (the node's InternalIP), `ZBX_SERVER_HOST` (its ServerActive: the image has no `ZBX_SERVER_ACTIVE`),
`ZBX_PASSIVE_ALLOW=false` / `ZBX_ACTIVE_ALLOW=true` (no listening port, no passive `Server`),
`ZBX_TLSCONNECT` / `ZBX_TLSACCEPT=psk`, `ZBX_TLSPSKIDENTITY` (from the identity file, set by the
container's command), `ZBX_TLSPSKFILE`, `ZBX_DENYKEY_0`... (`denyKeys`). The liveness probe asks the agent over its control socket
(`zabbix_agent2 -R metrics`), which needs no port.

## Kubernetes monitoring

Zabbix 8.0's template **Kubernetes Cluster by HTTP** monitors a cluster from whoever monitors its
host (the server, or a proxy): it calls `{$KUBE.API.URL}` (`https://kubernetes.default.svc`)
with the token in `{$KUBE.API.TOKEN}`, lists `/api/v1/endpoints` to find kube-state-metrics and
then scrapes **that pod's IP** on 8080, reads each kubelet's `/metrics/resource` through
`/api/v1/nodes/<node>/proxy/`, checks `/livez` and `/readyz`, and discovers the nodes as hosts
(template Kubernetes Node by HTTP) that scrape node-exporter on `<node InternalIP>:9100`. Only
something inside the cluster reaches all of that: the server in full mode, the proxy in remote
mode.

> **Warning:** the template sends the token to whatever Endpoints object in any namespace is
> named `<something>kube-state-metrics`: on a cluster where others may create Services, set
> `kubernetesMonitoring.stateMetricsPeers` (and the other peers), consider `nodeProxy: false`, and
> read [The token and the kube-state-metrics endpoint](#the-token-and-the-kube-state-metrics-endpoint).

`kubernetesMonitoring.enabled: true` (full and remote mode) adds what the template needs from
Kubernetes, and nothing more:

- the ServiceAccount `<release>-zabbix-kubernetes` (`automountServiceAccountToken: false`: no
  pod runs as it) and its long-lived token in the Secret `<release>-zabbix-kubernetes-token`
  (`kubernetes.io/service-account-token`);
- the ClusterRole and ClusterRoleBinding `<namespace>-<release>-zabbix-kubernetes` with exactly
  `list endpoints`, `list nodes` (for the PVC usage template, [Templates](#templates)), `get
  nodes/proxy` and `get` on the non-resource URLs `/livez` and `/readyz`.
  **`nodes/proxy` is close to node-level access**: it reaches every kubelet's API through the API
  server (on some Kubernetes versions a `get` there is enough for more than metrics, such as
  exec over WebSocket). `kubernetesMonitoring.nodeProxy: false` leaves it out, and with it the
  kubelet's resource metrics. Treat the token like a cluster credential: only Zabbix
  administrators should be able to read the host's macros;
- with `networkPolicy.enabled`, egress to 443 and 6443 (the API server: after the Service's DNAT
  the destination is the control plane's address on 6443), 8080 (kube-state-metrics) and 9100
  (node-exporter) for the server (full mode, next to `networkPolicy.serverEgress`) or the proxy
  (remote mode, `proxy.egress`), to any address unless narrowed with the peers below.

With `server.enabled: false` and no proxy (`kubernetesMonitoring` alone) the chart only adds the
ServiceAccount, token and RBAC: for a proxy that runs in this cluster from elsewhere (another
release, another chart). A server or proxy outside the cluster can't use it fully: it reaches at
most the API server (with `{$KUBE.API.URL}` set to an address it can reach), never the pod and
node addresses of kube-state-metrics and node-exporter.

The token reaches Zabbix as a host macro, not as a mounted token: read it with

```powershell
kubectl -n zabbix get secret zabbix-kubernetes-token -o jsonpath='{.data.token}' |
  ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) }
```

and create the cluster's host (Data collection > Hosts; monitored by the server, or in remote mode
by the proxy) with the template linked and these host macros (in remote mode `proxy.register`
does all of this):

| Macro | Value |
|---|---|
| `{$KUBE.API.URL}` | `https://kubernetes.default.svc` |
| `{$KUBE.API.TOKEN}` | the token, type **Secret text** |
| `{$HTTP.TLS.VERIFY:"Kubernetes Cluster"}` | `none`: kube-state-metrics is plain HTTP, and the template refuses `http://` with verification on (this also leaves the API server's certificate unverified, as the template has no CA setting) |
| `{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` | `.*` **with `nodeAgent`** (see below) |

**With `nodeAgent`, every node appears twice** unless you set that last macro: the template's
"Node discovery" rule creates a host "Node <name>" per node (from its host prototype; its items
read node-exporter on `:9100`, "not supported" without it), and the node agents create their own
hosts by autoregistration. The rule's filter requires the node name **not** to match
`{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` (default `CHANGE_IF_NEEDED`), so `.*` on the cluster's host
stops it: no node hosts are discovered (the cluster-level node items, such as "Node count",
stay). The chart never creates the cluster's host in full mode, so set the macro there yourself
(Data collection > Hosts > the host > Macros), or with the API:

```json
{"jsonrpc":"2.0","method":"usermacro.create","id":1,
 "params":{"hostid":"<the cluster host's id>","macro":"{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}","value":".*"}}
```

Node hosts discovered before are deleted by Zabbix once the rule no longer finds them, after
the rule's "Delete lost resources" period (7 days for this rule), or delete them by hand. In
remote mode `proxy.register.hideDiscoveredNodes` sets the macro
([Registering on the central server](#registering-on-the-central-server)).

**Prerequisites this chart doesn't install:** kube-state-metrics (any Service whose name ends in
`kube-state-metrics` **after a prefix**, such as `monitoring-kube-state-metrics`: the template
matches `(.+)kube-state-metrics$`, so a Service named just `kube-state-metrics`, the upstream
chart's default with release name `kube-state-metrics`, is not found; set its
`fullnameOverride`. It needs a port named `http`, or 8080) and node-exporter on every node (port
9100 on the node's address, e.g. the prometheus-node-exporter chart with `hostNetwork`). Without
kube-state-metrics, the items that depend on "Get state metrics" (the kubelet's resource
metrics among them) are not supported ("Cannot get state metrics endpoints") and nothing is
discovered, nodes included; without node-exporter the discovered node hosts get no data. Only
the API server's health items (`/livez`, `/readyz`) work without either.
Install them from their upstream charts or manifests, pinned, in the same cluster.

### The token and the kube-state-metrics endpoint

**Read this before enabling it on a cluster shared with people you don't trust with the
cluster.** The template's "Get state metrics" item finds kube-state-metrics by listing
`/api/v1/endpoints` in **all namespaces** and taking the **last** Endpoints object whose name
matches `(.+)kube-state-metrics$`, then sends a request with `Authorization: Bearer
{$KUBE.API.TOKEN}` to that object's address and port, over plain HTTP (or HTTPS without
verification, with the port named `https`). Anyone who may create a Service (with a selector on
their own pod) or an Endpoints object named, say, `x-kube-state-metrics` in their own namespace
receives the token, and with it `list endpoints` cluster-wide and, with `nodeProxy`, `get
nodes/proxy` on every node. Zabbix 8.0's "Kubernetes Cluster by HTTP" has **no macro to pin that
endpoint's name or namespace** (only the older template "Kubernetes cluster state by HTTP" has
`{$KUBE.STATE.ENDPOINT.NAME}`, and it matches the name in any namespace too). What the chart
offers:

- **Egress peers** (with `networkPolicy.enabled`): `kubernetesMonitoring.stateMetricsPeers`
  (8080), `nodeExporterPeers` (9100) and `apiServerPeers` (443/6443) become the `to:` of those
  rules for the server (full mode) and the proxy, so the token can only be sent to the real
  kube-state-metrics pods. Default `[]`: any address, so it works out of the box; the notes warn
  while `stateMetricsPeers` is empty.

  ```yaml
  kubernetesMonitoring:
    enabled: true
    stateMetricsPeers:
      - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: monitoring } }
        podSelector: { matchLabels: { app.kubernetes.io/name: kube-state-metrics } }
    nodeExporterPeers:
      - ipBlock: { cidr: 10.0.0.0/24 }       # node-exporter uses the host network: the node CIDRs
    apiServerPeers:
      - ipBlock: { cidr: 10.0.0.10/32 }      # the control plane nodes (after the Service's DNAT)
  ```

  The endpoint's **port is the attacker's choice too**, so every other port the pod may reach
  anywhere is a way out as well: in full mode `networkPolicy.serverEgress` (its default lets
  10050/TCP out to any address), in remote mode `proxy.serverEgress` (the central server's port)
  and `proxy.egress`. Give those peers too, or the narrowing above can be sidestepped. With
  `proxy.egress` set, the proxy's default rules (these peers included) are replaced: put the peers
  in your rules (the render refuses the peers next to `proxy.egress`). In remote mode the
  template-sync container (`templates.folder`) runs in the proxy pod and adds a rule to the
  central server's API: by default that API's port (443 for `https://`) to any address, which
  would undo these peers. So with any of the peers set (and `networkPolicy.enabled`), the render
  refuses `templates.folder` unless `nodeAgent.autoregistration.apiEgress` narrows that rule to
  the central API's address (every rule with a non-empty `to`), e.g.
  `[{ to: [{ ipBlock: { cidr: 192.0.2.10/32 } }], ports: [{ port: 443, protocol: TCP }] }]`.
- **`kubernetesMonitoring.nodeProxy: false`** on multi-tenant clusters: a leaked token then only
  lists endpoints and reads `/livez` and `/readyz` (no kubelet resource metrics).
- **Deny the names outside kube-state-metrics' namespace** with an admission policy, which closes
  this whatever the network allows. For example (Kubernetes 1.30+; adjust the namespace):

  ```yaml
  apiVersion: admissionregistration.k8s.io/v1
  kind: ValidatingAdmissionPolicy
  metadata:
    name: kube-state-metrics-names
  spec:
    failurePolicy: Fail
    matchConstraints:
      resourceRules:
        - apiGroups: [""]
          apiVersions: [v1]
          operations: [CREATE, UPDATE]
          resources: [services, endpoints]
    validations:
      - expression: >-
          !object.metadata.name.endsWith('kube-state-metrics') ||
          request.namespace == 'monitoring'
        message: names ending in kube-state-metrics are reserved for the monitoring namespace
  ---
  apiVersion: admissionregistration.k8s.io/v1
  kind: ValidatingAdmissionPolicyBinding
  metadata:
    name: kube-state-metrics-names
  spec:
    policyName: kube-state-metrics-names
    validationActions: [Deny]
  ```

## Templates

"Templates" here are **Zabbix templates** (items, triggers and discovery rules that Zabbix links
to hosts), not Helm templates. Zabbix has no file-based provisioning for them: the chart imports
them over the Zabbix API (`configuration.import`), in two ways:

- a **Job** (`<release>-zabbix-template-import`, a post-install/post-upgrade hook that runs
  before `proxy.register` and the node agents' setup Job) imports the built-in templates
  (`kubernetesMonitoring.templates.enabled`) and `templates.import`, then links
  `templates.link`;
- a **template-sync container** imports every template file of a mounted folder
  (`templates.folder`): [Templates from a folder](#templates-from-a-folder).

Both need a Zabbix API: in full mode this release's frontend (`http://<release>-zabbix-web:<port>`
inside the cluster), in remote mode the central server's (`nodeAgent.autoregistration.apiUrl`
with `apiTokenSecret`). They authenticate like the node agents' setup Job: with
`nodeAgent.autoregistration.apiTokenSecret` (an API token of a Super admin; recommended), or in
full mode by signing in as Admin with the admin Secret's password. Without an API (remote mode
without `apiUrl`) the Job isn't rendered and the notes list what to import by hand
(Data collection > Templates > Import); `templates.folder` is refused there.

**Without an API token, mind Admin's lockout.** Zabbix blocks Admin's logins for a while
(`login_block`, 30 s by default) after 5 failed logins in a row, counted across runs and
containers until one succeeds, and that blocks you in the UI too. With a wrong admin Secret
(e.g. Admin's password changed in the UI), each attempt of the template import Job fails one
login: 1 + `templates.job.backoffLimit` (1 + 2 = 3 attempts by default) per `helm upgrade`, plus those of the
node agents' setup Job (1 + `nodeAgent.setup.backoffLimit`) in the same upgrade, and one per
start of the template-sync container (it then waits for the Secret to change). One upgrade with
both Jobs is enough to block Admin. Fix the Secret after the first failed run, or better, give
them an API token (`nodeAgent.autoregistration.apiTokenSecret`): a refused token doesn't count
against Admin.

Every import uses the same rules: templates, items, discovery rules, triggers, graphs, web
scenarios, value maps and template dashboards are created and updated; **items, discovery rules,
triggers and graphs that a file no longer has are deleted from its template** (so a file is the
whole truth about its template); templates, template groups and template links are never
deleted. Importing an unchanged file changes nothing, and history is kept across updates (items
are matched by their key). The Job runs after every install and upgrade; a change to what it
imports (`checksum/templates`) also shows in `helm diff`.

### PVC usage (kubernetesMonitoring.templates)

Zabbix's "Kubernetes Cluster by HTTP" knows a PersistentVolumeClaim's requested size and phase
(from kube-state-metrics), not how full it is. `kubernetesMonitoring.templates.enabled: true`
imports two templates from the chart (`files/zabbix-templates/`):

- **Kubernetes PVC usage by HTTP**: a script item lists the nodes (`list nodes`, added to the
  ClusterRole) and reads each kubelet's `/stats/summary` through the API server (`get
  nodes/proxy`, so it needs `kubernetesMonitoring.nodeProxy: true`; the render fails
  otherwise), and discovers every claim mounted by a running pod. Per claim: capacity,
  available, used, free % and free inodes %, with triggers for free space below
  `{$KUBE.PVC.PFREE.WARN}` (20 %) and `{$KUBE.PVC.PFREE.CRIT}` (10 %), inodes below
  `{$KUBE.PVC.INODES.PFREE.CRIT}` (10 %), and "full within `{$KUBE.PVC.FULL.TIMELEFT}`" (24h,
  extrapolated from the last 6 hours, once it has 10 values). The macros take the context `<namespace>/<claim>`, e.g.
  `{$KUBE.PVC.PFREE.WARN:"monitoring/data-prometheus-0"}` = 5, and
  `{$KUBE.PVC.FILTER.NAMESPACE.MATCHES}` / `NOT_MATCHES` and `{$KUBE.PVC.FILTER.PVC.MATCHES}` /
  `NOT_MATCHES` filter the discovery. A node whose stats can't be read is reported by its own
  trigger, and the other nodes' claims are still updated. It uses the host macros of
  "Kubernetes Cluster by HTTP" (`{$KUBE.API.URL}`, `{$KUBE.API.TOKEN}`,
  `{$HTTP.TLS.VERIFY:"Kubernetes Cluster"}`), so it needs nothing more on the cluster's host.
  Only volume plugins that report stats are seen: most CSI drivers, `emptyDir` and `local`
  PersistentVolumes do; `hostPath` volumes don't, so neither do claims of provisioners that
  make hostPath PersistentVolumes, such as Rancher's local-path-provisioner (kind's and k3s's
  default `local-path` StorageClass). "Will be full" compares the growth with the space the
  claim's processes can fill (used + available: the capacity less what the filesystem
  reserves, e.g. ext4's 5 % for root), from the discovery (`{#USABLE}`, rounded down to MiB).
  The discovery's preprocessing keeps only namespace, claim, node and usable space, and
  discards an unchanged list for up to an hour (`DISCARD_UNCHANGED_HEARTBEAT`): it is processed
  when a claim appears, goes or moves, and at least hourly, not every minute. A claim no longer
  seen is disabled after an hour and deleted after 7 days, counted when the discovery is
  processed (so up to an hour later). The script item's
  timeout is `{$KUBE.PVC.TIMEOUT}` (30s; one run reads every node: raise it for many nodes).
  The template also defines `{$KUBE.API.URL}`, `{$KUBE.API.TOKEN}`, `{$KUBE.HTTP.PROXY}` and
  `{$HTTP.TLS.VERIFY}`, so it works on a host without the vendor template; next to it, the
  vendor template's defaults usually win (Zabbix takes the template with the lowest id): set
  them on the host.
- **Kubernetes Cluster by HTTP (extended)** (technical name `Kubernetes Cluster by HTTP
  extended`: Zabbix doesn't allow parentheses there): a wrapper with no items of its own that
  links "Kubernetes Cluster by HTTP" and "Kubernetes PVC usage by HTTP". **Link this one to the
  cluster's host** instead of the vendor template.

"Kubernetes Cluster by HTTP" itself ships with Zabbix and must be there: the Job fails before it
imports anything otherwise ("import Kubernetes Cluster by HTTP first"). The chart's templates are
the truth: edits made to them in the frontend are overwritten by the next upgrade. Change a
threshold with a host macro, or link your own template next to them.

**Several clusters, one central server (remote mode).** The built-in templates are shared: every
cluster's Job imports them into the same central server, and an import deletes the items,
triggers and discovery rules its file doesn't have (with their history on every host). So each
built-in file carries a revision, the template tag `chart-template-revision` (a whole number
that the chart raises whenever it changes the file), and the Job skips a built-in whose copy in
Zabbix has a higher revision, with a log line (`skipped kubernetes_pvc_usage.yaml: ... has
revision 3 ..., newer than this chart's 2`); an equal or lower revision is imported. The newest
chart version among the clusters owns the built-ins: an older cluster doesn't undo what a newer
one imported, and its hosts get the newer template. Keep the clusters roughly in step (a newer
template may need what a newer chart sets, e.g. RBAC), and upgrade the older ones when a
template changes. The same applies in full mode, e.g. after a `helm rollback` to an earlier
chart version: the newer templates stay until the chart catches up.

**Moving a host to the wrapper.** Zabbix refuses to link the wrapper to a host that has
"Kubernetes Cluster by HTTP" directly ("Cannot link template ... because its parent template
... would be linked twice"). In remote mode `proxy.register` does the move itself (with
`kubernetesMonitoring.templates.enabled` it links the wrapper, and replaces the vendor template
on a host that has it, in one `host.update`: the items, discovered hosts and their history are
kept). Elsewhere, by hand: on the host, **Unlink** (not "Unlink and clear") "Kubernetes Cluster
by HTTP", then link "Kubernetes Cluster by HTTP (extended)" in the same edit, and Update. The
items stay on the host when unlinked and are taken over by the wrapper's when it is linked
(matched by key), so their history is kept; "Unlink and clear" would delete them and their
history. A cluster host that has "Kubernetes Cluster by HTTP" only through another template
(one of yours that links it) can't get the wrapper as well (Zabbix would link the vendor
template twice): `proxy.register` leaves it as it is and logs a warning (`WARNING: host ...
has template "Kubernetes Cluster by HTTP" through another template it links ...`). Link
"Kubernetes PVC usage by HTTP" to it with `templates.link`, or replace your template on the host
by the wrapper (Unlink, not "Unlink and clear") and run again. Or let `templates.link` link the
wrapper once the vendor template is unlinked:

```yaml
kubernetesMonitoring:
  enabled: true
  templates:
    enabled: true
templates:
  link:
    k8s-prod: ["Kubernetes Cluster by HTTP (extended)"]
```

**Turning the built-in templates off again.** With `kubernetesMonitoring.templates.enabled:
false` the templates stay in Zabbix (templates are never deleted), and `proxy.register` links
"Kubernetes Cluster by HTTP" again. Zabbix would refuse that next to the wrapper (which links
it), so `proxy.register` moves the cluster's host back in one `host.update`: the wrapper is
replaced by "Kubernetes Cluster by HTTP", without clearing, so the vendor items, discovered
hosts and their history are kept (logged as `moved host ... back to "Kubernetes Cluster by
HTTP"`). The PVC usage items stay on the host, unlinked, with their history: delete them on the
host when you don't want them. Later runs change nothing. A host that has the vendor template
through another template (one of yours) is left as it is, with a log line. Hosts linked by
`templates.link` are never changed back: unlink the wrapper there yourself (without clearing),
then link "Kubernetes Cluster by HTTP".

### Your own templates (templates.import, templates.link)

`templates.import` maps a file name to the file's content: a Zabbix 8.0 template export (Data
collection > Templates > Export), YAML by default, XML or JSON with a `.xml` or `.json` name.
They are imported after the built-ins, in name order and in passes: a file that links a
template of another file is tried again after that one. Each file goes into its own ConfigMap
(Kubernetes allows 1 MiB each), and every value is stored in the Helm release (1 MiB in all,
compressed): for many or large files use a folder instead.

```powershell
helm upgrade --install zabbix ./chart -n zabbix --reuse-values --timeout 15m `
  --set-file 'templates.import.my_app\.yaml=./zabbix/my_app.yaml'
```

`templates.link` adds templates to **existing** hosts (technical host name -> template names,
technical or visible), after the imports: the host's other templates stay, and an already linked
one is left alone. A missing host or template fails the Job before anything is linked; hosts are
never created.

The exception is the cluster's host `k8s-<clusterName>` in remote mode with `proxy.register`
and `kubernetesMonitoring`: the register Job creates it, and it runs after the template import
Job, so on a first install the host doesn't exist yet when the import Job runs. Its
`templates.link` entries are therefore linked by the register Job, right after it has created
(or updated) the host, the same way (added; one the host has already, directly or through
another template, is left as it is). One of them that links `proxy.register.template` ("Kubernetes
Cluster by HTTP"; e.g. your own template that wraps it) brings that template: the register Job
then doesn't link it directly, not even on a new host, and doesn't move the host between the
vendor template and the wrapper. The chart's wrapper there needs
`kubernetesMonitoring.templates.enabled: true`: with the built-ins off the render fails, as the
register Job would link "Kubernetes Cluster by HTTP" next to it. The import Job only checks, after its imports, that those
templates exist. Links to every other host are still checked before anything is imported, and a
missing host still fails the import Job. For example, with `clusterName: prod`:

```yaml
templates:
  link:
    k8s-prod: ["My cluster checks"]   # linked by the register Job, also on the first install
```

The Job waits for the API for `templates.job.timeoutSeconds` (600: on a new install the schema
and the Admin password come first). Its limit (`activeDeadlineSeconds`) is that + 300 s with
this release's frontend (full mode), or + 120 s with the central API (remote mode): 900 s or
720 s by default. Helm waits for the hook at most `--timeout` (5 minutes by default): give it
more than the Job's limit, as above. Its log says what it did:

```powershell
kubectl -n zabbix logs job/zabbix-template-import
```

A failed Job is kept for a day (its name is reused, so the next upgrade replaces it); the
release is marked failed, and the next `helm upgrade` runs it again.

### Templates from a folder

`templates.folder` imports every template file in a folder that the chart mounts into a
**template-sync** container: in full mode next to the server (through the web Service's API),
in remote mode next to the proxy (the central API). Never in the web pods, which may run several
replicas. It reads the `*.yaml`, `*.yml`, `*.xml` and `*.json` files directly in the folder (in
name order and in passes, as above), and skips other files, subfolders and names that start with
`.` (such as the `..data` link of a ConfigMap volume). It imports them all when the pod starts
and, with `rescanInterval` set, every that many seconds the files whose content changed (by
SHA-256; unchanged files cost no API call). A file that fails is logged and tried again (after
30 s, doubling up to 10 minutes; a refused Admin password is not tried again until the Secret
changes): the container never exits on its own, so the server or proxy is never restarted or
made unready by a bad template. Turning it on adds the container and restarts the server (or
proxy) pod once; with it off, the pod is exactly as before.

From a **ConfigMap** made from a directory (at most 1 MiB for all files together; the kubelet
delivers an edited ConfigMap to the pod within a minute or two, which `rescanInterval` picks up
without a restart):

```powershell
kubectl -n zabbix create configmap zabbix-templates --from-file=./zabbix/templates/
# later: replace it with the directory's new content
kubectl -n zabbix create configmap zabbix-templates --from-file=./zabbix/templates/ `
  --dry-run=client -o yaml | kubectl apply -f -
```

```yaml
templates:
  folder:
    enabled: true
    volume:
      configMap:
        name: zabbix-templates
    rescanInterval: 120
```

From a **PersistentVolumeClaim**, for more than 1 MiB or files written by something else (a
git-sync Job, `kubectl cp` into a pod that mounts it read-write). In full mode with
`ReadWriteOnce` the claim must be on the server's node; `ReadWriteMany` or `ReadOnlyMany`
avoid that:

```yaml
templates:
  folder:
    enabled: true
    volume:
      persistentVolumeClaim:
        claimName: zabbix-templates
        readOnly: true
    subPath: zabbix/templates      # a folder in the claim
    rescanInterval: 300
```

`volume` is a volume source and is rendered as given (`projected` combines several
ConfigMaps). As the pod runs under the "restricted" Pod Security Standard, only the volume
types it allows are accepted: `configMap`, `secret`, `persistentVolumeClaim`, `projected`,
`emptyDir`, `downwardAPI`, `csi` and `ephemeral`; the render fails on others such as `hostPath`
(for files on a node, use a `local` or `hostPath` PersistentVolume and its claim). The files must be readable by the pod's user or group (1997/1995). `subPath` is
read through the volume's mount, not a `subPath` mount, so ConfigMap updates still arrive.
`templates.folder.resources` sizes the container (5m/16Mi, limits 200m/128Mi). Its log:

```powershell
kubectl -n zabbix logs deploy/zabbix-server -c template-sync    # remote mode: the proxy's pod
```

With `networkPolicy.enabled`, the server (full mode) may reach the web pods on 8080 and the web
pods accept it; in remote mode the proxy gets the central API's egress rule
(`nodeAgent.autoregistration.apiEgress`). With `kubernetesMonitoring.apiServerPeers`,
`stateMetricsPeers` or `nodeExporterPeers` set, the render fails unless `apiEgress` is set and
every one of its rules has a non-empty `to` (a rule without one allows its ports to any address,
which would undo those peers; Kubernetes monitoring, above).

**Don't give the same template to the Job and the folder.** `templates.import` (and the
built-ins) and `templates.folder` import independently, possibly at the same time (an upgrade
that also restarts the server pod). Two imports of a new template at once can both create it, or
its items, twice. Keep each template in one place: the Job's values, or the folder. The Job's
`templates.link` may name templates from the folder: they must be there by the time the Job
runs (it fails otherwise, and the next upgrade tries again).

### Values (templates)

| Value | Default | |
|---|---|---|
| `kubernetesMonitoring.templates.enabled` | `false` | Import "Kubernetes PVC usage by HTTP" and "Kubernetes Cluster by HTTP (extended)" (needs `kubernetesMonitoring.nodeProxy` and an API). With `proxy.register`, the wrapper is linked to the cluster's host instead of the vendor template. |
| `templates.import` | `{}` | File name -> template file content (YAML; XML or JSON by `.xml`/`.json`), imported by the Job. |
| `templates.link` | `{}` | Existing host -> template names, linked by the Job after the imports. The cluster's host `k8s-<clusterName>` (remote mode with `proxy.register` and `kubernetesMonitoring`): linked by the register Job, after it creates the host. |
| `templates.job.timeoutSeconds` | `600` | How long the Job waits for the API (`0`: no wait, it fails at once when the API doesn't answer). Its limit is this + 300 s in full mode, this + 120 s with the central API: use `helm --timeout 15m`. |
| `templates.job.backoffLimit` | `2` | Retries, 0 to 3. |
| `templates.job.resources` | 10m/32Mi, limits 500m/128Mi | The Job's container, as given (e.g. `--set templates.job.resources.limits=null` for no limits). |
| `templates.folder.enabled` | `false` | The template-sync container (server pod in full mode, proxy pod in remote mode with `apiUrl`). |
| `templates.folder.volume` | `{}` | The folder's volume source (`configMap`, `secret`, `persistentVolumeClaim`, `projected`, `emptyDir`, `downwardAPI`, `csi` or `ephemeral`: what Pod Security "restricted" allows), rendered as given, mounted read-only. Required with `enabled`. |
| `templates.folder.subPath` | `""` | A relative folder inside the volume. |
| `templates.folder.rescanInterval` | `0` | Seconds between rescans; `0` = only when the pod starts. |
| `templates.folder.resources` | 5m/16Mi, limits 200m/128Mi | The container. |

## Remote cluster

A central Zabbix server (full mode, in some cluster or elsewhere) monitors other clusters
through a **Zabbix proxy** in each of them. In such a cluster, install this chart in remote
mode: no server, web frontend or database, only

```
  remote cluster                                      central Zabbix server
  +-----------------------------------------------+   (full mode, elsewhere)
  | node agents (DaemonSet, opt-in)               |
  |    | active checks, autoregistration          |
  |    v                                          |
  | <release>-zabbix-proxy Service :10051         |
  |    |                                          |
  | proxy pod (active mode, SQLite) --------------+--> trapper :10051 (TCP, PSK)
  |    | Kubernetes API, kube-state-metrics,      |    configuration in, data out
  |    | node-exporter (template checks)          |
  +-----------------------------------------------+
```

In words: the node agents send to the proxy's Service in their own cluster; the proxy runs the
checks of every host that is "monitored by" it in Zabbix (the cluster's host with the Kubernetes
template, the discovered node hosts, the node agents' hosts) from inside the cluster, and
**connects out** to the central server's trapper (TCP 10051) to fetch its configuration
(`proxy.configFrequency`, 10 s) and send the data (`proxy.dataSenderFrequency`, 1 s). Nothing
needs to reach into the remote cluster. This is the model of Zabbix's own Kubernetes Helm chart.

```yaml
server:
  enabled: false
web:
  enabled: false
database:
  mode: none
clusterName: prod-eu                 # unique per central server
proxy:
  enabled: true
  serverAddress: zabbix-trapper.example.com
  hostname: prod-eu-proxy            # the proxy's name in the central Zabbix
kubernetesMonitoring:
  enabled: true
```

The central server's trapper must be reachable from the remote cluster (a `LoadBalancer` or
`NodePort` for `server.service` if it runs in a cluster too, see
[Agents, proxies and SNMP](#agents-proxies-and-snmp)). With `networkPolicy.enabled` the proxy
may connect to `proxy.serverPort` on any address; `proxy.serverEgress` narrows that to the
server's address (`[{ ipBlock: { cidr: 203.0.113.10/32 } }]`).

### The proxy

- **Pod:** `workload.kind` (Deployment, StatefulSet or Singleton), 1 replica, `Recreate`; the
  restricted Pod Security profile like the other pods (`podSecurityContext`, the image's zabbix
  user 1997/1995; `securityContext`), read-only root filesystem. Liveness, readiness and startup
  probes on port 10051. Settings come from the image's variables: `ZBX_PROXYMODE=0`,
  `ZBX_SERVER_HOST` (`proxy.serverAddress:proxy.serverPort`; an IPv6 address in brackets),
  `ZBX_HOSTNAME` (`proxy.hostname`), `ZBX_PROXYCONFIGFREQUENCY`, `ZBX_DATASENDERFREQUENCY`,
  `ZBX_CACHESIZE`, `ZBX_STARTPOLLERS`, `ZBX_STARTHTTPPOLLERS`, `ZBX_STARTHTTPAGENTPOLLERS`, the
  TLS variables below, and `proxy.extraEnv`.
- **`proxy.hostname` must match the proxy's name in the central Zabbix** exactly: the server only
  answers a proxy it knows by that name (until then the proxy logs that the server doesn't know
  it).
- **Database:** SQLite (`<hostname>.sqlite` under `/var/lib/zabbix/db_data`) on an `emptyDir` by
  default: a new pod fetches the configuration again; only data collected while the server was
  unreachable is lost with the pod. `proxy.persistence.enabled` puts it on a claim instead (as for
  the bundled PostgreSQL: a PVC for a Deployment, `volumeClaimTemplates` for a StatefulSet,
  `spec.storage` for a Singleton). The SQLite file is the proxy's alone: don't run a second
  proxy on it.
- **Service:** `<release>-zabbix-proxy` (ClusterIP, `proxy.service.port` 10051), for agents in
  the cluster. The node agents' `serverActive` defaults to it.
- **ICMP:** the proxy pod doesn't get the server's `fping` workaround: ICMP checks on hosts
  monitored by the proxy don't work under the restricted profile.

### PSK between the proxy and the server

`proxy.psk.enabled: true` (default): the proxy uses TLS with a pre-shared key
(`ZBX_TLSCONNECT=psk`, `ZBX_TLSACCEPT=psk`, `ZBX_TLSPSKIDENTITY` from the identity file,
`ZBX_TLSPSKFILE`). The identity (`proxy.hostname`) and a 32-byte key in hex are generated once
into the Secret `<release>-zabbix-proxy-psk` (keys `identity` and `psk`, labelled like the
chart's other generated Secrets, kept across upgrades and on uninstall), or taken from
`proxy.psk.existingSecret` (set it with GitOps tools that render without cluster access). A
changed key restarts the proxy (`checksum/psk`). The checksum needs to read the Secret: with
`proxy.psk.existingSecret` and a render without cluster access (`helm template`, GitOps tools)
it is empty, so after you change the key in that Secret the register Job pushes the new key to
the central server on the next upgrade, but nothing restarts the proxy, which keeps the old key
and can no longer connect. Restart it yourself (also when you change the Secret without an
upgrade, and then run the upgrade so the central server gets the key):

```powershell
kubectl -n zabbix rollout restart deployment/zabbix-proxy   # statefulset/... with workload.kind StatefulSet
```

The same identity and key must be set on the
proxy in the central Zabbix: `proxy.register` does it, or by hand (Administration > Proxies >
the proxy > Encryption: "Connections from proxy" **PSK**, PSK identity, PSK):

```powershell
$s = kubectl -n zabbix get secret zabbix-proxy-psk -o json | ConvertFrom-Json
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s.data.identity))
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s.data.psk))
```

Zabbix refuses one PSK identity with two different keys across hosts, proxies and
autoregistration, so every proxy needs its own identity (the generated one is its name).
`proxy.psk.enabled: false` makes the connection unencrypted (the notes warn: it carries the
proxy's configuration, `{$KUBE.API.TOKEN}` included).

### Registering on the central server

Without API access from the remote cluster, set the central server up by hand:

1. **Proxy:** Administration > Proxies > Create proxy: name = `proxy.hostname`, proxy mode
   **Active**, Encryption as above. Check it: "Last seen" updates every few seconds, state
   Online (API: `proxy.get` with `lastaccess` and `state`, 2 = online).
2. **Cluster host** (with `kubernetesMonitoring`): Data collection > Hosts > Create host: name
   `k8s-<clusterName>`, a host group, "Monitored by" **Proxy** = `proxy.hostname`, template
   "Kubernetes Cluster by HTTP", the three macros of
   [Kubernetes monitoring](#kubernetes-monitoring), and with `nodeAgent`
   `{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` = `.*` (no duplicate node hosts, same section).
3. **Node agents** (with `nodeAgent`): see below.

Or let the chart do it: `proxy.register.enabled: true` with the central server's API URL and a
token:

```powershell
$token = Read-Host 'API token of the central server' -MaskInput
kubectl -n zabbix create secret generic zabbix-central-api-token --from-literal=token=$token
```

```yaml
nodeAgent:
  autoregistration:
    apiUrl: https://zabbix.example.com/api_jsonrpc.php
    apiTokenSecret: { name: zabbix-central-api-token, key: token }
proxy:
  register:
    enabled: true
```

The Job `<release>-zabbix-proxy-register` (a post-install/post-upgrade hook, run before the node
agents' setup Job; `files/proxy-register.sh`, curl) waits for the API, then creates or updates in
place:

- the proxy `proxy.hostname` (`proxy.create`/`proxy.update`): `operating_mode` 0 (active),
  `tls_accept` 2 (PSK) with `tls_psk_identity`/`tls_psk` from the proxy's PSK Secret (or 1,
  unencrypted). Its description, allowed addresses, timeouts and proxy group stay;
- with `kubernetesMonitoring.enabled`, the host `k8s-<clusterName>`: `monitored_by` 1 (proxy)
  and `proxyid`, the group `proxy.register.hostGroup` (Kubernetes clusters, created when missing)
  and the template `proxy.register.template` (Kubernetes Cluster by HTTP; the Job fails, naming
  it, if it's missing) added if missing (`host.massadd`: other groups and templates stay), and
  its three macros updated or created by name (other macros stay). The token macro is written on
  every run, so a rotated ServiceAccount token flows through with the next `helm upgrade`. Then
  the host's `templates.link` entries (`templates.link.k8s-<clusterName>`) are added, as in
  [Your own templates](#your-own-templates-templatesimport-templateslink), and the macros of
  `proxy.register.macros` and `hideDiscoveredNodes` are set (below).

Every check comes first (the PSK files, the proxy's owner, the ServiceAccount token, the
template, the host), so a refused or failed check changes nothing on the central server. A
failure after the first write (e.g. the API stops answering halfway) may leave part of the
changes; the next run completes them.

#### More macros on the cluster's host (proxy.register.macros, hideDiscoveredNodes)

`proxy.register.macros` sets more user macros on `k8s-<clusterName>` (with
`kubernetesMonitoring`), e.g. the template's filters and thresholds, or credentials of your own
templates linked with `templates.link`. Macro name (quoted in YAML) -> value; a value is a string,
a whole number such as `5`, or a map with `type` `text` (default) or `secret`, and an optional
`description` (at most 2048 characters). Unquoted, YAML reads a value as a number and its spelling
is lost: only whole numbers below 2^53 are taken, written as plain integers (`1.0`, `1e3`, `0x1F`
and `0123` become 1, 1000, 31 and 83); a fraction (`1.10`) or a bigger number is refused. Quote
anything whose spelling matters, and quote `true`/`false`:

```yaml
proxy:
  register:
    macros:
      "{$KUBE.LLD.FILTER.NAMESPACE.NOT_MATCHES}": "^kube-"
      "{$KUBE.NODE.NUMBER.THRESHOLD}": 5
      "{$HTTP.TLS.VERIFY:\"My app\"}": { value: peer, description: "Set by Helm" }
      "{$MY.APP.PASSWORD}": { type: secret, secretName: my-app-zabbix, key: password }
```

A `secret` macro (Zabbix "Secret text") takes its value from a key of a Secret in the release
namespace, never from the values: the Job mounts that key as a file and sends it from there (it
is not in the Job's arguments or environment, and the Job never logs any macro's value). The
value must be one line (a trailing line break is dropped), at most 2048 characters. A missing
Secret or key keeps the Job's pod from starting ([Troubleshooting the Jobs](#troubleshooting-the-jobs)).

```powershell
$pw = Read-Host 'my app password' -MaskInput
kubectl -n zabbix create secret generic my-app-zabbix --from-literal=password=$pw
```

The render checks the entries: names `{$NAME}` or `{$NAME:"context"}` (also `{$NAME:context}`
and `{$NAME:regex:"..."}`; NAME of `A-Z`, `0-9`, `_` and `.`; Zabbix's rules for the context: a
quoted one with `\"` for a quote inside and nothing after its closing quote, an unquoted one
not empty and without `}`; an empty quoted context, `{$X:""}`, is accepted), values and
descriptions of at most 2048 characters, types, a `secretName` and `key` for `secret` and no inline
`value` there, at most 30 entries, and all of them together within 100000 bytes (the Job gets them
in one environment variable, and Linux allows at most 128 KiB in one). The Job's
own `{$KUBE.API.URL}`, `{$KUBE.API.TOKEN}` and `{$HTTP.TLS.VERIFY:"Kubernetes Cluster"}` are
refused (it sets them itself), and so is its record below, in any spelling Zabbix takes as the
same macro. Two entries that are one macro to Zabbix (`{$X:a}`, `{$X:"a"}` and `{$X: "a" }`: a
context is the same quoted or not, and spaces after `:`, `regex:` and the closing quote don't
count) are refused too. An entry set to `null` is no entry (so a later `-f` file or
`--set 'proxy.register.macros.{$A}=null'` can drop one that `--reuse-values` keeps). An entry
that isn't `null` fails the render where the Job doesn't run (full mode, or without
`proxy.register.enabled`): set those macros on the cluster's host by hand there
([Kubernetes monitoring](#kubernetes-monitoring)).

Each run creates or updates these macros by name, with their value, type and description (a
description you leave out stays as it is on the host); the host's other macros are left alone.
Zabbix takes `{$X:abc}` and `{$X:"abc"}` as the same macro: the Job finds an existing macro in
either spelling for a simple context (no quotes, backslashes or `}` in it, not starting with a
space), likewise `{$X:regex:abc}` and `{$X:regex:"abc"}`, and updates it as it is spelled on the
host. A quoted context that starts with `regex:` has no other spelling: `{$X:"regex:abc"}` is the
context `regex:abc`, while `{$X:regex:abc}` is the regular expression `abc`, another macro (the Job
never touches one for the other). Other spellings of the same macro (e.g.
spaces around a quoted context) aren't matched: spell the entry as on the host.

**A macro named in `proxy.register.macros` is the chart's from then on**, even one that existed
before (made by hand): the Job overwrites its value (and type and description) on every run,
records it, and deletes it when the entry is removed later, unless it was changed by hand since
the Job last set it (below). To keep a macro made by hand, don't name it in
`proxy.register.macros`.

**Node hosts:** "Kubernetes Cluster by HTTP" discovers every node as a host "Node <name>" whose
items read node-exporter on `:9100` (not installed by this chart), and the node agents register
the same nodes as hosts of their own: each node appears twice. `proxy.register.hideDiscoveredNodes`
sets `{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` = `.*` on the cluster's host, which the template's
"Node discovery" filter applies to the node names, so it discovers none ([Kubernetes
monitoring](#kubernetes-monitoring)). `auto` (default) = on when `nodeAgent.enabled` and the
agents send to this proxy (`nodeAgent.serverActive` empty); `true` = always; `false` = off.
`true` fails the render where the chart doesn't manage the cluster's host (without
`proxy.register` or `kubernetesMonitoring`, and in full mode: set the macro by hand there, see
[Kubernetes monitoring](#kubernetes-monitoring)), and so does any other value, wherever it is
set. An entry for that macro in `proxy.register.macros` wins over it. Unlike an entry there, it
never changes a macro of that name that it didn't set: one set by hand (or changed by hand since)
is left as it is, with a log line. One the Job set and that is unchanged since is set to `.*`
again, e.g. after an entry `"{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}": "^master"` is removed from
`proxy.register.macros` while `hideDiscoveredNodes` is on; a **secret** one the Job set that way
is left (its value can't be checked) and dropped from the record, with a note. A macro of
that name with the value `.*` and the description the Job gives it (left by a run that failed
between creating and recording it) is taken as the Job's own.

**What the Job set, and removing it:** the Job records the macros it set in the host macro
`{$K8S.REGISTER.MACROS}` on the cluster's host (one entry per macro: its id and the first 16
hex digits of the SHA-256 of its name and of its value as the API returns them; `-` for a secret
value, which the API doesn't return). An entry removed from `proxy.register.macros` (or
`hideDiscoveredNodes` turned off) deletes the macro on the next run **only if it is in that
record and its name and value are unchanged** since the Job set it. A macro changed by hand is
left and dropped from the record ("changed by hand since this Job set it"); a **secret** macro is
always left and dropped (its value can't be read back to check it), with a note to delete it by
hand if nothing needs it. A macro the Job didn't record (made by hand, or before this feature)
is never deleted. Deleting `{$K8S.REGISTER.MACROS}` makes the Job forget what it set: it then
deletes none of those macros. The record lives and goes with the host. Each run first deals with
the recorded macros that are no longer wanted (and forgets those deleted by hand), then sets the
wanted ones, recording each right after writing it: when a run fails, at most the one it was
writing stays unrecorded. That one is then treated as set by hand: never deleted (still named
in `proxy.register.macros`, it is recorded by the next run). The record so never holds more than
one entry per wanted macro: at most 31 (30 entries and the node filter) of at most 55 characters
each, within the 2048 characters of a macro value, even when every entry is renamed in one
upgrade.

**`proxy.hostname` must be unique per central server.** Two clusters with the same proxy name
would share one proxy on the central server, and each register Job would replace the other's
PSK. So the Job records which cluster registered the proxy, in the global macro
`{$K8S.PROXY.CLUSTER:"<proxy.hostname>"}` (Administration > Macros; value: `clusterName`),
created **before** the proxy, and refuses (changing nothing) when that record names another
cluster: "proxy.hostname "X" is already registered by cluster "Y" on this central server". The
macro is also the lock between two clusters installed at once: Zabbix allows one global macro of
a name, so the second run's create fails, it reads the record again and goes on only if it names
its own cluster. The node agents' setup Job (with `apiUrl`) refuses a proxy whose record names
another cluster too (a proxy made by hand has no record: it doesn't check then). If the other
cluster no longer uses the proxy, delete its macro and run `helm upgrade` again; if it is the same
cluster with a new `clusterName`, set the macro's value to the new name.

**An existing proxy without a record** (created by hand, e.g. before you turned
`proxy.register` on, or by something else) is refused: taking it over would change its mode and
PSK under whatever uses it. If it is this cluster's proxy, set `proxy.register.takeOver: true`
for one upgrade: the Job records this cluster and updates the proxy (its description, addresses
and proxy group stay); later runs don't need it.

**`clusterName` must be unique per central server:** a host `k8s-<clusterName>` that exists
monitored by another proxy belongs to another cluster, and the Job refuses to take it over (it
would point that cluster's monitoring at this proxy and replace its token); likewise the node
agents' setup Job refuses an action `k8s node agents (<clusterName>)` whose "Proxy" condition
names another proxy. A host `k8s-<clusterName>` monitored by the server or a proxy group (made by
hand, or changed since) is refused as well, unless `proxy.register.takeOver: true` (it is then
monitored by this cluster's proxy; its other groups, templates and macros stay).

**Renaming `proxy.hostname`:** the new name is a new proxy to the Jobs, and the cluster's host
and the node agents' action still point at the old one, so they refuse ("monitored by another
proxy", "not this cluster's"). Rename the proxy on the central server first (Administration >
Proxies; the id stays, and with it the host's "Monitored by" and the action's condition), rename
its record macro `{$K8S.PROXY.CLUSTER:"<old name>"}` to `{$K8S.PROXY.CLUSTER:"<new name>"}`
(Administration > Macros), then upgrade with the new `proxy.hostname`. With the generated PSK
Secret, its identity stays the old name (it is kept across upgrades): that is fine, the identity
only has to be unique.

It uses the token only (never a password), never logs the token, the PSK or the ServiceAccount
token, and its NetworkPolicy lets it out only to the API URL's port and DNS. The token's user
needs the Super admin role (proxies and global autoregistration settings).

**`https://` only.** The token (and with `kubernetesMonitoring` the ServiceAccount token in
`{$KUBE.API.TOKEN}`) travels in the requests, so the render fails on an `http://` `apiUrl`
unless `nodeAgent.autoregistration.allowInsecureHttp: true` (for a path you trust, e.g. a test
setup; the notes then warn). A user name or password in the URL (`https://user:pw@host/...`) is
refused: the Jobs log the URL, and authenticate with the token anyway.

**NetworkPolicy:** the Jobs' egress rule is the URL's port (443 for `https://` without one), any
address. A NetworkPolicy sees the destination after a Service's DNAT, so for an `apiUrl` that is
a Service in this cluster whose `targetPort` differs from its `port` (e.g.
`http://zabbix-web.zabbix.svc/...`, port 80 to the pod's 8080) the rule must name the pod's port:
set `nodeAgent.autoregistration.apiEgress` (a list of egress rules that replaces the default,
e.g. `[{ports: [{port: 8080, protocol: TCP}]}]`, with peers if you like).

**TLS:** curl verifies an `https://` API's certificate against the curl image's CA bundle
(public CAs). For a certificate from your own CA, put the CA certificate(s) (PEM) in a Secret
and set `nodeAgent.autoregistration.caSecret`: both Jobs (this one and the node agents' setup
Job) mount it and pass it to curl as `--cacert` (instead of the image's bundle):

```powershell
kubectl -n zabbix create secret generic zabbix-central-ca --from-file=ca.crt=./central-ca.crt
```

```yaml
nodeAgent:
  autoregistration:
    caSecret: { name: zabbix-central-ca, key: ca.crt }
```

**An unreachable API fails the release.** The Jobs are post-install/post-upgrade hooks: if the
central API doesn't answer within `proxy.register.timeoutSeconds` (120) or
`nodeAgent.setup.timeoutSeconds` (600), the Job fails, so `helm install`/`upgrade` fails and the
release is marked failed. Each Job runs at most its `timeoutSeconds` + 120 s
(`activeDeadlineSeconds`: 4 minutes for `proxy.register`, 12 for the setup Job by default), and
Helm waits for each hook Job at most `--timeout` (5 minutes by default): when that runs out first,
Helm marks the release failed while the Job goes on. So give Helm more: `--timeout 15m`, or lower
`nodeAgent.setup.timeoutSeconds` (the central API is up already; `120` fits in the default 5
minutes). With `--atomic` (`--rollback-on-failure`) Helm then rolls the whole
release back or uninstalls it, **the proxy included**, although the proxy itself only needs the
trapper port. Check that the API answers from the cluster first (the Job's log names curl's
error), or install without the API values and add them once it does.

### Node agents in a remote cluster

With `nodeAgent.enabled` (and `nodeAgent.serverActive` empty), the agents send to the proxy's
Service, and their host metadata is `<nodeAgent.hostMetadata> <clusterName>` (e.g.
`k8s-node prod-eu`). They autoregister **on the central server** through the proxy: Zabbix
creates hosts that register through a proxy as **monitored by that proxy** (there is no action
operation for "monitored by" in Zabbix 8.0: the proxy the agent came through decides), so each
cluster's nodes belong to its own proxy. The action matches on the proxy too (condition "Proxy"),
so one central server keeps one action per cluster.

- **With the central API** (`nodeAgent.autoregistration.apiUrl` and `apiTokenSecret`, above):
  the setup Job configures the central server: host group, templates, the action
  `k8s node agents (<clusterName>)` with the conditions "Host metadata contains
  `k8s-node <clusterName>`" **and** "Proxy = `proxy.hostname`" (the proxy must exist: it fails
  otherwise, so use `proxy.register` or create it first), and the autoregistration PSK.
- **Without it** (default) the Job doesn't run; create that action by hand on the central server
  (Alerts > Actions > Autoregistration actions): the two conditions above, operations "Add host",
  "Add to host group", "Link templates" (Linux by Zabbix agent active).

**PSK:** the proxy checks the agents' PSK against the central server's **autoregistration PSK**,
which is one global setting for every cluster and agent registering there. So in remote mode the
agents' PSK must be chosen explicitly (the render fails otherwise): `nodeAgent.psk.existingSecret`
with that identity and key, **the same Secret in every cluster** (with `apiUrl` the setup Job
sets it as the central server's autoregistration PSK on every run, and refuses to replace one
set with another identity: see [PSK](#psk)), or `nodeAgent.psk.enabled: false` (agents to
the proxy unencrypted; the proxy to the server stays encrypted with its own PSK). A generated
key is refused: it would either overwrite the central setting, locking out new nodes of every
other cluster, or never match it.

**`nodeAgent.psk.enabled: false`** with the setup Job adds "No encryption" to the **central**
server's autoregistration settings (a global setting; it never removes it): from then on anyone
who reaches the central server's trapper, or a proxy that sends to it, can register hosts there
without a key (an action whose conditions they match then adds them to its groups and
templates). Without the Job you have to allow it by hand, with the same effect. Prefer the
shared `existingSecret`.

With `networkPolicy.enabled`, `nodeAgent.nodeCidrs` is required, as with the in-cluster server:
the proxy lets the nodes' addresses in to 10051 next to `proxy.trapperFrom`.

With `proxy.register` and `kubernetesMonitoring`, the register Job also sets
`{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` = `.*` on the cluster's host
(`proxy.register.hideDiscoveredNodes: auto`), so "Kubernetes Cluster by HTTP" doesn't create a
second host for each node ([More macros on the cluster's host](#more-macros-on-the-clusters-host-proxyregistermacros-hidediscoverednodes)).
Without `proxy.register`, set that macro on the cluster's host by hand.

#### The central server's own node agents

A common layout: the central server is this chart in full mode with `nodeAgent` in its own
cluster, and other clusters run remote mode with `apiUrl` against it. Two things clash unless
you set them up for it:

- **One autoregistration PSK.** The central release's setup Job sets its generated key as the
  global autoregistration PSK, and each remote cluster's Job sets the shared `existingSecret`:
  every upgrade would overwrite the other's, and new nodes of the other side could no longer
  register. The Jobs refuse that (the identity recorded in `{$K8S.NODE.AUTOREG.PSK.IDENTITY}`,
  see [PSK](#psk)): the second one fails, naming both identities. **Give the central release
  the same `nodeAgent.psk.existingSecret` as the remote clusters.**
- **Overlapping actions.** The central release's action "k8s node agents (<release>)" matches
  host metadata containing `k8s-node`, which `k8s-node <clusterName>` of every remote agent
  contains too: the remote nodes would get both actions' groups and templates. **Set
  `clusterName` on the central release too** (e.g. `central`): its agents then send
  `k8s-node central` and its action matches exactly that (condition "Host metadata matches
  `^k8s-node central$`", a regular expression, so a remote cluster named `central-2` doesn't
  match either). A condition "not through any proxy" doesn't exist in Zabbix 8.0 (the Proxy
  condition only compares with one given proxy), so the metadata is the way to tell them apart.
  The remote clusters' actions also require their proxy, so they never take the central's
  agents. Without `clusterName` the central release renders as before.

```yaml
# central cluster (full mode)
clusterName: central
nodeAgent:
  enabled: true
  nodeCidrs: [10.0.0.0/24]
  psk:
    existingSecret: zabbix-autoreg-psk    # the same identity and key in every cluster
```

```yaml
# each remote cluster
clusterName: prod-eu
nodeAgent:
  enabled: true
  nodeCidrs: [10.1.0.0/24]
  psk:
    existingSecret: zabbix-autoreg-psk
  autoregistration:
    apiUrl: https://zabbix.example.com/api_jsonrpc.php
    apiTokenSecret: { name: zabbix-central-api-token, key: token }
```

### Troubleshooting the Jobs

- **The Job's pod stays in `ContainerCreating`** until `activeDeadlineSeconds` (the Job's
  `timeoutSeconds` + 120 s; + 300 s for the setup Job with the in-cluster server) ends it: a Secret volume it mounts can't be filled. Typically the
  ServiceAccount token Secret (`<release>-zabbix-kubernetes-token`, for `proxy.register` with
  `kubernetesMonitoring`) has no `token` key yet because the token controller hasn't filled it
  (or doesn't run), or a `nodeAgent.psk.existingSecret` / `proxy.psk.existingSecret` lacks the
  `identity` or `psk` key, or the API token or CA Secret (or its `key`), or the Secret of a
  secret macro in `proxy.register.macros` (or its `key`), doesn't exist. The
  script hasn't started, so its log is empty; the pod's events say which:

  ```powershell
  kubectl -n zabbix describe pod -l app.kubernetes.io/component=proxy-register    # or node-agent-setup
  kubectl -n zabbix get events --field-selector involvedObject.kind=Pod --sort-by=.lastTimestamp
  kubectl -n zabbix get secret zabbix-kubernetes-token -o jsonpath='{.data.token}'   # empty: not filled yet
  ```

  "FailedMount ... couldn't find key token in Secret" (or `identity`, `psk`) names the Secret and
  key. Fix the Secret; the kubelet retries the mount, or run `helm upgrade` again once the Job
  has failed.
- **The Job fails:** its log says why (`kubectl -n zabbix logs job/zabbix-proxy-register`,
  `job/zabbix-node-agent-setup` or `job/zabbix-template-import`): curl's error for an unreachable API or a certificate it can't
  verify (`caSecret`), a refused token, a missing template or proxy, a template file Zabbix
  refuses (its message, per file), a missing host for `templates.link`, another PSK recorded for
  the autoregistration PSK (or one that no macro records: [PSK](#psk)), a proxy registered by
  another cluster (`proxy.hostname` used twice) or made by hand (`proxy.register.takeOver`), or
  a host or action of this `clusterName` that belongs to another proxy (`clusterName` used twice,
  or a renamed `proxy.hostname`). A failed Job is kept for a day.
- **Helm reports `timed out waiting for the condition`** (or similar) while the Job still runs:
  Helm's `--timeout` (5 minutes by default) ran out before the Job's own limit. Use a longer
  `--timeout` (see above).

### Values (remote mode)

| Value | Default | |
|---|---|---|
| `server.enabled` | `true` | `false` = remote mode: no server, frontend, database, scripts ConfigMap, admin or database Secret, Ingress, server claim. |
| `web.enabled` | `true` | The frontend (and its Service, Ingress, admin Secret). Needs `server.enabled`; must be `false` in remote mode. |
| `database.mode` | `bundled` | `none` in remote mode (required there, refused with the server). |
| `clusterName` | `""` | This cluster's name in the central Zabbix: host `k8s-<clusterName>`, node metadata, action name. Required with `proxy.enabled`. |
| `proxy.enabled` | `false` | The proxy. Only with `server.enabled: false`. |
| `proxy.serverAddress` | `""` | The central server's trapper (DNS name or IP, no port). Required. |
| `proxy.serverPort` | `10051` | Its port. |
| `proxy.hostname` | `""` | The proxy's name; must match the proxy in the central Zabbix. Required. |
| `proxy.configFrequency` | `10` | Seconds between configuration fetches (`ProxyConfigFrequency`). |
| `proxy.dataSenderFrequency` | `1` | Seconds between data sends (`DataSenderFrequency`). |
| `proxy.cacheSize` | `32M` | Configuration cache (`CacheSize`; Zabbix's default 8M). |
| `proxy.startPollers` | `5` | Pollers (also script items). |
| `proxy.startHTTPPollers` | `1` | HTTP pollers (web scenarios). |
| `proxy.startHTTPAgentPollers` | `1` | Asynchronous HTTP agent pollers. |
| `proxy.extraEnv` | `[]` | More `ZBX_*` variables of the proxy image. |
| `proxy.resources` | 50m/128Mi, limits 1/512Mi | The proxy container. |
| `proxy.service.port`, `proxy.service.annotations` | `10051`, `{}` | The ClusterIP Service for agents. |
| `proxy.persistence.*` | off; `2Gi`, `[ReadWriteOnce]` | SQLite on a claim instead of an `emptyDir` (whose `sizeLimit` is `size`). `existingClaim`: Deployment and Singleton only. |
| `proxy.psk.enabled` | `true` | PSK between the proxy and the server. |
| `proxy.psk.existingSecret` | `""` | Secret with `identity` and `psk`. Empty: generated (`<release>-zabbix-proxy-psk`) and kept. |
| `proxy.register.enabled` | `false` | The register Job (needs `nodeAgent.autoregistration.apiUrl` and `apiTokenSecret`). |
| `proxy.register.takeOver` | `false` | `true`: adopt a proxy named `proxy.hostname` that no `{$K8S.PROXY.CLUSTER:"<name>"}` macro records (made by hand), and a host `k8s-<clusterName>` monitored by the server or a proxy group (refused otherwise). For one upgrade. See [Registering on the central server](#registering-on-the-central-server). |
| `proxy.register.hostGroup` | `Kubernetes clusters` | Group of the cluster's host. |
| `proxy.register.template` | `Kubernetes Cluster by HTTP` | Template linked to the cluster's host. With `kubernetesMonitoring.templates.enabled`: "Kubernetes Cluster by HTTP (extended)" instead (another value is refused), and a host linked to the vendor template is moved to it. |
| `proxy.register.macros` | `{}` | More macros on the cluster's host (with `kubernetesMonitoring`): name -> value, or `{value, type: text, description}`, or `{type: secret, secretName, key, description}` (the value from a Secret). Created or updated on every run, even one made by hand before (it is the chart's from then on); a removed one is deleted if the Job set it and it is unchanged (not a secret one). A `null` entry is no entry. Quote values that aren't plain integers. At most 30. Set without `proxy.register` (or in full mode) it fails the render. See [More macros on the cluster's host](#more-macros-on-the-clusters-host-proxyregistermacros-hidediscoverednodes). |
| `proxy.register.hideDiscoveredNodes` | `auto` | `{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` = `.*` on the cluster's host: no "Node <name>" hosts discovered next to the node agents' hosts. `auto` = with node agents that send to this proxy; `true` (fails without `proxy.register` and `kubernetesMonitoring`, e.g. in full mode); `false`. Never changes a macro of that name set by hand. |
| `proxy.register.timeoutSeconds` | `120` | How long the Job waits for the API and the ServiceAccount token; then it fails, and the release with it. Its limit is this + 120 s (within Helm's default `--timeout` 5m). |
| `proxy.register.backoffLimit` | `2` | Retries, 0 to 3. |
| `proxy.register.resources` | 10m/16Mi, limits 200m/64Mi | The Job's container. |
| `proxy.trapperFrom` | `[{podSelector: {}}]` | Who may send to the proxy (NetworkPolicy peers): pods in the release namespace. `[]` = anyone. Node agents come in through `nodeAgent.nodeCidrs`. |
| `proxy.serverEgress` | `[]` | Peers (`to:`) for the server's trapper. `[]` = any address. |
| `proxy.egress` | `[]` | What else the proxy may reach. `[]` = 10050/TCP and 161/UDP anywhere, plus 443, 6443, 8080, 9100/TCP with `kubernetesMonitoring` (to its peers). A list replaces them (refused with `kubernetesMonitoring`'s peers set); `[{}]` = anywhere. |
| `nodeAgent.autoregistration.apiUrl` | `""` | The central server's API (`https://.../api_jsonrpc.php`; `http://` only with `allowInsecureHttp`, no `user:pw@`; host or host:port, port 1 to 65535, an IPv6 address in brackets), for the setup Job and `proxy.register`. Needs `apiTokenSecret` and `proxy.enabled`. Unreachable: the hook Jobs fail, and with them the release. |
| `nodeAgent.autoregistration.caSecret` | `{name: "", key: ca.crt}` | Secret with the CA certificate(s) for an `https://` `apiUrl` (curl `--cacert`). Empty name: the curl image's CA bundle. |
| `nodeAgent.autoregistration.allowInsecureHttp` | `false` | `true`: accept an `http://` `apiUrl` (the tokens then cross the network unencrypted; the notes warn). |
| `nodeAgent.autoregistration.apiEgress` | `[]` | NetworkPolicy egress rules for the Jobs that use `apiUrl`, replacing the default (the URL's port, any address). E.g. for an in-cluster Service whose `targetPort` differs from its `port`. |
| `kubernetesMonitoring.enabled` | `false` | ServiceAccount, token Secret, ClusterRole/Binding, egress (full and remote mode). |
| `kubernetesMonitoring.nodeProxy` | `true` | `get nodes/proxy` (kubelet resource metrics; close to node-level access). `false` on multi-tenant clusters. |
| `kubernetesMonitoring.apiServerPeers` | `[]` | NetworkPolicy peers (`to:`) for 443/6443 (server in full mode, proxy). `[]` = any address. |
| `kubernetesMonitoring.stateMetricsPeers` | `[]` | Peers for 8080 (kube-state-metrics' pods). `[]` = any address: the token can leak (see [The token and the kube-state-metrics endpoint](#the-token-and-the-kube-state-metrics-endpoint)). |
| `kubernetesMonitoring.nodeExporterPeers` | `[]` | Peers for 9100 (node-exporter, the nodes' addresses). `[]` = any address. |
| `image.proxy` | `zabbix/zabbix-proxy-sqlite3:alpine-8.0.0`, pinned by digest | The proxy image (same Zabbix version as the server). |

## SAML

Zabbix signs users in with SAML 2.0 when an identity provider (IdP) is set up in the frontend.
The frontend needs the IdP's certificate, and for signed requests or encrypted assertions its own
(SP) private key and certificate. `web.saml` mounts them from Secrets into the web pods; the
rest of the SAML configuration stays in the Zabbix UI (Users > Authentication > SAML settings):
IdP and SP entity IDs, SSO and SLO URLs, the username and group attributes, the signing and
encryption options, JIT provisioning and SCIM.

### Certificates: files or the database

Zabbix 8.0 keeps the SAML certificates in one of two places, set by the frontend's
`$SSO['CERT_STORAGE']` (the image's `ZBX_CERT_STORAGE`):

- `database` (the image's default): pasted into the SAML form of the UI and stored in the
  database. Files are not read at all.
- `file`: read from the files that `$SSO['IDP_CERT']`, `$SSO['SP_KEY']` and `$SSO['SP_CERT']`
  name (the image's `ZBX_SSO_IDP_CERTFILE`, `ZBX_SSO_SP_KEYFILE`, `ZBX_SSO_SP_CERTFILE`). The UI
  then hides the certificate fields, the API neither takes nor returns them, and certificates
  stored in the database before are ignored.

The two never mix: there is no precedence of one over the other. `web.saml.enabled: true` selects
`file` and points the three variables at the mounted files, so the certificates live in Secrets
(rotated with `kubectl`, kept out of database dumps, the same in every replica). Without
`web.saml`, the frontend stays on `database`, and the certificates can be pasted in the UI as
usual.

The files are mounted read-only at `/etc/zabbix/web/certs` (`idp.crt`, and `sp.key` and
`sp.crt` with `web.saml.spSecret`), a projected volume inside the frontend's writable
`/etc/zabbix` `emptyDir`. The image's entrypoint only reads this directory (it writes inline
certificates, `ZBX_SSO_*_CERT` variables the chart doesn't use, to `certs_internal`). The files
are owned by root and the pod's `fsGroup` (1995), mode 0440, so the frontend (uid 1997, gid 1995)
reads them and nothing else in the pod can change them. Keep `podSecurityContext.fsGroup` if you
change the security context: without it the files belong to root's group and the frontend can't
read them.

### 1. Create the Secrets

In the release's namespace. The IdP's certificate (PEM, as downloaded from the IdP's metadata or
admin page):

```powershell
kubectl -n zabbix create secret generic zabbix-saml-idp --from-file=idp.crt=./idp.pem
```

Optionally the SP's key and certificate, e.g. a self-signed pair (a `kubernetes.io/tls` Secret
works too, with `keyKey: tls.key` and `certKey: tls.crt`):

```powershell
openssl req -x509 -newkey rsa:3072 -nodes -days 1095 -subj "/CN=zabbix.example.com" -keyout sp.key -out sp.crt
kubectl -n zabbix create secret generic zabbix-saml-sp --from-file=sp.key=./sp.key --from-file=sp.crt=./sp.crt
```

### 2. Values

```yaml
web:
  saml:
    enabled: true
    idpCertSecret:
      name: zabbix-saml-idp
      key: idp.crt
    spSecret:                  # optional; name "" = none
      name: zabbix-saml-sp
      keyKey: sp.key
      certKey: sp.crt
    settings:
      baseurl: "https://zabbix.example.com"
```

`settings` is the frontend's `$SSO['SETTINGS']`: advanced options of the SAML library (the
php-saml toolkit), passed as JSON in `ZBX_SSO_SETTINGS`. The frontend uses `baseurl`,
`use_proxy_headers`, `strict`, `compress`, `contactPerson`, `organization`,
`sp.attributeConsumingService`, `sp.x509certNew`, `idp.singleLogoutService.responseUrl`,
`idp.certFingerprint`, `idp.certFingerprintAlgorithm`, `idp.x509certMulti` and some `security`
options (`signatureAlgorithm`, `digestAlgorithm`, `requestedAuthnContext`, `wantXMLValidation`,
...). The image's `zabbix.conf.php` replaces every `'` in the variable with `"` before it decodes
the JSON, which would break a value that contains `'`; the chart writes `'` as `\u0027`, which
decodes to the same character, so any string is safe. It writes `$` as `\u0024` too, as
Kubernetes expands `$(VAR)` (and `$$`) in environment values. The value is read from the
environment at run time, never written into a PHP file.

**Behind a TLS-terminating Ingress or gateway** the pod sees plain HTTP on port 8080, and the
library builds the Assertion Consumer Service (ACS) and logout URLs it sends to the IdP, and
shows in the SP metadata, from that: `http://<host>:8080/index_sso.php?acs`. The IdP then
refuses the responses, or the browser posts them to the wrong place. Either:

- set `baseurl` to the public URL (`https://zabbix.example.com`; a path is kept, e.g.
  `https://example.com/zabbix`). The ACS URL becomes `https://zabbix.example.com/index_sso.php?acs`
  whatever the request says. Recommended; or
- set `use_proxy_headers: true`: the library takes the scheme, host and port from
  `X-Forwarded-Proto`, `X-Forwarded-Host` and `X-Forwarded-Port`. The proxy must send all three
  (ingress-nginx does): with only `X-Forwarded-Proto: https` the URL is
  `https://<host>:8080/...`. The headers are trusted from any client that reaches the pod, so
  limit `networkPolicy.webFrom` to the proxy.

The render fails when `web.saml.enabled` lacks `idpCertSecret.name`, when a Secret or key name
is not valid, when `settings` is not a map, or when `web.extraEnv` sets one of the variables the
chart sets (`ZBX_CERT_STORAGE`, `ZBX_SSO_*`). An empty or missing key (`idpCertSecret.key`,
`spSecret.keyKey`, `spSecret.certKey`) is the default: `idp.crt`, `sp.key`, `sp.crt`.

### 3. Install, then set up SAML in the UI

On `helm install` or `helm upgrade` (with cluster access) the render fails if a Secret named in
`web.saml` doesn't exist or lacks the key: the pods would not start. There is no value to skip
this check: a Secret created in the same release or by an operator (cert-manager, External
Secrets, ...) has to exist first. Create it before, or install with
`web.saml.enabled: false` and turn SAML on with an upgrade once the Secret is there. Then,
signed in as a Super admin:

1. Users > Authentication > SAML settings: enable SAML authentication; fill in the IdP entity
   ID, SSO service URL, (SLO service URL), username attribute and SP entity ID; tick the signing
   and encryption options you want (they need `web.saml.spSecret`; without it the frontend shows
   "Invalid array settings: sp_certs_not_found_and_required"). The certificate fields are not
   shown: the files are used. Optionally turn on JIT provisioning (Configure JIT provisioning,
   group and media mappings). Update.
2. Give the IdP the SP metadata from `https://zabbix.example.com/index_sso.php?metadata` (it
   answers only while SAML is enabled in step 1). Check that its `AssertionConsumerService` and
   `SingleLogoutService` locations are the https URLs; if they show `http://...:8080`, see
   `baseurl` above.
3. Without JIT provisioning, create the users in Zabbix with the usernames the IdP sends. The
   sign-in page then shows "Sign in with Single Sign-On (SAML)".

### Changing the certificates

The frontend reads the files at every SAML request, and the kubelet updates a mounted Secret
within a minute or so, so a new certificate is used without a restart. The web pods' template
carries a `checksum/saml` annotation as well: a hash of the mounted keys of the Secrets as Helm's
`lookup` finds them (only the hash, never the data), so `helm upgrade` after a change of a
Secret restarts the web pods, which makes the change certain and visible. Rendered without
cluster access (`helm template`, `--dry-run=client`, Argo CD and other GitOps tools that render
with `helm template`), `lookup` finds nothing: the annotation is left out, a changed Secret
doesn't restart the pods, and a missing Secret is not caught at render time (the pods wait for
it in `ContainerCreating`). The same holds for a namespace that `helm install --create-namespace`
has yet to create.

### Other volumes

`web.extraVolumes` adds volumes to the web pod and `web.extraVolumeMounts` mounts them in the
`web` container, both as given (Kubernetes syntax), for anything else the frontend should read,
e.g. a rebranding (`brand.conf.php`) at `/usr/share/zabbix/local/conf`:

```yaml
web:
  extraVolumes:
    - name: branding
      configMap: { name: zabbix-branding }
  extraVolumeMounts:
    - name: branding
      mountPath: /usr/share/zabbix/local/conf
      readOnly: true
```

Only the volume types the "restricted" Pod Security Standard allows are accepted (`configMap`,
`secret`, `persistentVolumeClaim`, `projected`, `emptyDir`, `downwardAPI`, `csi`, `ephemeral`;
the same rule as `templates.folder.volume`), one source per volume. The render fails on a name
of one of the chart's own volumes (`etc-zabbix`, `saml-certs`, ...), a mount of a volume that is
not in `web.extraVolumes`, a mount path the chart uses itself (`/etc/zabbix`, `/tmp`,
`/etc/zabbix/web/certs`, ...) or a directory above one (`/`, `/etc`, `/etc/zabbix/web`, ...:
the volume would hide the chart's files, e.g. `zabbix.conf.php`), a mount path used twice, and
with `web.saml` a path inside `/etc/zabbix/web/certs`. A path below one of the chart's own
mounts (e.g. `/etc/zabbix/web/custom`) is a nested mount and allowed.

## Admin password

The `admin-password` container in each web pod (from the pinned `postgres` image) reads the
stored password hash of `Admin` from the database, over the same connection and TLS settings as
the frontend. While it is still the hash of the default password `zabbix` (always on a new
installation), the web pod is not ready, so gets no traffic through its Service, and the
container signs in as `Admin` / `zabbix` over the pod's loopback and sets the password from the
Secret (`admin.existingSecret`, or the generated `<release>-zabbix-admin`) with the API,
retrying every 2 seconds. It decides only from the database, never from a login error: the API
gives the same error for a wrong password and for an account blocked after failed logins, so
someone locking `Admin` on a new installation only delays the change (and keeps the pod
unready) until the block ends. Once the password differs from the default, by the chart or by
you in the UI, nothing is tried any more; the container checks again every 30 seconds and
replaces the password again if it is ever reset to the default. The Secret is not kept in sync
otherwise: change the password in the UI afterwards if you like, **except** with the node
agents' setup Job (`nodeAgent`) signing in as Admin: it uses the Secret after every install and
upgrade, so then put the new password in the Secret too (the web pods don't act on it, as Admin
no longer has the default password), or give the Job an API token
(`nodeAgent.autoregistration.apiTokenSecret`, see Node agents, The setup Job). With several web replicas,
only one tries at a time (a PostgreSQL advisory lock), after reading the hash again, so the
replicas don't pile up failed logins on `Admin`; each logs its API session out afterwards.

On a new installation the default password works for the few seconds between the frontend
answering and the change, from anywhere that reaches the pod's address. Restrict
`networkPolicy.webFrom` to your ingress controller to narrow that.

The password must pass Zabbix's password policy (8+ characters; not containing "Admin",
"Zabbix" or a common password). If the API refuses it, the container logs why and the web pod
stays unready. With `admin.setPassword: false` the default login stays active and the install
notes warn about it.

## Upgrades

- **0.2.0 → 0.3.0** adds `proxy.register.macros` and `proxy.register.hideDiscoveredNodes`
  (remote mode; see [More macros on the cluster's host](#more-macros-on-the-clusters-host-proxyregistermacros-hidediscoverednodes)),
  SAML certificates for the frontend (`web.saml`; see [SAML](#saml)) and `web.extraVolumes` /
  `web.extraVolumeMounts`. Nothing changes unless you set them, with one exception: in remote
  mode with `proxy.register`, `kubernetesMonitoring` and node agents reporting through the proxy,
  `hideDiscoveredNodes` defaults to `auto`, so the next upgrade's register Job sets
  `{$KUBE.LLD.FILTER.NODE.NOT_MATCHES}` = `.*` on `k8s-<clusterName>`. The "Node <name>" hosts the
  template discovered (duplicates of the agents' hosts) are then no longer discovered, and Zabbix
  removes them after the discovery rule's "Delete lost resources" period. Set
  `proxy.register.hideDiscoveredNodes: false` to keep them. A macro of that name you set on the
  host by hand is left as it is.

  It also refuses a `nodeAgent.nodeCidrs` entry whose address has bits set beyond the prefix
  (e.g. `172.20.20.140/29`), naming the network address to use (`172.20.20.136/29`). The API
  server refused such a NetworkPolicy at apply, after `helm template` had passed, so a value
  refused now could never have been applied.
- **0.1.0 → 0.2.0** adds node agents (`nodeAgent`), remote mode (the proxy and
  `kubernetesMonitoring`) and the Zabbix templates (`kubernetesMonitoring.templates`,
  `templates.import`, `templates.link`, `templates.folder`; see [Templates](#templates)), all off
  by default. It restarts the server and web pods once:
  - their `checksum/scripts` annotation changes, because in 0.1.0 it hashed the whole scripts
    ConfigMap, whose `helm.sh/chart` label carries the chart version, and from 0.2.0 on it hashes
    the scripts only. Later chart version bumps alone don't restart them; changed scripts or
    settings still do;
  - the web pods gain a preStop sleep of `web.preStopSleepSeconds` (20 s), so a load balancer
    stops sending them requests before they shut down. An install upgraded with `--reuse-values`
    keeps no sleep until the value is set.

  Going back to 0.1.0 after the built-in templates moved the cluster's host
  `k8s-<clusterName>` to "Kubernetes Cluster by HTTP (extended)": first turn
  `kubernetesMonitoring.templates.enabled` off and upgrade (the register Job moves the host back
  to "Kubernetes Cluster by HTTP"), or unlink the wrapper from the host without clearing (Data
  collection > Hosts > the host > Templates: Unlink, not Unlink and clear). An earlier chart
  with remote mode would otherwise fail its register Job on every upgrade: it links
  "Kubernetes Cluster by HTTP", which the wrapper links already ("would be linked twice").
- **Zabbix versions:** a new chart version may move the images to a newer Zabbix. Patch releases
  (8.0.x) need no database changes. On a new major release (e.g. 9.0) the server upgrades the
  database schema by itself when it starts; that can take long on a big database (the startup
  probe allows 30 minutes). The server pod is replaced with `Recreate`, so the old server stops
  before the new one starts. Web pods of the old version show an error until they are replaced.
  **Back up the database first** (see below): a schema upgrade can't be undone. Read the Zabbix
  [upgrade notes](https://www.zabbix.com/documentation/8.0/en/manual/installation/upgrade_notes_800)
  for the target version.
- **The `db` init container** runs before the server starts and first proves it can connect:
  it authenticates, runs `SELECT 1`, and logs the PostgreSQL version, whether TLS is in use and
  the Zabbix schema version (`dbversion`). It waits up to `dbInit.timeoutSeconds` (300) for the
  database, and fails at once with a clear message on errors waiting can't fix (wrong password,
  unknown database, TLS problems). See its log with:
  ```powershell
  kubectl -n zabbix logs deploy/zabbix-server -c db
  ```
- **Upgrade hooks:** after the check, the same container runs scripts, in name order: the chart's
  own (`chart/files/hooks/*.sh`, none yet) and those from a ConfigMap you name in
  `dbInit.hooksConfigMap`. This is where steps for future upgrades (Zabbix 8 → 9, schema fixes,
  data moves) go. A hook is run with `sh` before the server starts and finds the connection in
  its environment, so plain `psql` works (`PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`,
  `PGPASSFILE`, `PGSSLMODE`, ...). It also gets `ZBX_DB_SCHEMA`, `ZBX_DB_SCHEMA_EXISTS`,
  `ZBX_DB_MANDATORY` / `ZBX_DB_OPTIONAL` (the current `dbversion`) and `ZBX_TARGET_VERSION`
  (the Zabbix version being deployed). Hooks run at every start of the server pod, so they must
  be idempotent; a hook that exits non-zero stops the start. Extra settings for hooks go in
  `dbInit.extraEnv`. `dbInit.enabled: false` skips the check and the hooks.
- **Bundled PostgreSQL majors:** the bundled database stays on PostgreSQL 18 (`PGDATA` is
  `/var/lib/postgresql/18/docker`). A later chart that moves to a new major will need a
  dump/restore or `pg_upgrade`: its notes will say so. Don't change `image.postgresql` to a new
  major yourself.

## Backups

- **CloudNativePG:** use its backups (Barman Cloud to object storage, or volume snapshots), with
  point-in-time recovery.
- **Bundled database:** dump it from the pod (PowerShell 7.4 or later keeps the bytes intact):
  ```powershell
  $pod = kubectl -n zabbix get pod -l app.kubernetes.io/component=postgresql -o name
  kubectl -n zabbix exec $pod -- pg_dump -U zabbix -d zabbix --format=custom > zabbix.dump
  ```
  Restore into an empty database with `pg_restore` (stop the server pod first, by scaling the
  workload to 0). Snapshots of the PVC also work, taken while the database pod is stopped.
- History and trends are most of the database. Housekeeping (Administration > Housekeeping)
  decides how long they are kept.

## Notes

- **On/off values are booleans:** every `*.enabled` value and the other switches
  (`server.icmpPing`, `proxy.register.takeOver`, `nodeAgent.autoregistration.rotatePsk`, ...)
  must be `true` or `false`. The render fails on a string or number instead ("proxy.psk.enabled
  must be true or false, got string "false""): a template would read the string `"false"`
  (`--set-string`, a quoted YAML value) as on, e.g. RBAC or a PSK rotation.
- **Database password in the server process:** the image's entrypoint passes the password to
  the server process through its environment (the image has no other way: `pgx` and the server
  don't read a password file), so it is readable by the same user inside the container. It is
  never in a ConfigMap, a command line or a log. Global scripts, which would run commands in that
  container, are off (`server.enableGlobalScripts: false`); turning them on lets users allowed to
  run scripts read it.
- **PHP-FPM status:** the image serves PHP-FPM's `/status` page to anyone; the `web-config` init
  container limits it to the pod's loopback. `/ping` (used by the probes) stays open.
- **TimescaleDB:** Zabbix supports TimescaleDB for history and trends (TimescaleDB 2.20-2.32 on
  PostgreSQL 15-18). The bundled `postgres:18-alpine` image doesn't include it. With an external
  database that has the extension, follow the Zabbix
  [TimescaleDB setup](https://www.zabbix.com/documentation/8.0/en/manual/appendix/install/timescaledb)
  after the first start.
- **Connection poolers:** the `admin-password` container holds a session-level PostgreSQL
  advisory lock while it changes the password. Behind PgBouncer in transaction pooling mode
  that lock can stay with a server connection; point Zabbix at the database directly or at a
  pooler in session mode (CloudNativePG's `-rw` service is direct).
- **No HA mode:** the chart runs one server. Zabbix's native HA (several server nodes against one
  database) is not supported yet; `workload.kind: Singleton` gives failover instead.
- **Database monitoring host:** the "Zabbix server" host monitors the server pod's container
  (agent 2 sees the node's CPU and memory, the container's filesystem).

## Development

```powershell
Invoke-Pester ./tests -Output Detailed     # runs the pinned images like the chart, in local Docker
```

The tests render the chart and run each pod as its manifest describes it (security contexts,
sysctls, volumes, Secrets, probes), with Docker containers sharing a network namespace as the
pod. They can't check what needs a cluster, such as the `helm lookup` checks (kept passwords,
the `workload.kind` switch guard), NetworkPolicy enforcement or the Pod Security admission.
The node agents' setup Job runs against the bundled stack's API like the other pods; the
DaemonSet itself (host namespaces, host mount, autoregistration with PSK) is only checked as
rendered: try it on a cluster (e.g. kind with a few nodes). In remote mode the register Job and
the setup Job's central mode run against the bundled stack's API as a stand-in central server,
and the rendered proxy pod connects to the bundled server with its PSK; the Kubernetes template
itself (kube-state-metrics, node-exporter, the API through the proxy) needs a cluster. The
byte-identical default render is compared with an earlier commit of the chart
(`$env:ZABBIX_BASE_REF`, default the commit this feature was built on; skipped if git can't find
it). The template import Job and the template-sync container run against the bundled stack's
API too (imports, a second import that changes nothing, an edited item that lands, links, a
folder with a ConfigMap's `..data` layout); the PVC usage template's data (the kubelet's
`/stats/summary`) needs a cluster.
