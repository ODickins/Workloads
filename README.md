# Workloads

Container images and Helm charts for self-hosted apps, kept together so each app can be built,
tested and deployed to Kubernetes from one place.

Each app is a Helm chart that deploys it with secure defaults, plus a Dockerfile that assembles
an image from upstream sources when the upstream images can't be used as they are.

## Apps

| App | What it is | Chart | Image base |
|---|---|---|---|
| [ftp-server](app/ftp-server/README.md) | FTPS + SFTP server with per-user homes and shared group folders, managed with the `ftp-user` command inside the pod | `oci://ghcr.io/odickins/workloads/charts/ftp-server` | [SFTPGo](https://github.com/drakkan/sftpgo) (AGPL-3.0) |
| [raw](app/raw/README.md) | Empty chart that installs the plain Kubernetes resources listed in values (objects or Helm template strings) as one release | `oci://ghcr.io/odickins/workloads/charts/raw` | None, deploys only what you list |
| [seaweedfs](app/seaweedfs/README.md) | S3 object storage with per-bucket user permissions and an admin web UI, managed with the `s3-user` command inside the pod | `oci://ghcr.io/odickins/workloads/charts/seaweedfs` | [SeaweedFS](https://github.com/seaweedfs/seaweedfs) (Apache-2.0) |
| [zabbix](app/zabbix/README.md) | Zabbix 8.0 LTS monitoring: server with agent 2, web frontend, optional Java gateway and SNMP traps; CloudNativePG or bundled PostgreSQL | `oci://ghcr.io/odickins/workloads/charts/zabbix` | Upstream [Zabbix](https://www.zabbix.com) images, no own image (AGPL-3.0) |

Charts are published to `oci://ghcr.io/odickins/workloads/charts/<app>` and images to
`ghcr.io/odickins/workloads/<app>`. An image is tagged with its chart's `appVersion`, so a chart
version always deploys the image released with it. Each app's README has an install example.

## Layout

```
app/
  <name>/
    image/    Dockerfile and any scripts baked into the image (optional: chart-only apps
              deploy upstream images)
    chart/    Helm chart (values.yaml documents every setting)
    tests/    End-to-end tests (Pester), run against local Docker
```

## Conventions

Every app follows these rules:

- **CIS aligned / Pod Security Standard "restricted":** non-root, read-only root filesystem, all
  capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp, no service account
  token. Charts must install into a namespace labelled
  `pod-security.kubernetes.io/enforce=restricted`.
- **Least exposure:** a NetworkPolicy is on by default, and admin APIs bind to loopback only.
- **Pinned upstream:** base images are referenced by tag *and* digest. Upstream software is not
  modified, only wrapped.
- **Workload kind is a choice:** charts can run as a `Deployment`, a `StatefulSet` or a
  [Singleton](https://github.com/ODickins/SingletonOperator) (`workload.kind` /
  `workload.apiVersion`).
- **Secrets:** generated once by the chart and kept across upgrades, or supplied with
  `existingSecret`. Nothing secret lives in the repo or in values files.
- **No environment specifics in the repo:** IPs, hostnames, storage classes and user names belong
  in your own values file, not in `values.yaml`.
- **Line endings:** shell scripts and Dockerfiles are LF (`.gitattributes`), so images built on
  Windows still work.

### Singleton storage

With `workload.kind: Singleton` a chart renders the operator's `spec.storage` (see
[Declaring a Singleton](https://github.com/ODickins/SingletonOperator/blob/main/docs/declaring-a-singleton.md#specstorage)).
The chart's values stay the same for every kind and map onto each storage entry:

| Chart value | `spec.storage` entry |
|---|---|
| claim name (`data`, `state`, ...) | `name`; the operator's claim is `<workload>-<name>` |
| `persistence.*.size` | `size` |
| `persistence.storageClassName` | `storageClassName` (left out when empty: the cluster default) |
| `persistence.accessModes` | `accessModes`, always set (default `[ReadWriteOnce]`) |
| `persistence.annotations` | `annotations` |
| `persistence.*.existingClaim` | `claimName`: take over a claim made by another kind (see below) |
| `workload.pvcRetentionWhenDeleted`: `Retain` / `Delete` | `retainOnDelete`: `true` / `false` |
| where the app's main container mounts the claim | `mountPath` |

In zabbix these values are under `database.bundled.persistence` (the bundled PostgreSQL's claim);
the Zabbix server itself has no claim.

- **Every container gets the claim.** The operator mounts each claim at `mountPath` in every
  container and init container of the pod, not only in those that use it. A container's own
  mount at that path is kept as written, so a chart gives containers that never need the data
  a `readOnly: true` mount there. Each app's README lists what its pod mounts.
- **Access modes:** the chart always sets them, so a Singleton behaves like a Deployment or
  StatefulSet with the same values, and claims made with `[ReadWriteOnce]` match their entry.
  For a new install on storage that supports it (most CSI drivers), `[ReadWriteOncePod]` also
  keeps a second pod on the same node (a debug pod, a backup job) off the claim. An existing
  claim's access modes can't change: setting them later only makes the Singleton report
  `ClaimSpecDiffers`.
- **`Delete` and `existingClaim`** can't be combined: `retainOnDelete: false` would give your own
  claim an owner reference to the Singleton, and it would be deleted with it.

#### Switching an installed release to or from Singleton

A Deployment's claim and the operator's claim have the same name (`<workload>-<name>`), but
neither kind takes over the other's claim by itself. Stop the old pod first (scale the
Deployment to 0, or suspend the Singleton) and wait until it is gone, so two pods never use the
data at once. Back up first.

- **Deployment → Singleton:** Helm deletes the Deployment and keeps its claims
  (`helm.sh/resource-policy: keep`). The operator mounts only a claim labelled for its
  Singleton; until then the Singleton reports `ClaimNameConflict` and its pod doesn't start.
  Label each claim once the old pod is gone:

  ```powershell
  kubectl -n <namespace> label pvc <workload>-<name> odickins.github.io/singleton=<workload>
  ```

- **Singleton → Deployment:** the Deployment would create claims that already exist, and Helm
  refuses an object it didn't make, so set each `existingClaim` to the Singleton's claim
  (`<workload>-<name>`). With `pvcRetentionWhenDeleted: Delete` the claims are owned by the
  Singleton and would be deleted with it, so the chart refuses the switch: first upgrade once
  more as a Singleton with `pvcRetentionWhenDeleted: Retain` (the operator then removes the
  owner references), then switch.
- **StatefulSet ↔ the others:** a StatefulSet's claims are named `<name>-<workload>-0`. To move
  them to a Deployment or Singleton, set `existingClaim` to them (and label them for a
  Singleton, as above); StatefulSets always create their own claims.

The chart's guards that look at the cluster (claims owned by a Singleton, and in zabbix the
other kind's claims and pods) need cluster access: `helm template` and `--dry-run=client`
skip them.

#### Upgrading from an operator build with `spec.volumeClaims`

The new operator's CRD drops `spec.volumeClaims` and `spec.persistentVolumeClaimRetentionPolicy`,
and the old CRD has no `spec.storage`, so there is no order that keeps the pods running: plan
the operator upgrade and the chart upgrades together and expect each Singleton with storage to
be down until its release is upgraded.

1. Upgrade the operator (and its CRD). Each existing Singleton with storage loses its claims
   from the spec: the operator recreates its pod, and the new pod is refused because its
   template still mounts a volume (`data`) that no longer exists. It stays down.
2. Upgrade each release with the new chart right away. Its `spec.storage` names the same claims
   (`<workload>-<name>`), which still carry the `odickins.github.io/singleton` label, so the pod
   starts on the same data.

Upgrading the chart first doesn't help: the old CRD drops `spec.storage` in the same way. The
data is safe throughout: the claims keep their names and labels. Owner references from
`pvcRetentionWhenDeleted: Delete` are released while the Singleton has no storage and added
again by the chart upgrade. Claims made by the old operator keep `[ReadWriteOnce]`, which is
what the chart sets by default, so nothing is reported. To check a release afterwards:

```powershell
(kubectl -n <namespace> get singleton <name> -o json | ConvertFrom-Json).status.conditions |
  Where-Object type -eq StorageBound
```

## Usage

Commands are shown for PowerShell; adjust paths for other shells.

### Build an image

```powershell
docker build -t <registry>/<name>:<version> app/<name>/image
docker push <registry>/<name>:<version>
```

### Test

Needs Docker, Helm and [Pester](https://pester.dev) 5 or later
(`Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser`).

```powershell
Invoke-Pester ./app/<name>/tests -Output Detailed
```

The tests build the image, run it with the same restrictions as the chart, render settings from
the chart itself, and clean up afterwards.

### Deploy

Keep your environment's settings in your own values file (outside this repo, or in your GitOps
repo):

```powershell
kubectl create namespace <name>
kubectl label namespace <name> pod-security.kubernetes.io/enforce=restricted
helm upgrade --install <name> oci://ghcr.io/odickins/workloads/charts/<name> `
  --version <chart version> -n <name> -f my-values.yaml
```

From a checkout instead of the registry, use `app/<name>/chart` as the chart, plus
`--set image.repository=... --set image.tag=...` for your own image build.

### Publish

[`.github/workflows/apps.yml`](.github/workflows/apps.yml) builds only the apps whose
`app/<name>/` folder changed:

| Event | What happens | Published |
|---|---|---|
| Pull request | Lint chart, run tests, build image | nothing |
| Merge/push to `main` | Same, then push the image | `<app>:main` (moves), `<app>:sha-<commit>` |
| Tag `<app>-v<version>` | Same, for that app only | `<app>:<appVersion>`, chart `<version>`, GitHub Release |

To release:

1. Bump `version` in `app/<name>/chart/Chart.yaml`. If the image changed, also bump
   `appVersion`, which becomes the image tag. Merge to `main`.
2. Tag the release:
   ```powershell
   git tag <name>-v<version>
   git push origin <name>-v<version>
   ```

A tag that doesn't match the chart's `version` fails, and a version is never published twice.
A chart-only release (same `appVersion`) reuses the existing image. Apps without
`image/Dockerfile` publish only the chart. Run the workflow manually
with "all" to rebuild every app.

Use released versions in production. `:main` and `:sha-*` images are for trying changes out, and
only apps that changed in a push get them.

Check the release notes that `helm install` prints: they show how to manage the app, and warn
about risky settings.

## Adding an app

1. If the upstream image can't run under the rules below as it is, create
   `app/<name>/image/Dockerfile`. Pin the base image by digest and end on a non-root `USER`.
   Otherwise reference the upstream images by tag and digest in the chart.
2. Create `app/<name>/chart`, with the security defaults above and the `workload.kind` choice.
   `app/ftp-server/chart` is a working example.
3. Add Pester tests in `app/<name>/tests` that run the images with the chart's restrictions.
4. Add the app to the table above.

## License

The contents of this repository are licensed under [Apache-2.0](LICENSE). Each image includes
upstream software under its own license (listed in the table above).
