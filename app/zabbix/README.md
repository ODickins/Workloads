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
  --version 0.1.1 -n zabbix -f values.yaml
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
  --version 0.1.1 -n zabbix -f values.yaml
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
  helm upgrade zabbix oci://ghcr.io/odickins/workloads/charts/zabbix --version 0.1.1 -n zabbix -f values.yaml `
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
- **JMX:** `javaGateway.enabled: true`. Add your JMX ports to `networkPolicy.serverEgress`.
- **ICMP:** pings work without capabilities: the pod copies `fping` to a plain file and sets the
  safe sysctl `net.ipv4.ping_group_range`. NetworkPolicy can't describe ICMP, so whether pings
  leave the pod depends on the CNI plugin. `server.icmpPing: false` turns this off.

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
otherwise: change the password in the UI afterwards if you like. With several web replicas,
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
