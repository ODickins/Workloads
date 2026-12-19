# ftp-server

[← All workloads](../../README.md)

An FTPS and SFTP server built on [SFTPGo](https://github.com/drakkan/sftpgo), hardened to the
Kubernetes "restricted" Pod Security Standard: non-root, read-only root filesystem, no
capabilities.

- **Users** have their own home folder.
- **Groups** are shared folders. Each group appears as `/<group>` inside every member's home.
  Users can't see other users' homes or groups they aren't in.
- **Management** is done with the `ftp-user` command inside the pod: add, delete, reset
  password, change groups, lift bans.
- **Brute-force protection:** failed logins get the client IP banned for a while.
- **TLS** comes from a Kubernetes Secret, for example one kept up to date by cert-manager.
  Renewals are picked up without a restart.

| | |
|---|---|
| Chart | `oci://ghcr.io/odickins/workloads/charts/ftp-server` |
| Image | `ghcr.io/odickins/workloads/ftp-server` |
| Versions | The image tag equals the chart's `appVersion`. Pin the chart with `--version`. |

## Example: public server behind a NAT firewall

This example uses:

- **Public IP** `203.0.113.10` on the firewall, NATed to a load balancer IP `192.168.1.50` in the
  cluster (MetalLB or similar).
- **Ports** 990 for FTPS (implicit TLS), 22 for SFTP, and 50000-50009 for FTP passive data.
- **Hostname** `ftp.example.com`, with a certificate from cert-manager.

### 1. Namespace

```powershell
kubectl create namespace ftp-server
kubectl label namespace ftp-server pod-security.kubernetes.io/enforce=restricted
```

### 2. Certificate (cert-manager)

`certificate.yaml`:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ftp-server
  namespace: ftp-server
spec:
  secretName: ftp-server-tls-acme
  dnsNames:
    - ftp.example.com
  issuerRef:
    kind: ClusterIssuer
    name: letsencrypt     # your issuer
```

FTP and SFTP don't serve HTTP, so use an issuer with a DNS-01 solver. A wildcard or multi-name
certificate works too: the server presents the same certificate on every name.

```powershell
kubectl apply -f certificate.yaml
```

### 3. Values

`values.yaml`. Everything else keeps the chart defaults (see [chart/values.yaml](chart/values.yaml)):

```yaml
service:
  type: LoadBalancer
  loadBalancerIP: 192.168.1.50
  externalTrafficPolicy: Local    # keeps real client IPs (needed for bans and FTP data checks)

ftps:
  port: 990                       # implicit TLS

sftp:
  port: 22

passive:
  address: 203.0.113.10           # public IP announced to FTP clients for data connections
  min: 50000
  max: 50009                      # 10 ports = 10 transfers at once

tls:
  existingSecret: ftp-server-tls-acme

persistence:
  data:
    size: 50Gi                    # user homes and group folders
```

### 4. Firewall

Forward these ports from `203.0.113.10` to `192.168.1.50`, keeping the same port numbers:

| Port | Use |
|---|---|
| 990/tcp | FTPS |
| 22/tcp | SFTP |
| 50000-50009/tcp | FTP passive data (the server tells clients these exact ports) |

Use DNAT only, so the source IP is kept. If the firewall masquerades (rewrites) the source,
every client appears to come from the same IP. Then one bad actor can get everyone banned, and
FTP can't tell clients' data connections apart.

### 5. Install or upgrade

The same command does both:

```powershell
helm upgrade --install ftp-server oci://ghcr.io/odickins/workloads/charts/ftp-server `
  --version 0.2.1 -n ftp-server -f values.yaml
```

The notes printed after install list the management commands. They also warn about risky
settings, for example a missing `passive.address`.

## Managing users

The pod is found by label (with `workload.kind: Singleton` the pod is simply named `ftp-server`):

```powershell
$pod = kubectl -n ftp-server get pod -l app.kubernetes.io/instance=ftp-server -o name
```

```powershell
kubectl -n ftp-server exec $pod -- ftp-user add usera groupfolder1     # prints a generated password
kubectl -n ftp-server exec $pod -- ftp-user add userb 'groupfolder1,groupfolder2'
kubectl -n ftp-server exec $pod -- ftp-user list
kubectl -n ftp-server exec $pod -- ftp-user group list
kubectl -n ftp-server exec $pod -- ftp-user groups userb groupfolder2  # replace groups (- = none)
kubectl -n ftp-server exec $pod -- ftp-user passwd usera               # new generated password
kubectl -n ftp-server exec $pod -- ftp-user del userb                  # home kept under deleted/
kubectl -n ftp-server exec $pod -- ftp-user ban list
kubectl -n ftp-server exec $pod -- ftp-user ban del 198.51.100.7
```

To set a password yourself (at least 12 characters), pipe it in. Never pass it as an argument:

```powershell
'<long password>' | kubectl -n ftp-server exec -i $pod -- ftp-user passwd usera
```

Clients connect with:

- **FTPS:** `ftp.example.com`, port 990, implicit TLS (in FileZilla: "Require implicit FTP over TLS").
- **SFTP:** `ftp.example.com`, port 22.

## Notes

- **LAN clients** that can't reach the public IP from inside (no NAT hairpin) can be told the
  internal address instead:
  ```yaml
  passive:
    ipOverrides:
      - networks: [192.168.0.0/16]
        ip: 192.168.1.50
  ```
- **k3s ServiceLB (klipper)** rewrites client IPs. Use `service.type: NodePort` with
  `externalTrafficPolicy: Local` and `nodePortEqualsPort: true` instead. All ports must then be
  in 30000-32767, and the firewall maps 990 → e.g. 30990.
- **Single node at a time:** the server keeps its users in SQLite on a ReadWriteOnce volume, so it
  runs one pod (`Recreate`). For failover between nodes use `workload.kind: Singleton`
  (see the [repo README](../../README.md#conventions)).
- **Singleton storage:** the claims `ftp-server-state` and `ftp-server-data` (or the
  `existingClaim`s) become the Singleton's `spec.storage` entries, mounted at `/var/lib/sftpgo`
  and `/srv/sftpgo`; `persistence.*` and `workload.pvcRetentionWhenDeleted` map onto them as
  described in the [repo README](../../README.md#singleton-storage). The operator mounts each
  claim into every container of the pod; this pod has only the `sftpgo` container, which uses
  both. For a new install on storage that supports it, `persistence.accessModes:
  [ReadWriteOncePod]` also keeps any other pod off the claims.
- **Switching `workload.kind`** on an installed release: stop the old pod first and wait until
  it is gone. Deployment → Singleton: label both claims once the old pod is gone (the operator
  won't use them otherwise; the Singleton waits with `ClaimNameConflict`):
  ```powershell
  kubectl -n ftp-server label pvc ftp-server-state ftp-server-data odickins.github.io/singleton=ftp-server
  ```
  Singleton → Deployment: set `persistence.state.existingClaim: ftp-server-state` and
  `persistence.data.existingClaim: ftp-server-data` (Helm won't adopt claims it didn't make).
  With `pvcRetentionWhenDeleted: Delete` the chart refuses this while the Singleton owns the
  claims: upgrade once more as a Singleton with `Retain` first. StatefulSet claims
  (`state-ftp-server-0`, `data-ftp-server-0`) move the same way, with `existingClaim`. Details:
  [repo README](../../README.md#switching-an-installed-release-to-or-from-singleton).
- **Admin password:** generated into the `ftp-server-admin` Secret and used only by `ftp-user`
  over the pod's loopback. With GitOps tools that render without cluster access, provide it
  through `admin.existingSecret`.

## Development

```powershell
docker build -t ftp-server:dev image
Invoke-Pester ./tests -Output Detailed     # builds and tests the image in local Docker
```

Set `$env:FTP_TEST_KUBE_CONTEXT` to a kube context (e.g. a kind cluster with the Singleton CRD)
to also install the chart (Docker is still needed) as each workload kind, in throwaway namespaces, and check that an
upgrade with the same values changes nothing.
