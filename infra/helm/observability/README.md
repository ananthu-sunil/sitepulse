# SitePulse observability: Prometheus, kube-state-metrics, Grafana and Alertmanager (local Kind)

This chart collects and stores metrics for SitePulse on the local Kind cluster. It is deployed
only by the Argo CD Application `sitepulse-observability` (`infra/argocd/30-observability-application.yaml`)
into the namespace `observability`. Nothing in it is reachable from outside the cluster.

It is deliberately small: four components, no operator, no CRDs. Prometheus collects, stores and
evaluates the alert rules, kube-state-metrics reports Kubernetes object state, Grafana shows both on
a dashboard that is provisioned from Git ([Grafana](#grafana)), and Alertmanager sends alerts to
Slack ([Alerting](#alerting)). **Not included:** the Prometheus Operator, Node Exporter, cAdvisor,
log and trace collection.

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
| `alertmanager` | `alertmanager.observability.svc.cluster.local:9093` | `/metrics` |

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
| Alertmanager | `quay.io/prometheus/alertmanager:v0.35.1` | Official image from the Prometheus project, latest stable release (2026-11-24, [releases](https://github.com/prometheus/alertmanager/releases)). Same registry as Prometheus. |

Tags are pinned. The chart refuses `latest`, `main`, `master` and empty tags. CI checks the
Prometheus configuration and rules with the `promtool` of the same image, and the Alertmanager
configuration with the `amtool` of the same image.

## Chart structure

```text
infra/helm/observability/
├── Chart.yaml
├── values.yaml                        all settings, documented inline
├── dashboards/
│   └── sitepulse-overview.json        the Grafana dashboard (provisioned from Git)
├── rules/
│   └── sitepulse-alerts.yml           native Prometheus alert rules (10 alerts)
├── alertmanager/
│   └── alertmanager.yml               routing, grouping, inhibition, Slack receivers (no credentials)
└── templates/
    ├── _helpers.tpl                   labels, pinned-image guard, KSM collector -> API group map
    ├── prometheus-configmap.yaml      prometheus.yml (five scrape jobs, rule_files, Alertmanager address)
    ├── prometheus-rules.yaml          ConfigMap prometheus-rules (rules/*.yml)
    ├── prometheus.yaml                PVC prometheus-data, Service prometheus, Deployment prometheus
    ├── grafana.yaml                   PVC grafana-data, Service grafana, Deployment grafana
    ├── grafana-provisioning.yaml      ConfigMaps: datasource, dashboard provider, dashboards
    ├── alertmanager-configmap.yaml    ConfigMap alertmanager-config (alertmanager/alertmanager.yml)
    ├── alertmanager.yaml              Service alertmanager, Deployment alertmanager (no PVC)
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
[`infra/argocd/README.md`](../../argocd/README.md#15-observability-prometheus-kube-state-metrics-grafana-and-alertmanager).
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

**Scrape targets:** Status > Target health (<http://localhost:9090/targets>). All five jobs should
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
| `up` | 1 per healthy target, 0 per failing target (5 series). |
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

## Alerting

**Prometheus → Alertmanager → Slack.** Prometheus evaluates the alert rules every 15 s. When a
rule's condition has held for its `for` duration, Prometheus sends the alert to Alertmanager.
Alertmanager deduplicates, groups, inhibits and routes the alerts, then posts to a dedicated Slack
channel through an incoming webhook. Both run in this chart and are synced by the same Argo CD
Application. No Prometheus Operator, no `PrometheusRule` CRD.

```text
 Git: rules/sitepulse-alerts.yml           Git: alertmanager/alertmanager.yml
        |  ConfigMap prometheus-rules             |  ConfigMap alertmanager-config (no credentials)
        v  (mounted at /etc/prometheus-rules)     v
 Deployment prometheus ---- alerts ----> Deployment alertmanager (:9093, ClusterIP) ---- HTTPS ----> Slack
   rule_files, evaluation every 15s       group, dedupe, inhibit, route       ^          #sitepulse-alerts
                                                                              |
                         hand-made Secret alertmanager-slack (key webhook-url), mounted read-only
                         as /etc/alertmanager-secrets/slack-webhook-url, read via api_url_file
```

| Responsibility | Prometheus | Alertmanager |
|---|---|---|
| Decides **whether** something is wrong (PromQL, thresholds, `for`) | yes | no |
| Removes duplicates, **groups** related alerts into one message | no | yes |
| **Routes** by severity to a receiver, with timing per route | no | yes |
| **Inhibits** redundant alerts, applies **silences** | no | yes |
| Talks to Slack, retries failed deliveries, reports **resolved** | no | yes |

Prometheus finds Alertmanager at the static address
`alertmanager.observability.svc.cluster.local:9093`, like its scrape targets. It also scrapes
Alertmanager (job `alertmanager`) for delivery metrics.

### Alert rules

`rules/sitepulse-alerts.yml` is a native Prometheus rule file. The chart ships every `rules/*.yml`
unchanged as the ConfigMap `prometheus-rules`, and `prometheus.yml` loads them through
`rule_files: [/etc/prometheus-rules/*.yml]`. Changing a rule in Git changes the
`checksum/rules` annotation, so Argo CD restarts Prometheus with the new rules. The TSDB stays on
its PVC.

| Alert | Severity | Fires when | for |
|---|---|---|---|
| `PrometheusTargetMissing` | warning | Any scrape target has `up == 0`. | 5m |
| `SitePulseAPIDown` | critical | `up{job="sitepulse-server"} == 0` | 2m |
| `SitePulseWorkerMetricsDown` | critical | `up{job="sitepulse-worker"} == 0` | 3m |
| `SitePulseDeploymentReplicasUnavailable` | warning | `spec_replicas - available_replicas > 0` for a Deployment in `sitepulse`. | 10m |
| `SitePulseContainerRestarting` | warning | 3 or more restarts in 15 min of a container in `sitepulse` or `observability`. | 5m |
| `SitePulseHighAPIErrorRate` | warning | More than 5 % of API responses are 5xx (5 min window), with at least 20 requests. | 10m |
| `SitePulseHighAPILatency` | warning | API p95 above 1 s (5 min window, matched routes only), with at least 20 requests. | 10m |
| `SitePulseWorkerHeartbeatMissing` | critical | The worker endpoint answers (`up == 1`) but the heartbeat is older than 2 min or missing. | 2m |
| `SitePulseWorkerScanStalled` | warning | The last successful scan is more than 10 min old (and there has been one since the worker started). | 5m |
| `SitePulseHighScanFailureRate` | warning | More than 20 % of scans fail (10 min window), with at least 10 scans. | 10m |

Every rule has `severity`, `component` (`api`, `worker`, `kubernetes` or `prometheus`), `summary`,
`description` and a `runbook_url` that links to its section in [Investigating an alert](#investigating-an-alert).

How the rules avoid false or misleading alerts:
- **Startup and short outages:** every rule has a `for` duration that is longer than a normal
  rollout. The API Deployment waits for migrations, and Grafana's first start is covered by the
  10-minute replica rule and the restart rule, not by `up`.
- **No traffic:** ratios use `rate()/rate()`. With no traffic that is `0/0 = NaN`, and NaN never
  compares true. A minimum-traffic condition (`and sum(increase(...)) >= N`) also stops one failed
  request out of two from paging anyone.
- **Fresh starts:** the scan timestamps are `0` until the first scan. `SitePulseWorkerScanStalled`
  ignores `0`, otherwise every restart would look like 56 years without a scan.
- **No double alert for one cause:** `SitePulseWorkerHeartbeatMissing` requires `up == 1`. When
  the endpoint is down, only `SitePulseWorkerMetricsDown` fires. Alertmanager's inhibition handles
  the remaining overlaps (below).
- **Only real metrics:** `scripts/tests/check-alerting.py` checks every metric name against the
  instrumentation code and the kube-state-metrics series. Every alert is unit-tested with
  `promtool test rules` (`scripts/tests/prometheus/sitepulse-alerts.test.yml`), including the
  cases that must *not* fire.

**Known limitation:** the worker exports no "number of active targets" metric. If every target is
deliberately deactivated for more than 10 minutes, `SitePulseWorkerScanStalled` fires. Silence it
(below) for as long as monitoring is paused.

### Alertmanager configuration

`alertmanager/alertmanager.yml`, shipped unchanged as the ConfigMap `alertmanager-config`:

| Setting | Value | Meaning |
|---|---|---|
| Default receiver | `slack-default` | Anything without a known severity, for example a hand-made test alert. Neutral blue. |
| `severity="critical"` | `slack-critical` | Red. `group_wait: 10s`, reminder every **1h**. |
| `severity="warning"` | `slack-warning` | Yellow. `group_wait: 30s`, reminder every **4h**. |
| `group_by` | `[alertname, component]` | Three restarting Pods of the same component become one message. |
| `group_wait` | 30s (critical 10s) | How long to wait for related alerts before the first message. |
| `group_interval` | 5m | The earliest Alertmanager sends an update to a group (new or resolved alerts). |
| `repeat_interval` | 4h (critical 1h) | Reminder for a group that is still firing and unchanged. |
| `send_resolved` | true | A green "RESOLVED" message when the problem ends. |

**Inhibition** (suppress redundant alerts while a related critical alert fires):
1. `severity="critical"` suppresses `severity="warning"` with the **same `component`**. With the API
   down, its latency and error-rate warnings add nothing. With the worker down, the scan warnings
   cannot even be evaluated.
2. `SitePulseAPIDown` / `SitePulseWorkerMetricsDown` suppress `PrometheusTargetMissing` for the
   **same `job`**. You get the specific alert, not the generic one as well.

`equal` treats a missing label as equal. Give every test alert a `component`, otherwise a critical
test alert without one would also suppress other warnings that lack the label.

All three receivers post to the same webhook, and an incoming webhook is bound to one channel.
`channel: "#sitepulse-alerts"` documents the intent; Slack apps ignore channel overrides.

**Alertmanager storage:** a single replica with clustering disabled (`--cluster.listen-address=`).
It is replaced with `Recreate`, because two unclustered instances side by side would both notify.
Its only state, the silences and the notification log, is kept on a 64Mi `emptyDir` for 120h. That
survives container restarts but **not a new Pod** (a rollout or node change): active silences are
lost and a still-firing group may be notified once more. A PVC would avoid that, but it adds a
volume to protect and back up for very little benefit on a local, single-user cluster.

**Security and resources:** the same conventions as Prometheus. Non-root (`nobody`, uid 65534),
`RuntimeDefault` seccomp, read-only root filesystem, no privilege escalation, all capabilities
dropped, no ServiceAccount token. ClusterIP only, with no Ingress, NodePort or LoadBalancer.
Requests 10m CPU / 32Mi, limits 100m / 128Mi. Readiness `/-/ready`, liveness `/-/healthy`.

### Slack webhook Secret (before the sync)

1. In Slack, create a channel for SitePulse alerts only, for example `#sitepulse-alerts`.
2. Create a Slack app (<https://api.slack.com/apps> > Create New App > From scratch), open
   **Incoming Webhooks**, turn it on, then click **Add New Webhook to Workspace** and pick that
   channel. Copy the webhook URL (`https://hooks.slack.com/services/...`). It is a credential:
   anyone who has it can post to the channel.
3. Create the Secret by hand. Its name is **`alertmanager-slack`**, its key **`webhook-url`**, in
   the namespace `observability`. The commands below prompt for the URL without echoing it, so it
   ends up neither in your shell history nor in a file.

**PowerShell:**

```powershell
kubectl config current-context        # must print kind-sitepulse
$secure = Read-Host 'Slack incoming webhook URL' -AsSecureString
$url = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
kubectl create secret generic alertmanager-slack -n observability --from-literal=webhook-url=$url
Remove-Variable url, secure
```

**Bash/WSL:**

```bash
read -rsp 'Slack incoming webhook URL: ' SLACK_WEBHOOK_URL; echo
kubectl create secret generic alertmanager-slack -n observability --from-literal=webhook-url="$SLACK_WEBHOOK_URL"
unset SLACK_WEBHOOK_URL
```

Check it without printing the value: `kubectl get secret alertmanager-slack -n observability` should
show `DATA 1`. To rotate the URL, delete and recreate the Secret with the commands above (only this
Secret). The kubelet updates the mounted file within about a minute, and Alertmanager reads the file
on every send, so no restart is needed.

How the credential stays out of Git and away from Argo CD:
- The URL is **only** in the Secret. `alertmanager.yml` has `api_url_file:` (a path), never `api_url:`.
  `values.yaml` holds only the Secret's name and key. The ConfigMap therefore contains no credential.
- The Pod mounts the Secret as a read-only **file** (mode 0440, group `nobody`), not as an
  environment variable, so `kubectl describe pod` and process environments never show it.
  Alertmanager logs failed deliveries with the URL replaced by `<redacted>` (tested), and
  `/api/v2/status` shows only the file path (tested).
- The chart renders no Secret, and the AppProject does not allow Argo CD to manage Secrets. Argo CD
  only prunes resources it tracks, so it **never creates, overwrites, prunes or self-heals** this
  Secret.
- The volume is not `optional`. Without the Secret the Alertmanager Pod waits in
  `ContainerCreating`, which shows up in Argo CD as Progressing or Degraded, instead of running and
  silently never notifying. Prometheus and Grafana are unaffected.
- CI (`check-alerting.py`) fails if anything that looks like a Slack webhook URL is committed anywhere
  in the repository.

### What Git manages, what you create, what you never delete

| Resource | Managed by | Notes |
|---|---|---|
| Deployments, Services, ConfigMaps (`prometheus-config`, `prometheus-rules`, `alertmanager-config`, `grafana-*`), KSM RBAC | Git / Argo CD | Change them in Git. Self-heal undoes manual edits. |
| Namespace `observability` | You, once | Prerequisite. **Never delete it**: it holds the PVCs and the Secrets. |
| Secret `grafana-admin` | You, once | **Never regenerate it** casually: Grafana keeps the password it started with. |
| Secret `alertmanager-slack` | You, once | Recreate only to rotate the webhook. |
| PVC `prometheus-data`, PVC `grafana-data` | Git, with `Prune=false,Delete=false` | **Never delete them**: metrics history and Grafana's database. |
| Alertmanager silences | Alertmanager (emptyDir) | Lost when the Pod is replaced; recreate them if needed. |

### Deploy with Argo CD

No new Argo CD objects. The existing `sitepulse-observability` Application syncs Alertmanager and
the rules with the rest of the chart. The AppProject is unchanged, because the chart still renders
only ConfigMaps, Services and Deployments, and mounting an existing Secret into a Pod needs no Argo
CD permission. After the branch is merged to `main`:

```powershell
kubectl config current-context        # must print kind-sitepulse
# 1. The Secret (above), BEFORE the sync, so Alertmanager can start.
kubectl get secret alertmanager-slack -n observability
# 2. Argo CD picks up main within ~3 minutes (or click Refresh in the UI).
kubectl get application sitepulse-observability -n argocd -w     # wait for Synced / Healthy
kubectl get pods -n observability                                  # alertmanager-... 1/1 Running
```

Prometheus restarts once (new configuration and rules). Its data stays on `prometheus-data`.

If the server and worker images still predate Milestone 1 ([Rebuild the SitePulse images
first](#rebuild-the-sitepulse-images-first)), `SitePulseAPIDown` and `SitePulseWorkerMetricsDown`
fire for real within minutes, because those images have no metrics endpoints. Rebuild them first,
or treat those two alerts as your first test.

### Verify Alertmanager

```powershell
kubectl port-forward -n observability svc/alertmanager 9093:9093    # terminal 1
kubectl port-forward -n observability svc/prometheus 9090:9090      # terminal 2
```

| Check | Command (terminal 3) | Expected |
|---|---|---|
| Alertmanager healthy | `Invoke-WebRequest -UseBasicParsing http://localhost:9093/-/ready` | `200` |
| Configuration loaded | `(Invoke-RestMethod http://localhost:9093/api/v2/status).config.original` | Shows the routes; `api_url_file`, never a URL |
| Prometheus loaded the rules | `(Invoke-RestMethod http://localhost:9090/api/v1/rules).data.groups.rules \| Select-Object name, health, state` | 10 rules, `health` = `ok` |
| Prometheus talks to Alertmanager | `(Invoke-RestMethod http://localhost:9090/api/v1/alertmanagers).data.activeAlertmanagers` | `http://alertmanager.observability.svc.cluster.local:9093/api/v2/alerts` |
| Alerts sent / failed by Prometheus | PromQL `prometheus_notifications_sent_total`, `prometheus_notifications_errors_total` | errors stay 0 |
| Slack deliveries | PromQL `sum by (reason) (alertmanager_notifications_failed_total{integration="slack"})` | 0 |

The UIs: <http://localhost:9090/alerts> (rules and their state: inactive, pending, firing) and
<http://localhost:9093> (alerts as Alertmanager sees them, with silences).

### Test a notification (safe)

`amtool` ships in the Alertmanager image. A hand-made alert goes straight into Alertmanager and
exercises routing, grouping, inhibition and the real Slack delivery, without breaking anything.
`kubectl exec` runs the commands inside the Pod, so they need no port-forward. Test alerts resolve
by themselves after 5 minutes (`resolve_timeout`).

```powershell
$am = '--alertmanager.url=http://localhost:9093'
# 1. Routing (warning) and grouping: two alerts, ONE Slack message "[FIRING:2] SitePulseTestGrouping (warning)".
kubectl exec -n observability deploy/alertmanager -- amtool alert add alertname=SitePulseTestGrouping severity=warning component=test-group instance=a --annotation=summary="Test alert A" --annotation=description="Manual test, ignore" $am
kubectl exec -n observability deploy/alertmanager -- amtool alert add alertname=SitePulseTestGrouping severity=warning component=test-group instance=b --annotation=summary="Test alert B" --annotation=description="Manual test, ignore" $am
# 2. Routing (critical) and inhibition: the critical alert arrives in red; the warning with the same component is NOT sent.
kubectl exec -n observability deploy/alertmanager -- amtool alert add alertname=SitePulseTestCritical severity=critical component=test-inhibit --annotation=summary="Test critical" --annotation=description="Manual test, ignore" $am
kubectl exec -n observability deploy/alertmanager -- amtool alert add alertname=SitePulseTestSuppressed severity=warning component=test-inhibit --annotation=summary="Must not arrive" --annotation=description="Inhibited" $am
# 3. What Alertmanager did with them: receiver per alert, and "suppressed" for the inhibited one.
kubectl exec -n observability deploy/alertmanager -- amtool alert query --active --inhibited $am
```

Within about 30 seconds Slack shows **three** messages: `SitePulseTestGrouping` (yellow, 2 alerts),
`SitePulseTestCritical` (red), and nothing for `SitePulseTestSuppressed`. About 5 minutes later the
"RESOLVED" messages follow. Delivery to Slack is verified only once you see the messages in the
channel. The Alertmanager API only proves that Alertmanager tried.

To test the full path **Prometheus → Alertmanager**, look at a real alert in
<http://localhost:9090/alerts> going pending → firing, then in <http://localhost:9093>. Do not stop
SitePulse components to provoke one. The API and worker alerts are covered by the unit tests, and
the routing by the test above.

### Silence an alert

For planned work, or for `SitePulseWorkerScanStalled` while targets are deliberately paused:

```powershell
$am = '--alertmanager.url=http://localhost:9093'
kubectl exec -n observability deploy/alertmanager -- amtool silence add alertname=SitePulseWorkerScanStalled --duration=2h --author="$env:USERNAME" --comment="Targets paused for maintenance" $am
kubectl exec -n observability deploy/alertmanager -- amtool silence query $am
kubectl exec -n observability deploy/alertmanager -- amtool silence expire <silence-id> $am
```

The UI works as well (<http://localhost:9093> > New Silence). Silenced alerts still show in
Prometheus. Alertmanager only stops notifying. Silences are lost when the Alertmanager Pod is
replaced (emptyDir).

### Troubleshooting notification delivery

Work along the path. The first step that fails is where the problem is.

| Symptom | Cause and fix |
|---|---|
| Pod `ContainerCreating`, event `secret "alertmanager-slack" not found` | Create the Secret ([above](#slack-webhook-secret-before-the-sync)). The Pod starts by itself. |
| Rule `health` is `err` in `/api/v1/rules` | A PromQL runtime error (`lastError` field). CI's promtool checks should have caught syntax problems. |
| Rule `pending`, never `firing` | The `for` duration has not elapsed yet, or the condition flaps. Compare with the table above. |
| `activeAlertmanagers` empty, or `prometheus_notifications_errors_total` rising | Prometheus cannot reach `alertmanager.observability.svc.cluster.local:9093`. Run `kubectl get endpoints alertmanager -n observability`. |
| Alert in Alertmanager, state `suppressed` | Inhibited or silenced (`amtool alert query --inhibited --silenced` shows which). Working as intended. |
| Alert `active` but no Slack message | Wait `group_wait`. Then check `kubectl logs deploy/alertmanager -n observability` for `Notify attempt failed` (the URL is shown as `<redacted>`). |
| Log `unexpected status code 404` / `no_service` / `invalid_token` | The webhook was revoked or mistyped. Create a new webhook in Slack and recreate the Secret. |
| Log `no such host` / `i/o timeout` | The cluster has no outbound HTTPS to `hooks.slack.com`. Check the host's internet access and proxy. |
| `alertmanager_notifications_failed_total{reason="fileReadError"}` | The Secret file is missing or empty, or the key is not `webhook-url`. |
| Messages arrive, but in the wrong channel | An incoming webhook always posts to the channel it was created for. Create one for the dedicated channel. |
| Silences disappeared | The Pod was replaced (emptyDir). Recreate them. |

### Investigating an alert

#### PrometheusTargetMissing

A target is not being scraped. Open <http://localhost:9090/targets> and read `lastError` for the
job in the alert. `connection refused` or `no such host` means the Service or Pod is gone:
`kubectl get pods,svc -n <namespace>`. A `404` means the image has no `/metrics` endpoint (rebuild
it). For `kube-state-metrics`, also check `kubectl logs deploy/kube-state-metrics -n observability`.
For `alertmanager`, notifications are probably not being sent either. Check the Pod directly.

#### SitePulseAPIDown

```powershell
kubectl get pods -n sitepulse -l app.kubernetes.io/component=server
kubectl describe deploy/server -n sitepulse
kubectl logs deploy/server -n sitepulse --tail=100
```

Common causes: the database is unreachable (`kubectl get pods -n sitepulse -l app.kubernetes.io/component=postgres`),
the Pod is stuck in its `wait-for-migrations` init container (check the migration Job in Argo CD),
or an image that predates Milestone 1 (404 on `/metrics`).

#### SitePulseWorkerMetricsDown

```powershell
kubectl get pods -n sitepulse -l app.kubernetes.io/component=worker
kubectl logs deploy/worker -n sitepulse --tail=100
kubectl get endpoints worker-metrics -n sitepulse
```

No ready Pod means the worker crashed or cannot start (database, configuration). A running Pod
with empty endpoints means the readiness or label selector is wrong. A log line "Worker metrics
server could not start" means port 9464 is in use or misconfigured (`WORKER_METRICS_PORT`).

#### SitePulseDeploymentReplicasUnavailable

```powershell
kubectl get deploy -n sitepulse
kubectl describe deploy/<deployment> -n sitepulse          # conditions, events
kubectl get pods -n sitepulse -l app.kubernetes.io/component=<deployment>
```

Look for `ImagePullBackOff` (an image not loaded into Kind: `kind load docker-image ...`), `Pending`
(resources or PVC), init containers still waiting, or a crash loop. Argo CD's UI shows the same
events per resource.

#### SitePulseContainerRestarting

```powershell
kubectl get pods -n <namespace>
kubectl logs <pod> -n <namespace> -c <container> --previous     # the log of the crashed run
kubectl describe pod <pod> -n <namespace>                        # Last State: OOMKilled / Error, exit code
```

`OOMKilled` means the memory limit is too low. An error exit is the application failing at startup.
Liveness probe failures appear as events, and mean the process is too slow or hung.

#### SitePulseHighAPIErrorRate

In Grafana, look at **Requests per second by status code** and **by route**. PromQL:
`sum by (route, status_code) (rate(sitepulse_http_requests_total{status_code=~"5.."}[5m]))`. Then
`kubectl logs deploy/server -n sitepulse --tail=200`. 5xx responses on `/health` mean the
database is down (the probes count as traffic).

#### SitePulseHighAPILatency

PromQL: `histogram_quantile(0.95, sum by (le, route) (rate(sitepulse_http_request_duration_seconds_bucket[5m])))`
shows which route is slow. Usual causes: slow database queries, a saturated connection pool, or CPU
throttling at the 500m limit (`kubectl describe pod` shows the limits).

#### SitePulseWorkerHeartbeatMissing

The process answers HTTP but its heartbeat timer stopped, or the image does not export the
heartbeat. Check `kubectl logs deploy/worker -n sitepulse` and the image tag. A restart
(`kubectl rollout restart deployment/worker -n sitepulse`) restores service. Find the cause in the
logs first.

#### SitePulseWorkerScanStalled

Compare the heartbeat and the last successful scan on the dashboard panel **Worker liveness vs
progress**. A fresh heartbeat with an old scan means the scan loop is stuck or every scan fails.
Check `SitePulseHighScanFailureRate` and the worker logs. If there are deliberately no active
targets, silence the alert.

#### SitePulseHighScanFailureRate

A failure means a scan could not complete (`performScan` threw). A website being DOWN is a
successful scan. `kubectl logs deploy/worker -n sitepulse | Select-String "Scan failed"` shows the
error per target. Usually the database is unavailable, or targets were deleted while being scanned.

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
| Alerts or Slack problems | See [Troubleshooting notification delivery](#troubleshooting-notification-delivery). |
| Data gone after a restart | It should not be: the TSDB is on the PVC (tested). Check that `prometheus-data` is still Bound to the same volume. |

## Validation in CI

`.github/workflows/ci.yml`, on every pull request, without a cluster or credentials:

- `helm lint --strict` and `helm template` of this chart (job `helm`).
- `kubeconform -strict` against the Kubernetes 1.36.4 schemas (job `argocd`).
- `promtool check config` on the rendered `prometheus.yml` **and** the rendered rule files, mounted
  where the chart mounts them, run with the pinned Prometheus image. A missing or broken rule file
  fails here, and `helm template` already fails if `rules/` is empty.
- `promtool check rules` on `rules/sitepulse-alerts.yml`.
- `promtool test rules scripts/tests/prometheus/sitepulse-alerts.test.yml`: every alert fires with the
  expected labels and annotations after its `for` duration. It stays quiet while pending, when idle
  (0/0), at low traffic, on a fresh start (timestamp 0) and on a healthy system.
- `amtool check-config` on the rendered `alertmanager.yml`, run with the pinned Alertmanager image
  (the step fails if the chart deploys another one). No real webhook is needed, because the
  configuration only names the Secret file.
- `scripts/tests/check-alerting.py`:
  - the ten expected alerts, each with severity, component, `for`, summary, description and a
    runbook link to an existing README section;
  - only real metric names;
  - minimum-traffic guards on the ratios;
  - critical and warning routes to existing receivers, and the critical-inhibits-warning rule;
  - the webhook read only through `api_url_file` (never `api_url`);
  - **no Slack webhook URL committed anywhere in the repository**.
- `scripts/tests/check-grafana-dashboard.py`:
  - every dashboard is valid JSON, and every panel and query uses datasource `sitepulse-prometheus`;
  - only metric names that the server, worker and kube-state-metrics really export are used, checked against the `name:` fields in `server/src/metrics` and `worker/src/metrics`;
  - no CPU or memory metrics are used;
  - every query is parsed by the pinned Prometheus image, so PromQL errors fail CI.
- `scripts/tests/check-argocd.py`: the chart renders exactly the expected resources, ClusterIP
  Services, pinned official images, a protected PVC, 7-day retention, no Prometheus token, the five
  scrape jobs, and read-only KSM RBAC without Secrets, bound only to its ServiceAccount. For
  alerting, it also checks:
  - the rules ConfigMap is mounted and loaded by `rule_files`, and is identical to Git;
  - Prometheus sends alerts only to the Alertmanager Service;
  - Alertmanager is unclustered, non-root and read-only, with no PVC, no token and no exposure
    outside the cluster;
  - the `alertmanager-slack` Secret is mounted, not optional, exactly where `api_url_file` reads it,
    and not passed through environment variables.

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

**Alerting (Milestone 4)** was tested with Docker only, with throwaway containers on a private
Docker network and no Kubernetes cluster. The setup:
- Prometheus v3.13.7 with the chart's rendered `prometheus.yml` and rules.
- Alertmanager v0.35.1 with `alertmanager/alertmanager.yml` from Git, as uid 65534, read-only, no
  capabilities, reachable under the same DNS name as the Kubernetes Service. Its "Secret" file held
  a fake webhook pointing at a small local HTTP server that **stood in for Slack** and printed
  each payload.

Results:
- Prometheus loaded all 10 rules with `health: ok` and listed the Alertmanager as active.
- Alertmanager was healthy and ready, with clustering disabled. Its `/api/v2/status` showed the
  `api_url_file` path but never the URL.
- **Real alerts:** the SitePulse targets did not exist in this setup, so `SitePulseAPIDown`
  (after 2 min) and `SitePulseWorkerMetricsDown` (after 3 min) fired in Prometheus, reached
  Alertmanager, were routed to `slack-critical` and were posted with colour `danger` and the
  runbook link.
- **Job inhibition:** after 5 min, `PrometheusTargetMissing` fired for three jobs. The server and
  worker ones were `suppressed` by the specific alerts, and only the kube-state-metrics one was
  posted.
- **Grouping:** two test alerts with the same `alertname`/`component` arrived as one message,
  `[FIRING:2]`.
- **Severity routing:** the receivers were `slack-critical` (red), `slack-warning` (yellow) and
  `slack-default` (no severity).
- **Severity inhibition:** a warning with the same `component` as a firing critical alert was
  `suppressed` and not posted.
- **Silence:** `amtool silence add` suppressed the matching alert, and `silence expire` removed
  the silence.
- **Failed delivery** (stand-in stopped): Alertmanager logged `Notify attempt failed` with the URL
  shown as `<redacted>`. The webhook never appeared in its logs.

**Not verified:** delivery to a real Slack workspace, because no webhook was available. Follow
[Test a notification](#test-a-notification-safe) after creating the Secret. Also not verified:
Alertmanager in Kubernetes through Argo CD, and the Kubernetes-based alerts with real
kube-state-metrics data (those are covered by the promtool unit tests).

Not verified: the deployment on your own cluster (Prometheus, KSM and Grafana in Kubernetes through
Argo CD; Prometheus and KSM were tested that way in Milestone 2), the Kubernetes panels with real
kube-state-metrics data, and Prometheus behaviour at the 7-day or size limit.
