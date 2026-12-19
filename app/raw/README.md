# raw

[← All workloads](../../README.md)

An empty Helm chart: it installs the plain Kubernetes resources you list in your values file and
nothing else. Use it to manage a handful of manifests (ConfigMaps, Secrets, RBAC, CRD instances,
a one-off Deployment...) as one Helm release, with upgrades, rollbacks and `helm uninstall`.

| | |
|---|---|
| Chart | `oci://ghcr.io/odickins/workloads/charts/raw` |
| Images | None: the chart deploys only what you list |

By default it renders nothing.

## Values

| Value | Default | What it does |
|---|---|---|
| `resources` | `~` (none) | The resources to install: a list, or a map whose keys only name the entries. |
| `commonLabels` | `{}` | Labels added to every resource. A resource's own label wins on a clash. |
| `commonAnnotations` | `{}` | Annotations added to every resource, the same way. |

Each entry in `resources` is either:

- **an object:** a YAML map with `apiVersion`, `kind` and `metadata.name`, installed as written;
- **a string:** a Helm template, rendered with `tpl`, so `{{ .Release.Name }}`,
  `{{ .Release.Namespace }}` and `{{ .Values.<anything> }}` work. It can hold several documents
  separated by `---`.

Every object is checked before anything is installed: an entry without `apiVersion`, `kind` or
`metadata.name` fails the render with its position (`resources[2]`, `resources.settings`,
`resources[0] (document 2)`). Objects without `metadata.namespace` go into the release namespace
(`helm -n`). `generateName` is not supported: Helm cannot track objects without a fixed name.

YAML reads some bare words as other types: quote names like `no`, `on`, `y` or `123`.

## Install

```powershell
helm upgrade --install my-resources oci://ghcr.io/odickins/workloads/charts/raw `
  --version 0.1.0 -n my-namespace --create-namespace -f my-values.yaml
```

### Example: a list

```yaml
token: change-me   # any extra value can be used from a template string

commonLabels:
  team: platform

resources:
  - apiVersion: v1
    kind: ConfigMap
    metadata:
      name: app-settings
    data:
      LOG_LEVEL: info

  - |
    apiVersion: v1
    kind: Secret
    metadata:
      name: {{ .Release.Name }}-token
    stringData:
      token: {{ .Values.token | quote }}
    ---
    apiVersion: rbac.authorization.k8s.io/v1
    kind: Role
    metadata:
      name: {{ .Release.Name }}-reader
    rules:
      - apiGroups: [""]
        resources: ["configmaps"]
        verbs: ["get", "list"]
```

### Example: a map, split over several values files

Helm merges maps across values files but replaces lists, so use a map when a base file is
extended or overridden per environment. Keys only name the entries; they are installed in key
order (Helm then orders them by kind).

```yaml
# base.yaml
resources:
  settings:
    apiVersion: v1
    kind: ConfigMap
    metadata:
      name: app-settings
    data:
      LOG_LEVEL: info
  debug-tools:
    apiVersion: v1
    kind: ConfigMap
    metadata:
      name: debug-tools
    data:
      ENABLED: "true"
```

```yaml
# production.yaml
resources:
  settings:
    data:
      LOG_LEVEL: warn     # changes one field
  debug-tools: null       # drops the entry
```

```powershell
helm upgrade --install my-resources oci://ghcr.io/odickins/workloads/charts/raw `
  --version 0.1.0 -n my-namespace -f base.yaml -f production.yaml
```

## Notes

- **Secrets:** a Secret written into a values file is stored in that file and in the release.
  Keep such values files out of git, or pass the secret with `--set` from a vault, or use a
  secrets operator and list only its custom resource here.
- **Custom resources:** CRDs and their instances can't be in the same release on a fresh cluster
  (the instance can't be validated before the CRD exists). Install the CRDs first, in their own
  release.
- **Taking over existing objects:** Helm refuses to manage objects it didn't create. Add the
  `meta.helm.sh/release-name` and `meta.helm.sh/release-namespace` annotations and the
  `app.kubernetes.io/managed-by: Helm` label to the live object first.
- **Pod Security:** this chart adds no security settings. Workloads you list must meet the
  namespace's policy themselves (see the repo [conventions](../../README.md#conventions)).

## Tests

```powershell
Invoke-Pester ./app/raw/tests -Output Detailed
```

They render the chart with helm and check the output: objects and template strings, list and
map values (including overrides across values files), common labels and annotations, and the
errors for invalid entries. Only helm is needed, no Docker.
