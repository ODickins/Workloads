# seaweedfs

[← All workloads](../../README.md)

S3-compatible object storage built on [SeaweedFS](https://github.com/seaweedfs/seaweedfs),
hardened to the Kubernetes "restricted" Pod Security Standard: non-root, read-only root
filesystem, no capabilities.

- **Buckets** hold the objects. All data lives on one PersistentVolumeClaim.
- **Users** each have an access key and a secret key, and a permission per bucket: `read`,
  `write`, `readwrite` or `admin`. A user only sees the buckets they can read or administer
  (`write`-only buckets are not listed: drop-box clients must be given the bucket name).
- **Management** is done with the `s3-user` command inside the pod: add and delete users, set or
  rotate keys, grant and revoke permissions, create and delete buckets.
- **Admin web UI** (SeaweedFS's own) shows the cluster, buckets, users and policies and has a
  file browser. It requires a login (except its `/health` and `/metrics` endpoints).
- **TLS** comes from an Ingress in front, or from a Kubernetes Secret (for example one kept up
  to date by cert-manager) served by SeaweedFS itself.

| | |
|---|---|
| Chart | `oci://ghcr.io/odickins/workloads/charts/seaweedfs` |
| Image | `ghcr.io/odickins/workloads/seaweedfs` |
| Versions | The image tag equals the chart's `appVersion`. Pin the chart with `--version`. |

## How it runs

One pod, three containers from the same image:

| Container | Runs | Listens on |
|---|---|---|
| `server` | `weed server`: master, volume server and filer. `s3-user` runs here. | 127.0.0.1 only |
| `s3` | `weed s3`: the S3 API | 8333 (Service port `s3.port`) |
| `admin` | `weed admin`: the web UI | 12535 (Service port `admin.port`) |

The containers talk to each other over the pod's loopback. Only the S3 API and the admin UI are
meant to be reachable from outside the pod, and the NetworkPolicy allows nothing else in and
nothing out. (The S3 gateway's internal gRPC port, 18333, also listens on the pod IP; SeaweedFS
accepts calls to it only from inside the pod.)

## Example: behind an ingress controller with cert-manager

This example uses:

- **ingress-nginx** with a cert-manager `ClusterIssuer` named `letsencrypt`.
- **Hostnames** `s3.example.com` for the S3 API and `seaweedfs.example.com` for the admin UI.

### 1. Namespace

```powershell
kubectl create namespace seaweedfs
kubectl label namespace seaweedfs pod-security.kubernetes.io/enforce=restricted
```

### 2. Values

`values.yaml`. Everything else keeps the chart defaults (see [chart/values.yaml](chart/values.yaml)):

```yaml
persistence:
  data:
    size: 200Gi                     # all object data and metadata

s3:
  externalUrl: https://s3.example.com

ingress:
  s3:
    enabled: true
    className: nginx
    host: s3.example.com
    annotations:
      cert-manager.io/cluster-issuer: letsencrypt
      nginx.ingress.kubernetes.io/proxy-body-size: "0"         # no upload size limit
      nginx.ingress.kubernetes.io/proxy-request-buffering: "off"
    tls:
      - secretName: s3-example-com-tls
        hosts: [s3.example.com]
  admin:
    enabled: true
    className: nginx
    host: seaweedfs.example.com
    annotations:
      cert-manager.io/cluster-issuer: letsencrypt
      # The UI's session cookie is not marked Secure when TLS ends at the ingress, so browsers
      # must never use plain HTTP: ingress-nginx redirects to HTTPS and sends HSTS by default
      # when tls is set. With other controllers, turn both on.
    tls:
      - secretName: seaweedfs-example-com-tls
        hosts: [seaweedfs.example.com]

networkPolicy:
  # Only the ingress controller may connect.
  s3From:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: ingress-nginx
  adminFrom:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: ingress-nginx
```

To use the S3 API from other pods in the cluster as well, add them to `s3From` (or leave it
empty to allow any source) and point them at `http://seaweedfs.seaweedfs.svc:8333`.

### 3. Install or upgrade

The same command does both:

```powershell
helm upgrade --install seaweedfs oci://ghcr.io/odickins/workloads/charts/seaweedfs `
  --version 0.1.0 -n seaweedfs -f values.yaml
```

The notes printed after install list the URLs and management commands. They also warn about
risky settings, for example a LoadBalancer Service without TLS.

### 4. Admin UI

Open `https://seaweedfs.example.com` and sign in as `admin`. The password was generated into
the `seaweedfs-admin` Secret:

```powershell
kubectl -n seaweedfs get secret seaweedfs-admin -o jsonpath='{.data.password}' |
  ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) }
```

## Managing buckets and users

The pod is found by label (with `workload.kind: Singleton` the pod is simply named `seaweedfs`).
`kubectl exec` goes to the `server` container by default:

```powershell
$pod = kubectl -n seaweedfs get pod -l app.kubernetes.io/instance=seaweedfs -o name
```

```powershell
kubectl -n seaweedfs exec $pod -- s3-user bucket add photos
kubectl -n seaweedfs exec $pod -- s3-user bucket add backups
kubectl -n seaweedfs exec $pod -- s3-user add alice 'photos:readwrite,backups:read'   # prints the keys
kubectl -n seaweedfs exec $pod -- s3-user add backupjob backups:write                 # upload-only
kubectl -n seaweedfs exec $pod -- s3-user grant alice backups readwrite               # change one bucket
kubectl -n seaweedfs exec $pod -- s3-user revoke alice backups
kubectl -n seaweedfs exec $pod -- s3-user access alice photos:read                    # replace all (- = none)
kubectl -n seaweedfs exec $pod -- s3-user list
kubectl -n seaweedfs exec $pod -- s3-user bucket list
kubectl -n seaweedfs exec $pod -- s3-user passwd alice                                # new keys
kubectl -n seaweedfs exec $pod -- s3-user disable alice                               # enable undoes it
kubectl -n seaweedfs exec $pod -- s3-user del alice                                   # objects are kept
kubectl -n seaweedfs exec $pod -- s3-user bucket del backups                          # only if empty (incl. unfinished uploads)*
kubectl -n seaweedfs exec $pod -- s3-user bucket del backups --force                  # with all objects
```

\* The emptiness check is best effort: an upload that lands between the check and the delete
is deleted with the bucket. Revoke users' access first if uploads may still be running.

| Permission | Allows |
|---|---|
| `read` | list the bucket, download objects |
| `write` | upload (including multipart) and delete objects, but not list or download: a drop box |
| `readwrite` | `read` + `write` |
| `admin` | `readwrite` plus the bucket's settings (versioning, lifecycle, tagging, CORS and so on). Not its bucket policy or ACLs, which could grant access `s3-user` can't see or revoke; not object lock or retention, which could make data undeletable; not its quota; and not deleting or re-creating the bucket |

User names are up to 32 characters of `a-z`, `0-9`, `_` and `-` (`anonymous` is reserved: SeaweedFS
uses it for unsigned requests). Bucket names are 3-63 characters of `a-z`, `0-9` and `-`. Users can't create or delete buckets:
that is done with `s3-user bucket`. Deleting a bucket also removes it from every user's
permissions, and `s3-user bucket add` clears any `s3-user` permissions left on that name (for
example by a bucket deleted in the admin UI), so a new bucket starts with no access from
`s3-user` grants. Public (anonymous) access set in the admin UI is removed too, both when a
bucket is deleted and when it is created; `s3-user bucket list` shows it as `PUBLIC(...)`.
Public access given to all buckets (the UI's "All Buckets" scope) or to a name pattern is shown
too (`*:PUBLIC(...)` on the `anonymous` row of `s3-user list`), but not removed: `s3-user bucket
add` refuses to create a bucket it would make public until you remove it in the UI. The same
goes for policies attached to the `anonymous` identity that allow the name, and for any group
`anonymous` is in.
Policies made in the admin UI, and legacy identity "actions" given there, are not touched:
check them when you reuse a name. A bucket policy set in the UI is shown by `s3-user bucket list`
as `POLICY` (or `PUBLIC(policy)` when it allows everyone), and `s3-user list` shows
`(+bucket policy on <bucket>)` for each user it names (also through wildcards such as
`user/car*`). `s3-user add` refuses a user name that a bucket policy names, and `s3-user del`
reminds you of such policies: remove them in the UI. Policies or groups given to the `anonymous`
identity (used for unsigned requests) make access public: `s3-user list` shows that identity
whenever it has any, and `s3-user bucket list` marks buckets its policies allow as
`PUBLIC(anonymous policy)`. If `s3-user bucket del` is interrupted, run it again: when the
bucket is already gone it still clears the permissions left on its name.

Objects are private to the users with permissions on their bucket. Uploads that set an ACL
(`x-amz-acl` or `x-amz-grant-*` headers, e.g. `aws s3 cp --acl private` or rclone's `acl` option),
single or multipart, are refused with "Access Denied": don't configure clients to send ACLs.

`add` and `passwd` generate a secret key and print it once. To choose the secret key yourself
(16-128 characters of `A-Z a-z 0-9 + / = . _ -`), pipe it in. Never pass it as an argument:

```powershell
'<secret key>' | kubectl -n seaweedfs exec -i $pod -- s3-user passwd alice
```

Users and permissions can also be changed in the admin UI. `s3-user` keeps each user's bucket
permissions in one IAM policy named `s3-user-<user>`; edit those with `s3-user`. Policies made in
the UI are left alone and counted in `s3-user list`, as are service accounts (extra keys that act
with a user's permissions), and group memberships are shown. `s3-user passwd` removes a user's
service accounts; `s3-user del` removes its service accounts and group memberships, so a new
user of the same name starts clean. Permissions given in the UI as legacy identity "actions" are
not shown by `s3-user list`. Users and buckets created in the UI with names `s3-user` doesn't
accept (e.g. with dots or capitals) must be managed in the UI.

### Connecting a client

Any S3 client works with path-style addressing and any region name, for example the AWS CLI:

```powershell
$env:AWS_ACCESS_KEY_ID = '<access key>'
$env:AWS_SECRET_ACCESS_KEY = '<secret key>'
aws --endpoint-url https://s3.example.com --region us-east-1 s3 cp ./file.txt s3://photos/
```

Virtual-host style addressing (`https://photos.s3.example.com`) needs `s3.domainName` and a
wildcard DNS name and certificate.

## Notes

- **Single pod:** one master and a LevelDB filer store on a ReadWriteOnce volume, so the chart
  runs one pod (`Recreate`). For failover between nodes use `workload.kind: Singleton`
  (see the [repo README](../../README.md#conventions)). This chart is not a replicated
  SeaweedFS cluster: back up the volume.
- **Singleton storage:** the claim `seaweedfs-data` (or the `existingClaim`) becomes
  the Singleton's `spec.storage` entry, mounted at `/data`; `persistence.*` and
  `workload.pvcRetentionWhenDeleted` map onto it as described in the
  [repo README](../../README.md#singleton-storage). The operator mounts the claim into every
  container of the pod, so with a Singleton the `s3` container, which only talks to the filer
  and never needs the data, gets it too: the chart mounts it read-only there. `server` and
  `admin` use it as with the other kinds. For a new install on storage that supports it,
  `persistence.accessModes: [ReadWriteOncePod]` also keeps any other pod off the claim.
- **Switching `workload.kind`** on an installed release: stop the old pod first and wait until
  it is gone. Deployment → Singleton: label the claim once the old pod is gone (the operator
  won't use it otherwise; the Singleton waits with `ClaimNameConflict`):
  ```powershell
  kubectl -n seaweedfs label pvc seaweedfs-data odickins.github.io/singleton=seaweedfs
  ```
  Singleton → Deployment: set `persistence.data.existingClaim: seaweedfs-data` (Helm won't
  adopt a claim it didn't make). With `pvcRetentionWhenDeleted: Delete` the chart refuses this
  while the Singleton owns the claim: upgrade once more as a Singleton with `Retain` first. A
  StatefulSet's claim (`data-seaweedfs-0`) moves the same way, with `existingClaim`. Details:
  [repo README](../../README.md#switching-an-installed-release-to-or-from-singleton).
- **Volume size limit:** SeaweedFS stores objects in volume files and gives each bucket its
  own. With `server.volumeSizeLimitMB: 0` the limit is chosen at first start from the size of
  the filesystem behind `/data` (size / 100, 64-1024 MiB, like `weed mini`) and then kept, so a
  small volume still has room for many buckets. Each new bucket starts with one volume. With
  provisioners that don't enforce the PVC size (hostPath, local-path), that filesystem is the
  node's disk: set `server.volumeSizeLimitMB` to about the PVC size / 100 instead.
- **TLS without an ingress:** set `tls.s3: true` (and `tls.admin: true` if the UI is exposed)
  with `tls.existingSecret`. The S3 API reloads a renewed certificate by itself; the admin UI
  needs a pod restart. Without `existingSecret` the chart creates a self-signed certificate,
  kept across upgrades (with GitOps tools that render without cluster access, use
  `existingSecret`: otherwise every render makes a new one).
- **Admin password:** generated into the `seaweedfs-admin` Secret on first install and kept
  after that (changing `admin.username` later has no effect). To change the login, edit the
  Secret and restart the pod: every restart also signs out all admin UI sessions. With GitOps tools that render without cluster access, provide it
  through `admin.existingSecret`. Turn the UI off with `admin.enabled: false`.
- **Admin UI metrics:** `/metrics` on the admin port answers without a login (Prometheus
  metrics, including the SeaweedFS version). Limit who reaches the port with
  `networkPolicy.adminFrom`, or block the path at the ingress.
- **Inside the pod**, the master, volume and filer APIs on 127.0.0.1 have no authentication.
  Every container in the pod can use them: that is how `s3-user` and the S3 gateway work. Don't
  add containers you don't trust to this pod.

## Development

```powershell
docker build -t seaweedfs:dev image
Invoke-Pester ./tests -Output Detailed     # builds and tests the image in local Docker
```
