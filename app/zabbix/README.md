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

| | |
|---|---|
| Chart | `oci://ghcr.io/odickins/workloads/charts/zabbix` |
| Images | Upstream, unmodified, pinned by tag and digest in [chart/values.yaml](chart/values.yaml): `zabbix/zabbix-server-pgsql`, `zabbix-web-nginx-pgsql`, `zabbix-agent2`, `zabbix-java-gateway`, `zabbix-snmptraps` (`alpine-8.0.0`), `postgres:18-alpine` |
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
| `<release>-zabbix-node-agent-setup` | Job, Helm post-install/post-upgrade hook (`nodeAgent` with the in-cluster server only) | `setup` (curl: configures Zabbix over its API) |

- **Server pod.** The agent, Java gateway and trap receiver only make sense next to the server:
  the default "Zabbix server" host polls an agent at `127.0.0.1:10050`, the server reaches the
  Java gateway at `127.0.0.1:10052`, and snmptrapd hands traps to the server through a shared
  file. They all talk over the pod's loopback, and only the trapper port (10051) and the trap
  port are reachable from outside the pod. Only one server may run against a database (the chart
  doesn't use Zabbix's HA mode), so the server pod has one replica and is replaced with
  `Recreate`; `workload.kind: Singleton` adds failover between nodes.
- **Web pod.** The frontend is stateless (sessions live in the database), so it is a separate
  Deployment you can scale and roll independently of the server.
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
  --version 0.2.0 -n zabbix -f values.yaml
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
  --version 0.2.0 -n zabbix -f values.yaml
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
  helm upgrade zabbix oci://ghcr.io/odickins/workloads/charts/zabbix --version 0.2.0 -n zabbix -f values.yaml `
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
  --version 0.2.0 -n zabbix -f values.yaml --timeout 15m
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
then makes sure "No encryption" is accepted).

### The setup Job

`<release>-zabbix-node-agent-setup` runs after every install and upgrade, from the pinned
`curlimages/curl` image (no shell tools beyond busybox; `files/node-agent-setup.sh`). It waits
for the frontend's API through the `zabbix-web` Service (`nodeAgent.setup.timeoutSeconds`,
600: on a new install the schema and the Admin password come first; give Helm the time too,
`--timeout 15m`), authenticates (an API token, or one Admin login, below), then:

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

To send the nodes' data to another Zabbix server, set `nodeAgent.serverActive` (its trapper,
`host:port`, several comma separated). Then **the authentication must be chosen explicitly**,
or the render fails:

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
  same identity and key as the Secret;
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
| `nodeAgent.hostMetadata` | `k8s-node` | Sent by the agents at registration; the action matches hosts whose metadata contains it. |
| `nodeAgent.hostGroup` | `Kubernetes nodes` | Host group for the nodes (created when missing). |
| `nodeAgent.templates` | `[Linux by Zabbix agent active]` | Linked to every node, by name. `[]` = none. |
| `nodeAgent.psk.enabled` | `true` | Encrypt with a PSK. Remote server: `true` needs `existingSecret`; `false` = unencrypted. |
| `nodeAgent.psk.existingSecret` | `""` | Secret with keys `identity` and `psk` (32-512 hex digits). Empty: generated and kept (in-cluster server only). |
| `nodeAgent.nodeCidrs` | `[]` | Node address ranges let in to the trapper. Required with `networkPolicy.enabled` and the in-cluster server. |
| `nodeAgent.autoregistration.apiTokenSecret` | `{name: "", key: token}` | Secret with an API token of a Super admin for the setup Job (recommended). Empty name: the Job signs in as Admin with the admin Secret. |
| `nodeAgent.setup.enabled` | `true` | The setup Job (in-cluster server only). Kept for a day when it fails (`ttlSecondsAfterFinished`). |
| `nodeAgent.setup.timeoutSeconds` | `600` | How long the Job waits for the API. |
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

- **0.1.0 → 0.2.0** restarts the server and web pods once: their `checksum/scripts`
  annotation changes, because in 0.1.0 it hashed the whole scripts ConfigMap, whose
  `helm.sh/chart` label carries the chart version, and from 0.2.0 on it hashes the scripts only.
  Later chart version bumps alone don't restart them; changed scripts or settings still do.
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
rendered: try it on a cluster (e.g. kind with a few nodes).
