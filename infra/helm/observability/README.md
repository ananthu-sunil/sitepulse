# SitePulse observability: Prometheus, kube-state-metrics and Grafana (local Kind)

This chart collects and stores metrics for SitePulse on the local Kind cluster. It is deployed
only by the Argo CD Application `sitepulse-observability` (`infra/argocd/30-observability-application.yaml`)
into the namespace `observability`. Nothing in it is reachable from outside the cluster.

It is deliberately small: three components, no operator, no CRDs. Prometheus collects and stores,
kube-state-metrics reports Kubernetes object state, and Grafana shows both on a dashboard that is
provisioned from Git ([Grafana](#grafana)). **Not included:** Alertmanager, alert rules, the
Prometheus Operator, Node Exporter, cAdvisor. Those belong to later milestones.

## Why two components

| | Prometheus | kube-state-metrics (KSM) |
|---|---|---|
| What it is | A time-series database that **pulls** ("scrapes") `/metrics` endpoints on a schedule and lets you query the history with PromQL. | An exporter that **reads Kubernetes objects** from the API server and turns their state into metrics. |
| Answers | "How many requests did the API serve in the last hour, how many scans failed, when did the worker last scan?" | "How many replicas does each Deployment want vs. have? Which Pods are Running, Pending or restarting? Which nodes exist?" |
| Data source | The four scrape targets below. | The Kubernetes API (list and watch). |
| Stores data | Yes, on a PersistentVolumeClaim. | No. It only exposes the current state; Prometheus stores it. |

kube-state-metrics does **not** measure CPU, memory or disk usage of nodes or containers. That is
the job of Node Exporter and cAdvisor (kubelet), which are out of scope here. KSM reports what
Kubernetes *knows about objects*: their spec and status.

## Architecture

```text
                         GitHub main
                              |
                           Argo CD
             +----------------+----------------+
             |                                 |
   Application: sitepulse          Application: sitepulse-observability
   (project sitepulse)              (project sitepulse-observability)
             |                                 |
     namespace: sitepulse              namespace: observability
             |                                 |
   Service server :3000           Deployment prometheus  ---- PVC prometheus-data (2Gi)
   Service worker-metrics :9464   Service prometheus :9090 (ClusterIP)
             ^                     Deployment kube-state-metrics
             |                     Service kube-state-metrics :8080 (ClusterIP)
             |                                 |          |
             +----------- Prometheus scrapes --+          +--> Kubernetes API (list/watch,
                                                                read-only ClusterRole)
```

| Job | Target | Path |
|---|---|---|
| `prometheus` | `localhost:9090` | `/metrics` |
| `sitepulse-server` | `server.sitepulse.svc.cluster.local:3000` | `/metrics` |
| `sitepulse-worker` | `worker-metrics.sitepulse.svc.cluster.local:9464` | `/metrics` |
| `kube-state-metrics` | `kube-state-metrics.observability.svc.cluster.local:8080` | `/metrics` |

The server is scraped through its own ClusterIP Service, **never through the client's Nginx**:
Nginx answers `/api/metrics` with 404 on purpose (Milestone 1). The worker's Service
`worker-metrics` is added to `infra/helm/sitepulse` for this milestone. It is ClusterIP only, so it
does not make port 9464 reachable from your machine.

Targets are **static** (fixed Service DNS names). Prometheus therefore needs no Kubernetes service
discovery and no Kubernetes API access at all: it runs without a ServiceAccount token.

## Versions

| Component | Image | Why this version |
|---|---|---|
| Prometheus | `quay.io/prometheus/prometheus:v3.13.7` | Official image. v3.13 is the current **LTS** line, supported until 2027-07-31 ([release cycle](https://prometheus.io/docs/introduction/release-cycle/)); v3.13.7 is its latest patch ([releases](https://github.com/prometheus/prometheus/releases)). The newer v3.17.0 was two days old at the time of writing. |
| kube-state-metrics | `registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0` | Official image, latest release ([releases](https://github.com/kubernetes/kube-state-metrics/releases)). The [compatibility matrix](https://github.com/kubernetes/kube-state-metrics#compatibility-matrix) pairs it with client-go v1.37; the maintainers support only the latest release. The cluster runs Kubernetes v1.36.4. |
| Grafana | `grafana/grafana:13.4.0` | Official Grafana OSS image, latest stable release (2026-12-08, [releases](https://github.com/grafana/grafana/releases)). |

Tags are pinned. The chart refuses `latest`, `main`, `master` and empty tags. CI checks the
Prometheus configuration with the `promtool` of the same image.

## Chart structure

```text
infra/helm/observability/
├── Chart.yaml
├── values.yaml                        all settings, documented inline
├── dashboards/
│   └── sitepulse-overview.json        the Grafana dashboard (provisioned from Git)
└── templates/
    ├── _helpers.tpl                   labels, pinned-image guard, KSM collector -> API group map
    ├── prometheus-configmap.yaml      prometheus.yml (the four scrape jobs)
    ├── prometheus.yaml                PVC prometheus-data, Service prometheus, Deployment prometheus
    ├── grafana.yaml                   PVC grafana-data, Service grafana, Deployment grafana
    ├── grafana-provisioning.yaml      ConfigMaps: datasource, dashboard provider, dashboards
    └── kube-state-metrics.yaml        ServiceAccount, ClusterRole, ClusterRoleBinding, Service, Deployment
```

## Prometheus storage and retention

- **PVC `prometheus-data`**: 2Gi on the cluster's default StorageClass (`standard` on Kind).
  Deployment strategy `Recreate`, because the volume is ReadWriteOnce and the TSDB is locked by one
  process.
- **Retention**: `--storage.tsdb.retention.time=7d`. In addition, `--storage.tsdb.retention.size=1536MB`
  is a safety net so a full volume can never stop Prometheus: the oldest data is deleted first when
  either limit is reached.
- **Protected from Argo CD**: `argocd.argoproj.io/sync-options: Prune=false,Delete=false`, the same
  protection as the PostgreSQL volume. Removing the PVC from Git or deleting the Application does
  not delete the data. Delete it by hand to start over:
  `kubectl delete pvc prometheus-data -n observability` (destroys the stored metrics).
- Scrape interval 15 s, timeout 10 s.
- Resources: requests 100m CPU / 256Mi, limits 500m / 512Mi. kube-state-metrics: 10m / 64Mi,
  limits 200m / 256Mi.
- A `checksum/config` annotation on the Pod template rolls Prometheus whenever `prometheus.yml`
  changes.

Both run as non-root (uid 65534) with a read-only root filesystem, no privilege escalation and all
capabilities dropped.

## kube-state-metrics RBAC

KSM needs a **cluster-wide** view: Nodes and Namespaces are cluster-scoped, and the Pods and
Deployments it reports live in every namespace. A namespaced Role cannot grant that, so it gets a
ClusterRole. That ClusterRole is kept as narrow as possible:

- It has a **dedicated ServiceAccount** `kube-state-metrics`, not `default`. The ClusterRoleBinding
  `sitepulse-kube-state-metrics` binds only that ServiceAccount.
- It grants only `list` and `watch`, which is all KSM uses (it keeps an informer cache, so it never
  needs `get`). No create, update, patch or delete.
- It covers **only the enabled collectors**. KSM is started with
  `--resources=deployments,jobs,namespaces,nodes,persistentvolumeclaims,pods,replicasets,services`,
  and the ClusterRole is generated from the same list (`kubeStateMetrics.collectors`):

  | API group | Resources |
  |---|---|
  | core (`""`) | namespaces, nodes, persistentvolumeclaims, pods, services |
  | `apps` | deployments, replicasets |
  | `batch` | jobs |

- **No Secrets** (and no ConfigMaps). Upstream's example ClusterRole includes Secrets because KSM's
  default collector list does. Here the chart refuses `secrets` and `configmaps` as collectors.
- **No `tokenreviews`/`subjectaccessreviews`**. Upstream needs those only for the optional
  `--auth-filter` mode, which is not enabled.

Check it on the cluster:

```powershell
kubectl auth can-i list pods --as=system:serviceaccount:observability:kube-state-metrics -A      # yes
kubectl auth can-i list secrets --as=system:serviceaccount:observability:kube-state-metrics -A   # no
kubectl auth can-i delete pods --as=system:serviceaccount:observability:kube-state-metrics -A    # no
```

## Deployment (GitOps)

Argo CD deploys this chart. Do not `helm install` it. The Argo CD side is described in
[`infra/argocd/README.md`](../../argocd/README.md#15-observability-prometheus-and-kube-state-metrics).
Short version, after the branch is merged to `main`:

```powershell
kubectl config current-context          # must print kind-sitepulse
kubectl create namespace observability --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f infra/argocd/
kubectl get application sitepulse-observability -n argocd -w
```

The namespace is created by hand on purpose: the AppProject does not allow Argo CD to create
Namespaces (a cluster-scoped kind), and the Application has no `CreateNamespace=true`.

### Rebuild the SitePulse images first

The server's and worker's metrics endpoints come from Milestone 1. The `:kind` images on your
cluster may predate it: until they are rebuilt, `up{job="sitepulse-server"}` and
`up{job="sitepulse-worker"}` are `0` (the server answers `/metrics` with 404, and nothing listens on
9464 in the worker). From the repository root:

```powershell
docker build -f docker/server/Dockerfile -t sitepulse-server:kind .
docker build -f docker/worker/Dockerfile -t sitepulse-worker:kind .
kind load docker-image sitepulse-server:kind sitepulse-worker:kind --name sitepulse
kubectl rollout restart deployment/server deployment/worker -n sitepulse
kubectl rollout status deployment/server -n sitepulse --timeout=300s
kubectl rollout status deployment/worker -n sitepulse --timeout=300s
```

The restart is needed because the tag stays `:kind`, so neither Kubernetes nor Argo CD sees a
change. The worker-metrics Service is still internal after this: port 9464 is not reachable from the
host.

## Access Prometheus

```powershell
kubectl port-forward -n observability svc/prometheus 9090:9090
```

Leave it running and open <http://localhost:9090>. The Service is ClusterIP, so port-forward is the
only way in, from your machine only.

**Scrape targets:** Status > Target health (<http://localhost:9090/targets>). All four jobs should
be `UP`. From the command line, in a second terminal:

```powershell
(Invoke-RestMethod http://localhost:9090/api/v1/targets).data.activeTargets |
  Select-Object @{n='job';e={$_.labels.job}}, health, scrapeUrl, lastError
```

## Useful PromQL

Paste into the Graph page. They return data once the targets have been scraped at least once
(15 s), and the SitePulse ones only with the rebuilt images.

| Query | Shows |
|---|---|
| `up` | 1 per healthy target, 0 per failing target (4 series). |
| `up{job="sitepulse-server"}` | Is the API server being scraped? |
| `up{job="sitepulse-worker"}` | Is the worker being scraped? |
| `sitepulse_http_requests_total` | Requests per method, route template and status. |
| `sum by (route) (rate(sitepulse_http_requests_total[5m]))` | Requests per second per route. |
| `histogram_quantile(0.95, sum by (le, route) (rate(sitepulse_http_request_duration_seconds_bucket[5m])))` | p95 latency per route. |
| `sitepulse_scans_total` | Scans by `outcome` (`success`, `failure`). |
| `time() - sitepulse_worker_last_successful_scan_timestamp_seconds` | Seconds since the last successful scan. |
| `time() - sitepulse_worker_last_heartbeat_timestamp_seconds` | Seconds since the worker's last heartbeat. |
| `kube_pod_status_phase{namespace="sitepulse"} == 1` | Current phase of each SitePulse Pod. |
| `kube_pod_container_status_restarts_total{namespace="sitepulse"}` | Container restarts. |
| `kube_deployment_status_replicas_available` | Available replicas per Deployment. |
| `kube_deployment_spec_replicas - kube_deployment_status_replicas_available` | Missing replicas (should be 0). |
| `kube_node_info` | The node, its kubelet and container-runtime versions. |

The server's `/health` and `/ready` counters grow by themselves: Kubernetes' probes call them.

## Grafana

Grafana draws the dashboards. It is a third component of this chart, managed by the same Argo CD
Application, in the same namespace. It only **reads** from Prometheus and stores nothing about
metrics itself.

```text
 Git: infra/helm/observability/dashboards/*.json, templates/grafana-provisioning.yaml
        |  Argo CD sync
        v
 ConfigMaps grafana-datasources, grafana-dashboard-providers, grafana-dashboards
        |  mounted read-only into the Pod
        v
 Deployment grafana (grafana/grafana:13.4.0, :3000) ---- PVC grafana-data (1Gi): users, sessions
        |  datasource "Prometheus", uid sitepulse-prometheus (server-side queries)
        v
 http://prometheus.observability.svc.cluster.local:9090
```

**Version:** `grafana/grafana:13.4.0`, the official Grafana OSS image and the latest stable release
(2026-12-08, [releases](https://github.com/grafana/grafana/releases)). The tag is pinned exactly; the
chart refuses `latest`.

### Provisioning (nothing is created in the UI)

Grafana's native [file provisioning](https://grafana.com/docs/grafana/latest/administration/provisioning/)
reads three ConfigMaps at startup (`templates/grafana-provisioning.yaml`):

| ConfigMap | Mounted at | Content |
|---|---|---|
| `grafana-datasources` | `/etc/grafana/provisioning/datasources` | One datasource: Prometheus at `http://prometheus.observability.svc.cluster.local:9090`, **uid `sitepulse-prometheus`**, default, read-only (`editable: false`), `access: proxy` (the Grafana server queries Prometheus; your browser never talks to it). |
| `grafana-dashboard-providers` | `/etc/grafana/provisioning/dashboards` | A `file` provider: folder "SitePulse", path `/etc/grafana/dashboards/sitepulse`, `allowUiUpdates: false`, `disableDeletion: true`. |
| `grafana-dashboards` | `/etc/grafana/dashboards/sitepulse` | Every `dashboards/*.json` file of this chart, included with `.Files.Glob`. |

The fixed datasource uid is what makes this reproducible: every panel in the JSON refers to
`sitepulse-prometheus` instead of an ID that Grafana would generate. No sidecar, no download from
grafana.com, no API calls.

Grafana's default plugin preinstallation is disabled with `GF_PLUGINS_PREINSTALL_DISABLED=true`.
The image otherwise attempts to download 21 default plugins from grafana.com at startup; those
requests time out in SitePulse's cluster and delay startup. SitePulse uses only Grafana's built-in
Prometheus datasource, so no separately installed plugins are required. This setting leaves the
existing datasource and dashboard provisioning in place.

**Changing a dashboard:** edit the JSON in Git and merge. The `checksum/provisioning` annotation
changes, so Argo CD rolls the Pod and Grafana loads the new file. You can explore and use
"Save as" in the UI, but the provisioned dashboard itself cannot be overwritten or deleted there:
Git is the source of truth. To design a panel interactively, build it in a scratch dashboard,
export the JSON and copy it into the file.

### Security

The same conventions as Prometheus: non-root (the image's `grafana` user, uid 472, with
`fsGroup: 472` for the volume), `RuntimeDefault` seccomp, no privilege escalation, all capabilities
dropped, read-only root filesystem (logs go to stdout, `/tmp` is a small `emptyDir`), and
`automountServiceAccountToken: false`. It uses the namespace's default ServiceAccount, with no
token and no RBAC, because Grafana never talks to the Kubernetes API. The Service is ClusterIP
only. Anonymous access, sign-up, usage reporting and update checks are disabled.

The **admin password is never in Git**. The Deployment reads it from the Secret `grafana-admin`
(key `admin-password`) with `secretKeyRef`. The chart renders no Secret, and the AppProject would not
allow one anyway.

`grafana-data` (1Gi) keeps Grafana's SQLite database (users, preferences, sessions). It has the
same `Prune=false,Delete=false` protection as `prometheus-data`. Dashboards and the datasource are
**not** stored there; they come from Git on every start.

### Grafana admin Secret (before the first sync)

Create it once, by hand, in the `observability` namespace. A random password, never printed or
saved to a file:

**PowerShell:**

```powershell
kubectl create namespace observability --dry-run=client -o yaml | kubectl apply -f -
$bytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$pw = -join ($bytes | ForEach-Object { $_.ToString('x2') })
kubectl create secret generic grafana-admin -n observability --from-literal=admin-password=$pw
$pw | Set-Clipboard                     # paste it into your password manager now
Remove-Variable pw, bytes
```

**Bash/WSL:**

```bash
kubectl create namespace observability --dry-run=client -o yaml | kubectl apply -f -
pw="$(openssl rand -hex 24)"
kubectl create secret generic grafana-admin -n observability --from-literal=admin-password="$pw"
echo "store it now: $pw"; unset pw
```

Read it back later without printing it to the screen:

```powershell
$b64 = kubectl get secret grafana-admin -n observability -o jsonpath='{.data.admin-password}'
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) | Set-Clipboard; Remove-Variable b64
```

Without the Secret, the Grafana Pod stays in `CreateContainerConfigError` (the rest of the chart is
unaffected).

Grafana uses the password only when it **creates** its database on the first start. To change it
later, update the Secret **and** reset it in Grafana, because the database on the PVC keeps the old one:

```powershell
kubectl exec -n observability deploy/grafana -- grafana cli --homepath /usr/share/grafana admin reset-admin-password "<new password>"
```

### Access Grafana

```bash
kubectl port-forward -n observability svc/grafana 3000:3000
```

Open <http://localhost:3000>, log in as **`admin`** with the password from the Secret. The dashboard is
under **Dashboards > SitePulse > SitePulse — Application & Infrastructure Overview**, or directly at
<http://localhost:3000/d/sitepulse-overview>. **Connections > Data sources > Prometheus > Test**
should say "Successfully queried the Prometheus API".

**First start is slow:** Grafana 13 creates its database with about 770 SQLite migrations. In testing
on Docker Desktop (WSL2) that took 11.5 minutes; later restarts took 20 seconds. The Deployment has a
`startupProbe` that allows up to 20 minutes, so Kubernetes does not kill it half-way. The Argo CD
Application shows `Progressing` until then.

### The dashboard

`dashboards/sitepulse-overview.json`: **"SitePulse — Application & Infrastructure Overview"**, uid
`sitepulse-overview`, last hour, refresh every 30 s, 21 panels in three rows. `$__rate_interval` is
Grafana's rate window, at least four scrape intervals (the datasource sets `timeInterval: 15s`).

**API server**

| Panel | Query |
|---|---|
| Request rate | `sum(rate(sitepulse_http_requests_total[$__rate_interval]))` |
| 5xx error ratio | `(sum(rate(sitepulse_http_requests_total{status_code=~"5.."}[$__rate_interval])) or vector(0)) / clamp_min(sum(rate(sitepulse_http_requests_total[$__rate_interval])), 1e-9)` |
| Latency p95 | `histogram_quantile(0.95, sum by (le) (rate(sitepulse_http_request_duration_seconds_bucket[$__rate_interval])))` |
| Requests in progress | `sum(sitepulse_http_requests_in_progress)` |
| Requests per second by route / by status code | `sum by (route) (rate(sitepulse_http_requests_total[$__rate_interval]))`, same `by (status_code)` |
| Latency p50 / p95 / p99, p95 by route | `histogram_quantile(q, sum by (le[, route]) (rate(sitepulse_http_request_duration_seconds_bucket[$__rate_interval])))` |

**Worker**

| Panel | Query |
|---|---|
| Worker heartbeat age | `time() - max(sitepulse_worker_last_heartbeat_timestamp_seconds)` |
| Last scan age (any outcome) | `time() - max(sitepulse_worker_last_scan_timestamp_seconds > 0)` |
| Last successful scan age | `time() - max(sitepulse_worker_last_successful_scan_timestamp_seconds > 0)` |
| Scan failure ratio | `sum(rate(sitepulse_scans_total{outcome="failure"}[$__rate_interval])) / clamp_min(sum(rate(sitepulse_scans_total[$__rate_interval])), 1e-9)` |
| Scans per second: success vs failure | `sum by (outcome) (rate(sitepulse_scans_total[$__rate_interval]))` |
| Scan duration p50 / p95 | `histogram_quantile(q, sum by (le) (rate(sitepulse_scan_duration_seconds_bucket[$__rate_interval])))` |
| Worker liveness vs progress | heartbeat age and last successful scan age on one graph |

**Alive vs. working:** the heartbeat comes from its own 5 s timer, so a fresh heartbeat only proves
the process is running. The last-successful-scan age proves scans complete. Heartbeat fresh but
successful-scan age climbing means the worker is alive but not doing its job. `> 0` hides the
timestamps' initial value 0, so "never scanned yet" shows "No data" instead of 56 years. With no
active targets, there are no scans, so both scan ages grow on purpose.

**Kubernetes and scrape health** (kube-state-metrics and Prometheus' own `up`)

| Panel | Query |
|---|---|
| Scrape targets | `up` (UP/DOWN per job) |
| SitePulse Pods by phase | `sum by (phase) (kube_pod_status_phase{namespace="sitepulse"}) > 0` |
| PersistentVolumeClaims | `max by (namespace, persistentvolumeclaim) (kube_persistentvolumeclaim_status_phase{namespace=~"sitepulse\|observability", phase="Bound"})` |
| Deployments: desired vs available | `kube_deployment_spec_replicas{namespace="sitepulse"}` and `kube_deployment_status_replicas_available{namespace="sitepulse"}` |
| Container restarts (last hour) | `sum by (pod, container) (increase(kube_pod_container_status_restarts_total{namespace="sitepulse"}[1h]))` |
| Missing replicas and total restarts | `sum by (deployment) (spec - available)` and `sum by (pod, container) (kube_pod_container_status_restarts_total{...})` |

There are **no CPU or memory panels**: Node Exporter and cAdvisor are not deployed, so those
metrics do not exist here. `scripts/tests/check-grafana-dashboard.py` fails if one is added.

### Troubleshooting Grafana

| Symptom | Cause and fix |
|---|---|
| Pod `CreateContainerConfigError` | The Secret `grafana-admin` (key `admin-password`) is missing. Create it (above); the Pod starts by itself. |
| Pod `Running` but not ready for many minutes on the first start | Database migrations. `kubectl logs deploy/grafana -n observability` shows `Executing migration`. Wait; the startup probe allows 20 minutes. |
| Pod `Pending` | `kubectl describe pvc grafana-data -n observability`. On Kind the volume binds when the Pod is scheduled. |
| Login fails | The password in the Secret was changed after the first start. Reset it with `grafana cli ... reset-admin-password` (above). |
| Panels show "No data" for the server/worker | Check `up` in the "Scrape targets" panel. If the SitePulse jobs are DOWN, rebuild the images (above). |
| Datasource error "connection refused" | Prometheus is not ready: `kubectl get pods -n observability`. |
| Dashboard missing | `kubectl logs deploy/grafana -n observability` and search for `provisioning.dashboard`. A JSON syntax error is logged there (CI would have caught it). |
| `permission denied` on `/var/lib/grafana` | The volume is not writable for uid 472. The chart sets `fsGroup: 472`; check that the Pod's `securityContext` was not changed. |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `up{job="sitepulse-server"} == 0` with `404 Not Found` | The server image predates Milestone 1. Rebuild and load it (above). |
| `up{job="sitepulse-worker"} == 0` with `connection refused` | Same for the worker image. If the image is new, check `kubectl logs deploy/worker -n sitepulse` for "Worker metrics server could not start". |
| Worker target `no such host` | The Service `worker-metrics` is missing: the `sitepulse` Application has not synced the new chart yet (`kubectl get svc worker-metrics -n sitepulse`). |
| `sitepulse-observability` shows `namespaces "observability" not found` | Create the namespace (above), then refresh the Application. |
| `... is not permitted in project sitepulse-observability` | A kind outside the AppProject whitelist. Only ConfigMap, PVC, Service, ServiceAccount, Deployment, ClusterRole and ClusterRoleBinding are allowed. |
| Prometheus Pod `Pending` | `kubectl describe pvc prometheus-data -n observability`. On Kind the volume binds when the Pod is scheduled. |
| KSM logs `forbidden` | A collector was enabled without matching RBAC. The chart generates both from `kubeStateMetrics.collectors`, so this means the templates were edited by hand. |
| Grafana problems | See [Troubleshooting Grafana](#troubleshooting-grafana). |
| Data gone after a restart | It should not be: the TSDB is on the PVC (tested). Check that `prometheus-data` is still Bound to the same volume. |

## Validation in CI

`.github/workflows/ci.yml`, on every pull request, without a cluster or credentials:

- `helm lint --strict` and `helm template` of this chart (job `helm`).
- `kubeconform -strict` against the Kubernetes 1.36.4 schemas (job `argocd`).
- `promtool check config` on the rendered `prometheus.yml`, run with the pinned Prometheus image.
- `scripts/tests/check-grafana-dashboard.py`:
  - every dashboard is valid JSON, and every panel and query uses datasource `sitepulse-prometheus`;
  - only metric names that the server, worker and kube-state-metrics really export are used, checked against the `name:` fields in `server/src/metrics` and `worker/src/metrics`;
  - no CPU or memory metrics are used;
  - every query is parsed by the pinned Prometheus image, so PromQL errors fail CI.
- `scripts/tests/check-argocd.py`: the chart renders exactly the expected resources, ClusterIP
  Services, pinned official images, a protected PVC, 7-day retention, no Prometheus token, the four
  scrape jobs, and read-only KSM RBAC without Secrets, bound only to its ServiceAccount.

## What was verified

On a **separate, throwaway** Kind cluster (Kubernetes v1.36.4, Argo CD v3.6.6; not your `sitepulse`
cluster), with images built from this branch and both Applications pointed at the branch:

- `kubectl apply -f infra/argocd/` after creating the namespace: both Applications Synced and Healthy.
- All four targets `up`. Every query in the table above returned data, and the scan counter and
  last-scan timestamp moved after a target was created.
- KSM logged no RBAC errors. `kubectl auth can-i` gave the results shown above.
- Prometheus kept its samples across `kubectl rollout restart`. Self-heal restored a manually scaled
  kube-state-metrics in 6 s. `/api/metrics` through Nginx stayed 404.

**Grafana (Milestone 3)** was tested with Docker only, with no Kubernetes cluster involved:
- PostgreSQL, the Milestone 1 server and worker images, and Prometheus with the chart's rendered
  `prometheus.yml`. Network aliases equal to the Kubernetes DNS names, so the rendered datasource URL
  worked unchanged.
- Grafana 13.4.0 with the chart's rendered provisioning files, as uid 472, with a read-only root
  filesystem and no capabilities.

Results:
- Anonymous requests got 401.
- The datasource was provisioned read-only with uid `sitepulse-prometheus` as the default, and its
  health check passed.
- The dashboard loaded from the file into the "SitePulse" folder as a provisioned dashboard.
- All 20 API and worker queries returned real data through Grafana's query API. The 7 Kubernetes
  queries were empty, as expected without kube-state-metrics.
- The first start took 11.5 minutes (migrations) and a restart took 20 s, hence the startup probe.

Not verified: the deployment on your own cluster (Prometheus, KSM and Grafana in Kubernetes through
Argo CD; Prometheus and KSM were tested that way in Milestone 2), the Kubernetes panels with real
kube-state-metrics data, and Prometheus behaviour at the 7-day or size limit.
