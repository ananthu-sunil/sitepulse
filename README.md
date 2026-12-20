# SitePulse

SitePulse is a website monitoring application that periodically checks configured websites, records their availability and response performance, and exposes the collected monitoring data through an HTTP API.

The project is designed as a production-oriented learning project, with an emphasis on clean architecture, explicit boundaries, reliable background processing, database persistence, automated testing, and reproducible containerized development.

---

## Overview

SitePulse monitors configured website targets on a recurring schedule.

For each monitored target, the system can record:

- HTTP status code
- Response time
- Availability
- Scan timestamp
- Scan errors such as timeouts or network failures

The collected scan history is persisted in PostgreSQL and can be queried through the API.

The current system provides:

- Target management
- Background website scanning
- Scan persistence
- Scan history
- Target health calculations
- HTTP API
- PostgreSQL persistence
- Automated tests using a real PostgreSQL test database
- Production-style Docker images
- Docker Compose orchestration
- Explicit database migrations

---

## Architecture

SitePulse is organized as a small monorepo with separate application responsibilities.

```text
                         ┌──────────────────┐
                         │      Client      │
                         │   React + Vite   │
                         └────────┬─────────┘
                                  │
                                  ▼
                         ┌──────────────────┐
                         │      Nginx       │
                         │   Static Server  │
                         └────────┬─────────┘
                                  │
                                  ▼
                         ┌──────────────────┐
                         │      Server      │
                         │ Express HTTP API │
                         └────────┬─────────┘
                                  │
                                  ▼
                         ┌──────────────────┐
                         │   PostgreSQL     │
                         │    Database      │
                         └────────▲─────────┘
                                  │
                                  │
                         ┌────────┴─────────┐
                         │      Worker      │
                         │ Scan Scheduler   │
                         └────────┬─────────┘
                                  │
                                  ▼
                           Monitored Websites
```

The shared backend package contains database access, scanning, migration, and health-related functionality used by both the server and worker.

**[View the complete SitePulse architecture](ARCHITECTURE.md)**: diagrams and explanations of the application, CI/CD, AWS infrastructure, Kubernetes/GitOps and observability.

The same source code and Dockerfiles support three independent environments. Each builds or
obtains its own images; the image artifacts are not shared:

| Environment | Deployment | Database | Monitoring |
|---|---|---|---|
| Local development | Docker Compose (`compose.yml`), images built locally | PostgreSQL container | – |
| AWS production | GitHub Actions → Amazon ECR (SHA-tagged images) → SSM Run Command → Docker Compose on one EC2 host | Amazon RDS for PostgreSQL (private subnets) | CloudWatch logs, alarms and dashboard → SNS email |
| Local Kubernetes | Kind cluster with locally built images loaded by `kind load`, Helm charts synced from Git by Argo CD | PostgreSQL Deployment with a PVC | Prometheus, kube-state-metrics, Grafana, Alertmanager → Slack |

The Kubernetes environment is not deployed by the pipeline and does not use ECR. Its Prometheus
stack is separate from the CloudWatch monitoring of AWS production, which does not scrape the
application's Prometheus metrics.

**Status:** AWS production was previously deployed and verified by the project owner, then shut down to avoid ongoing
costs. No AWS production endpoint is currently running. The local Kind environment runs only when
it is started. See [Environment status](ARCHITECTURE.md#environment-status).

---

## Monorepo Structure

```text
sitepulse/
├── backend/
│   ├── src/
│   │   ├── config/
│   │   ├── db/
│   │   ├── health/
│   │   └── scanner/
│   ├── package.json
│   └── tsconfig.json
│
├── client/
│   ├── src/
│   ├── package.json
│   └── vite.config.ts
│
├── server/
│   ├── src/
│   │   ├── config/
│   │   ├── db/
│   │   ├── health/
│   │   └── targets/
│   ├── package.json
│   └── tsconfig.json
│
├── worker/
│   ├── src/
│   ├── package.json
│   └── tsconfig.json
│
├── docker/
│   ├── client/
│   │   └── Dockerfile
│   ├── server/
│   │   └── Dockerfile
│   ├── worker/
│   │   └── Dockerfile
│   └── postgres/
│       └── init/
│
├── nginx/
├── compose.yml
├── .env.example
├── package.json
└── package-lock.json
```

---

## Workspace Responsibilities

### `backend`

`@sitepulse/backend` is the shared backend library.

It contains functionality that should not belong specifically to the HTTP server or worker process, including:

- Database access
- Target repositories
- Scan repositories
- Scan history queries
- Scanner implementation
- Scan orchestration
- Health calculations
- Database migrations

The server and worker consume this package through the npm workspace.

---

### `server`

The Express application exposes the HTTP API.

Responsibilities include:

- HTTP routing
- Request validation
- HTTP response handling
- Target management endpoints
- Scan history endpoints
- Health/status endpoints

The server does not contain the background scheduling logic.

---

### `worker`

The worker is responsible for periodic monitoring.

Responsibilities include:

- Loading active monitored targets
- Running scan cycles
- Performing website scans
- Persisting scan results
- Repeating scans at the configured interval
- Graceful shutdown

The worker operates independently from the HTTP server.

---

### `client`

The client is the SitePulse monitoring dashboard, built with React, TypeScript and Vite:

- **Overview:** monitored, operational and down websites, average response time and uptime (24 h),
  status distribution, monitors that need attention and the most recent checks.
- **Monitors:** search and status filter, latest response time, trend, 24 h uptime and last check;
  add a monitor (validated in the browser and by the API).
- **Monitor details:** status, HTTP status, response time, 24 h uptime and average, failures in a
  row, check history bars, a response-time chart, the last 100 checks, and pause/resume.
- **Incidents** and **Settings:** current outages, API connectivity and the theme; incident history,
  deleting monitors and authentication are clearly marked as not available, because the API does
  not offer them yet.

Everything shown comes from the existing API; nothing is simulated. Architecture, API contracts,
development, tests and limitations: [`client/README.md`](client/README.md).

---

## Technology Stack

### Backend

- TypeScript
- Node.js
- Express
- PostgreSQL
- `pg`
- Zod

### Frontend

- React
- TypeScript
- Vite
- React Router
- Vitest, Testing Library and jsdom (tests)

### Testing

- Vitest
- Supertest
- PostgreSQL test database

### Infrastructure

- Docker
- Docker Compose
- Nginx
- PostgreSQL

---

# Running SitePulse Locally

There are two primary ways to work with SitePulse:

1. Run the application components directly on the host machine.
2. Run the complete stack through Docker Compose.

For reproducing the complete application environment, Docker Compose is the recommended approach.

---

# Prerequisites

For local development, install:

- Node.js 24+
- npm
- PostgreSQL

For the containerized setup, install:

- Docker
- Docker Compose

Docker Desktop includes Docker Compose on supported platforms.

---

# Environment Configuration

Copy the example environment file:

```bash
cp .env.example .env
```

On PowerShell:

```powershell
Copy-Item .env.example .env
```

The example configuration contains:

```env
PORT=3000
NODE_ENV=development

POSTGRES_PASSWORD=change-me-locally

DATABASE_URL=postgresql://sitepulse:change-me-locally@localhost:5432/sitepulse

DATABASE_TEST_URL=postgresql://sitepulse:change-me-locally@localhost:5432/sitepulse_test

SCAN_INTERVAL_MS=5000
```

### Important

`.env` is intended for local configuration and must not be committed.

`.env.example` provides the configuration template without containing real secrets.

When SitePulse runs through Docker Compose, the server and worker receive a container-specific database connection using the PostgreSQL Compose service name:

```text
postgres:5432
```

The containers must not use `localhost` to reach PostgreSQL.

---

# Docker Compose

The Docker Compose configuration runs the complete SitePulse stack:

```text
PostgreSQL
Migration
Server
Worker
Client / Nginx
```

The startup dependency chain is:

```text
PostgreSQL
    │
    │ healthy
    ▼
Migration
    │
    │ successful
    ├──────────────► Server
    │
    └──────────────► Worker

Client
    │
    ▼
Nginx
```

Database migrations are executed as an explicit Compose service before the server and worker are started.

---

## Build the Images

From the repository root:

```bash
docker build -f docker/server/Dockerfile -t sitepulse-server:latest .
docker build -f docker/worker/Dockerfile -t sitepulse-worker:latest .
docker build -f docker/client/Dockerfile -t sitepulse-client:latest .
```

The Dockerfiles use multi-stage builds so that development/build dependencies are not copied into the final runtime image.

---

## Start the Complete Stack

After building the images:

```bash
docker compose up
```

To run in detached mode:

```bash
docker compose up -d
```

Check the running containers:

```bash
docker ps
```

The expected application containers are:

```text
sitepulse-postgres-1
sitepulse-migration-1
sitepulse-server-1
sitepulse-worker-1
sitepulse-client-1
```

The migration container is expected to exit successfully after completing its work.

An exit code of:

```text
0
```

indicates successful migration completion.

---

## Application URLs

When running through Docker Compose:

| Component | URL |
|---|---|
| Client | `http://localhost:8080` |
| API | `http://localhost:3000` |
| API health | `http://localhost:3000/health` |
| PostgreSQL | `localhost:5432` |

---

## Verify the API

Check server health:

```bash
curl http://localhost:3000/health
```

Expected response:

```json
{
  "status": "ok"
}
```

List monitored targets:

```bash
curl http://localhost:3000/targets
```

---

# Target Management API

## List Targets

```http
GET /targets
```

Returns the configured monitored targets.

---

## Get a Target

```http
GET /targets/:id
```

Example:

```text
GET /targets/169
```

---

## Create a Target

```http
POST /targets
Content-Type: application/json
```

Request body:

```json
{
  "url": "https://example.com"
}
```

Example using PowerShell:

```powershell
Invoke-RestMethod `
  -Method Post `
  -Uri http://localhost:3000/targets `
  -ContentType "application/json" `
  -Body '{"url":"https://example.com"}'
```

---

## Update a Target

```http
PATCH /targets/:id
```

Target activation/deactivation is supported through the target update API.

---

# Scan History API

SitePulse stores scan results in PostgreSQL.

## List Scan History

```http
GET /targets/:id/scans
```

The default result limit is:

```text
50
```

---

## Custom Limit

```http
GET /targets/:id/scans?limit=25
```

The API accepts positive integer limits up to:

```text
100
```

Values above the maximum are rejected rather than silently clamped.

Results are returned newest-first.

---

# Target Health API

```http
GET /targets/:id/status
```

The endpoint calculates health from recent scan history.

The current health calculation uses a 24-hour window.

A successful response contains information such as:

```json
{
  "status": "up",
  "uptimePercentage": 92.47,
  "averageResponseTimeMs": 550.01,
  "consecutiveFailures": 0
}
```

---

# Scan Engine

The scanner performs an HTTP request against each monitored target.

A successful scan records information such as:

```text
statusCode
responseTimeMs
available
scannedAt
targetId
```

Failed scans can record an error such as:

```text
timeout
network_error
```

This allows failed monitoring attempts to be persisted rather than requiring every scan to have an HTTP status code.

---

# Worker

The worker periodically executes scan cycles against active targets.

The scan interval is configured using:

```env
SCAN_INTERVAL_MS=5000
```

For example:

```text
5000 ms = 5 seconds
```

The worker:

1. Loads active monitored targets.
2. Performs scans.
3. Persists the results.
4. Waits for the next scheduled cycle.
5. Repeats.

The worker also handles `SIGINT` and `SIGTERM` for graceful shutdown: it stops scheduling,
lets the scan cycle in progress finish, stops its heartbeat and metrics endpoint, then closes the
database pool. Its metrics are described in [Application Metrics](#application-metrics-prometheus).

---

# Application Metrics (Prometheus)

The API server and the worker expose **Prometheus metrics**: numbers about their own behaviour
(request rates, latencies, scan outcomes, heartbeats, memory, CPU) that a monitoring system can
collect over time and alert on. Logs explain *what happened*. Metrics answer *how much, how often,
how fast, and since when*, cheaply and continuously.

Without them, SitePulse cannot answer basic operational questions: is the API getting slower? Is
the worker still scanning, or did it hang? How many scans are failing? This milestone adds the
metrics in the application. Prometheus, which collects them on the Kind cluster, is described in
[Kubernetes Observability](#kubernetes-observability-prometheus-kube-state-metrics-grafana-and-alertmanager).

## How it works

Both components use [`@prometheus-io/client`](https://github.com/prometheus/client_js) (v0.16), the
official Prometheus client library for Node.js (formerly published as `prom-client`, which is now
deprecated). It requires Node.js 22 or newer. It keeps metric values in memory inside the process and
renders them as plain text in the **Prometheus exposition format** when someone requests
`GET /metrics`. Prometheus then *pulls* ("scrapes") that endpoint on a schedule. The application
never pushes data anywhere.

| Type | What it represents | Example here |
|---|---|---|
| **Counter** | A number that only goes up (resets to 0 on restart). You look at its *rate*. | `sitepulse_http_requests_total` |
| **Gauge** | A value that goes up and down, or a "last time X happened" timestamp. | `sitepulse_http_requests_in_progress`, `sitepulse_worker_last_heartbeat_timestamp_seconds` |
| **Histogram** | A distribution of observed values, counted into fixed buckets. Gives percentiles (p95 latency) and averages. Each histogram is exposed as `_bucket`, `_sum` and `_count` series. | `sitepulse_http_request_duration_seconds` |

Each component has its **own registry** (the in-memory set of metrics). Nothing uses
the library's global registry, so the server's and worker's metrics never mix, and tests can create
as many apps as they like without "metric already registered" errors. Both also register the
**default Node.js metrics** (`collectDefaultMetrics()`): `process_cpu_seconds_total`,
`process_resident_memory_bytes`, `process_start_time_seconds` (uptime), `nodejs_heap_*`,
`nodejs_eventloop_lag_*`, `nodejs_eventloop_utilization_*`, `nodejs_gc_duration_seconds` and more.

All durations are in **seconds** and all timestamps are **Unix time in seconds**, as Prometheus
conventions require.

## API server metrics: `GET /metrics` on port 3000

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `sitepulse_http_requests_total` | counter | `method`, `route`, `status_code` | Completed requests. |
| `sitepulse_http_request_duration_seconds` | histogram | `method`, `route`, `status_code` | Request duration. Buckets: 0.05, 0.1, 0.25, 0.5, 1, 2, 5 s. |
| `sitepulse_http_requests_in_progress` | gauge | none | Requests currently being handled. |

Implementation: `server/src/metrics/`. The middleware is registered in `server/src/app.ts`.

- **`route` is the route template** (`/targets/:id/scans`), never the URL (`/targets/42/scans?limit=5`).
  A request that matches no route is labelled `unmatched`.
- **`method`** is a standard HTTP method, or `OTHER`.
- **`status_code`** is the response status. If the client disconnects before the response is sent,
  the request is still completed once and labelled `499` (the nginx convention).
- Failed requests (4xx, 5xx, thrown errors) are measured like any other. The in-progress gauge is
  decremented exactly once per request, whichever of the response's `finish` or `close` events
  comes first.
- `/metrics` is registered **before** the metrics middleware, so scrapes do not count as traffic.
  If collection fails it answers `500 Failed to collect metrics`, without error details.

## Worker metrics: `GET /metrics` on port 9464

The worker had no HTTP server, so it now runs a minimal one (`node:http`, no framework) that serves
only `GET`/`HEAD /metrics`. Other paths answer 404, other methods 405. The port is
`WORKER_METRICS_PORT`, default **9464** (the port conventionally used for Node.js Prometheus
exporters). If the port cannot be bound, the worker logs the error and keeps scanning without the
endpoint: losing metrics must not stop websites from being monitored.

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `sitepulse_scans_total` | counter | `outcome` = `success` \| `failure` | Completed scans. Both series exist from start-up with value 0. |
| `sitepulse_scan_duration_seconds` | histogram | none | Duration of every scan, both outcomes. Buckets: 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 s (the scanner's own timeout is 5 s). |
| `sitepulse_worker_last_scan_timestamp_seconds` | gauge | none | When the latest scan completed, any outcome. 0 until the first scan. |
| `sitepulse_worker_last_successful_scan_timestamp_seconds` | gauge | none | When the latest **successful** scan completed. 0 until the first success. |
| `sitepulse_worker_last_heartbeat_timestamp_seconds` | gauge | none | The worker's latest heartbeat (see below). |

Implementation: `worker/src/metrics/`. Wiring: `worker/src/worker.ts` and `worker/src/scan-cycle.ts`.

**What "success" and "failure" mean.** The outcome comes from the existing scan code, unchanged:

- **success**: `performScan()` returned, so the scan ran and its result was saved. *A website
  that is DOWN is still a successful scan*: the worker did its job and recorded "down". Website
  availability is application data, already served by `/targets/:id/status`.
- **failure**: `performScan()` threw, so the scan did not complete (for example a database error,
  or a target deleted or deactivated between listing and scanning). The worker logs the error and
  continues with the next target, exactly as before.

Measuring is done around each `performScan()` call in `runScanCycle()`. The scanning logic itself
is unchanged. If recording a metric ever failed, the error is logged and scanning continues.

## How the worker heartbeat works

A separate timer, independent of the scan loop, sets
`sitepulse_worker_last_heartbeat_timestamp_seconds` to "now" at start-up and then **every 5
seconds**. It keeps ticking when there are no targets and between scan cycles.

It answers a different question from the scan timestamps:

| Situation | Heartbeat | Last scan |
|---|---|---|
| Healthy, targets configured | fresh | fresh |
| Healthy, no targets yet | fresh | old or 0 |
| Scan loop stuck (for example a hung query) | fresh | getting old |
| Process frozen or event loop blocked | getting old | getting old |
| Process gone | scrape fails (`up == 0`) | |

So "heartbeat old" means the process is not functioning, and "heartbeat fresh, last scan old while
targets exist" means the scan loop is stuck. The age is computed in PromQL, for example
`time() - sitepulse_worker_last_heartbeat_timestamp_seconds > 60`. The alert rules built on these
metrics are described in [Kubernetes Observability](#kubernetes-observability-prometheus-kube-state-metrics-grafana-and-alertmanager).

## Bounded label cardinality

Every distinct combination of label values is a separate time series that Prometheus stores and
indexes. A label such as the full URL, a target ID or an error message creates a new series for
every new value: memory and storage grow without limit, queries get slow, and a client probing
random URLs could inflate the metrics on purpose. So the labels only ever take a small, fixed set of
values:

| Label | Possible values |
|---|---|
| `method` | GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, OTHER |
| `route` | the route templates in `server/src/app.ts` and the routers, plus `unmatched` |
| `status_code` | HTTP status codes actually returned (plus `499`) |
| `outcome` | `success`, `failure`; anything else is rejected at runtime |

Target IDs, URLs, query strings and error texts are never labels. They belong in logs and in the
database. Tests check this explicitly.

## Why `/metrics` is internal

The metrics describe the system's internals (traffic patterns, error rates, memory, Node.js version)
and are useful to an attacker. They have no authentication and are not meant for users:

- **Compose and production (EC2):** only the client (Nginx, port 8080) is published. Nginx forwards
  `/api/*` to the server, **except the metrics path**: `docker/client/nginx.conf` answers
  `/api/metrics` itself with **404**, in any letter case and with or without a trailing slash
  (Express would match all of those), and Nginx normalises `%XX`, `//` and `../` before matching.
  The server's own `/metrics` on port 3000 is unchanged and reachable only from inside the Docker
  network, which is where Prometheus will scrape it. The worker's port 9464 is not published
  anywhere. `scripts/tests/check-nginx-metrics.sh` proves this in CI (see [Tests](#tests)).
- **Kubernetes (Kind):** the worker's port is exposed only by the internal ClusterIP Service
  `worker-metrics` (no NodePort, no Ingress), which Prometheus scrapes from inside the cluster. The
  server is scraped through its existing ClusterIP Service `server`, never through Nginx.

The endpoints contain only numbers and the bounded labels above: no URLs, target IDs,
configuration or credentials (tested).

## Inspecting the metrics locally

**API server, local development** (`npm run dev --workspace=server`, port 3000 from `.env`):

```powershell
Invoke-WebRequest http://localhost:3000/metrics -UseBasicParsing | Select-Object -ExpandProperty Content
```

**API server, Docker Compose.** Port 3000 is not published to the host, and `/api/metrics` through
Nginx answers 404 on purpose. Query the server from inside its own container:

```powershell
docker compose exec server node -e "fetch('http://127.0.0.1:3000/metrics').then(r => r.text()).then(t => console.log(t))"
```

**Worker, Docker Compose.** Port 9464 is **not** published to the host. Query it from inside the
container, using the worker image's own Node.js:

```powershell
docker compose exec worker node -e "fetch('http://127.0.0.1:9464/metrics').then(r => r.text()).then(t => console.log(t))"
```

**Worker, local development** (`npm run dev --workspace=worker`):

```powershell
Invoke-WebRequest http://localhost:9464/metrics -UseBasicParsing | Select-Object -ExpandProperty Content
```

**Kind cluster.** The `:kind` images in the cluster predate the metrics: rebuild and load them first
(see `infra/helm/sitepulse/README.md`). Then, each in a separate terminal (leave it running):

```powershell
kubectl port-forward deployment/server 3000:3000 -n sitepulse
kubectl port-forward deployment/worker 9464:9464 -n sitepulse
```

and open `http://localhost:3000/metrics` and `http://localhost:9464/metrics`.

Useful filter:

```powershell
$m = (Invoke-WebRequest http://localhost:9464/metrics -UseBasicParsing).Content -split "`n"
$m | Select-String '^sitepulse_scans_total|^sitepulse_worker_'
```

On the Kind cluster, Prometheus scrapes both endpoints continuously; see
[Kubernetes Observability](#kubernetes-observability-prometheus-kube-state-metrics-grafana-and-alertmanager).

## Tests

`npm test` runs them with the rest of the suite. The server tests need the test database, as before.

- `server/src/metrics/*.test.ts`:
  - route templates and the `unmatched` value;
  - counting and duration, including failed requests;
  - the in-progress gauge, with a real in-flight request and a disconnected client;
  - scrapes are not counted;
  - the 500 path;
  - no credentials in the output;
  - default metrics;
  - independent registries.
- `worker/src/metrics/*.test.ts`, `worker/src/scan-cycle-metrics.test.ts`:
  - success and failure counting, durations for both outcomes;
  - timestamps on a fake clock;
  - the heartbeat with fake timers, including while idle and its `stop()`;
  - the HTTP endpoint, including 404/405/500, close and keep-alive, and a port already in use.
- `worker/src/worker-lifecycle.test.ts`:
  - importing the metrics modules starts nothing;
  - the real worker process serves `/metrics` and exits with code 0 on `SIGTERM`. These run on
    Linux/macOS only (CI is Linux), because a Windows process cannot be sent a signal its handlers see;
  - it keeps scanning if its metrics port is taken.
- `*/src/test/exposition.ts`: a small strict parser that every test uses to prove the output is
  valid exposition format, not just text containing a metric name.
- `scripts/tests/check-nginx-metrics.sh` (CI, after the image builds; needs Docker):
  - runs the real server and client images on a private network;
  - checks that 11 spellings of `/api/metrics` get Nginx's own 404, including `/METRICS`, `/metrics/`, `//metrics`, `%6detrics` and `../`;
  - checks that the server's internal `/metrics`, `/api/health`, `/api/ready`, `/api/targets/...`, `/api/metricsx` and the frontend still work;
  - runs `nginx -t`.

  Locally: `bash scripts/tests/check-nginx-metrics.sh sitepulse-server:metrics sitepulse-client:metrics`.

---

# Kubernetes Observability (Prometheus, kube-state-metrics, Grafana and Alertmanager)

On the local Kind cluster, a second Argo CD Application, `sitepulse-observability`, deploys
`infra/helm/observability` into the namespace `observability`:

- **Prometheus** (v3.13.7, LTS) scrapes the SitePulse server (`server.sitepulse.svc:3000`), the
  worker (`worker-metrics.sitepulse.svc:9464`), kube-state-metrics and itself every 15 seconds. It
  keeps 7 days of data on a 2Gi PersistentVolumeClaim that Argo CD may never prune or delete.
- **kube-state-metrics** (v2.21.0) turns the state of Kubernetes objects into metrics: Pod phases,
  restarts, desired vs. available replicas, nodes. It does not measure CPU or memory. It reads the
  API with a dedicated ServiceAccount and a read-only ClusterRole (`list`/`watch` on eight resource
  types, **no Secrets**).
- **Grafana** (13.4.0) shows the dashboard **"SitePulse — Application & Infrastructure Overview"**:
  - API rate, 5xx ratio and latency percentiles;
  - worker heartbeat vs. last-successful-scan age, so a worker that is alive is told apart from one
    that is actually scanning;
  - scan outcomes and duration;
  - Pods by phase, desired vs. available replicas, restarts, PVC status and scrape health.

  The datasource and the dashboard are provisioned from files in Git (`dashboards/*.json`), never
  built in the UI. The admin password comes from a hand-made Secret `grafana-admin`.
- **Alerting: Prometheus → Alertmanager → Slack.** Prometheus evaluates ten native alert rules
  (`rules/sitepulse-alerts.yml`: API down, worker down, heartbeat missing, scans stalled, error
  rate, latency, scan failures, missing replicas, restarts, missing targets). **Alertmanager**
  (v0.35.1) groups, deduplicates and inhibits them, then routes them by severity (`critical` or
  `warning`) to a dedicated Slack channel through an incoming webhook. The webhook URL exists only
  in the hand-made Secret `alertmanager-slack`, mounted as a file. It is never in Git, Helm values
  or a ConfigMap.
```text
Argo CD -- sitepulse ---------------> namespace sitepulse:      server :3000, worker-metrics :9464
        `- sitepulse-observability -> namespace observability:  prometheus :9090 -- scrapes --+
                                                                kube-state-metrics :8080 <----+
                                                                prometheus -- alerts --> alertmanager :9093 --> Slack
```

Everything is ClusterIP. Open the UI with
`kubectl port-forward -n observability svc/prometheus 9090:9090` and <http://localhost:9090>.
Grafana: `kubectl port-forward -n observability svc/grafana 3000:3000`, then <http://localhost:3000> (user
`admin`, password from the `grafana-admin` Secret). Alertmanager:
`kubectl port-forward -n observability svc/alertmanager 9093:9093`, then <http://localhost:9093>.
The separate AppProject `sitepulse-observability` is the only one that may create cluster-scoped
resources, and only ClusterRoles and ClusterRoleBindings. The `sitepulse` project still allows none.
The namespace is created by hand before the first sync.

Details, setup, PromQL and troubleshooting: [`infra/helm/observability/README.md`](infra/helm/observability/README.md).
Alerting, the Slack Secret, test notifications, silences and a runbook per alert:
[`infra/helm/observability/README.md#alerting`](infra/helm/observability/README.md#alerting).
Argo CD side: [`infra/argocd/README.md`](infra/argocd/README.md#15-observability-prometheus-kube-state-metrics-grafana-and-alertmanager).

---

# Database Migrations

Database schema changes are managed through versioned SQL migrations.

Current migrations are stored under:

```text
backend/src/db/migrations/
```

The migration runner:

1. Creates the required schema.
2. Creates the migration tracking table.
3. Detects already-applied migrations.
4. Executes pending migrations in order.
5. Runs each migration transactionally.
6. Records successful migrations.

When using Docker Compose, migrations run automatically through the dedicated:

```text
migration
```

service.

---

# Database

SitePulse uses PostgreSQL for persistent storage.

**PostgreSQL versions.** Production (Amazon RDS) and CI use **PostgreSQL 17**.
The local Compose database uses `postgres:18.4` and is intentionally unchanged:
its existing data volume was created by 18, and a 17 server cannot open it.
See [PostgreSQL versions](infra/terraform/README.md#postgresql-versions).

The Compose setup provides:

- PostgreSQL container
- Persistent Docker volume
- Database healthcheck
- Application database
- Test database initialization

The persistent volume is:

```text
sitepulse-postgres-data
```

Stopping the application containers does not automatically remove the database volume.

---

# Testing

SitePulse uses Vitest for automated testing.

The server tests use Supertest for HTTP-level API testing.

Database-related tests use a real PostgreSQL test database rather than mocking the database layer.

This allows the test suite to verify real database behavior, SQL queries, constraints, and repository interactions.

---

## Server Tests

```bash
npm run test --workspace=server
```

---

## Worker Tests

```bash
npm run test --workspace=worker
```

---

## Backend Tests

```bash
npm run test --workspace=@sitepulse/backend
```

---

## Type Checking

Backend:

```bash
npm run typecheck --workspace=@sitepulse/backend
```

Server:

```bash
npm run typecheck --workspace=server
```

Worker:

```bash
npm run typecheck --workspace=worker
```

---

## Builds

Backend:

```bash
npm run build --workspace=@sitepulse/backend
```

Server:

```bash
npm run build --workspace=server
```

Worker:

```bash
npm run build --workspace=worker
```

Client:

```bash
npm run build --workspace=client
```

---

# Development Workflow

For normal application development, the individual workspaces can be run independently.

### Server

```bash
npm run dev --workspace=server
```

### Worker

```bash
npm run dev --workspace=worker
```

### Client

```bash
npm run dev --workspace=client
```

Vite proxies `/api` to `http://localhost:8080` (the Docker Compose client, which proxies to the
server). Set `SITEPULSE_API_PROXY` to use another address. Tests: `npm test --workspace=client`.

The development environment requires PostgreSQL to be available and the appropriate environment variables to be configured.

---

# Docker Development Workflow

For validating the complete application as an integrated system:

```bash
docker compose up
```

This is the preferred workflow when validating:

- Container networking
- Database connectivity
- Database migrations
- Server startup
- Worker startup
- Persistent scan storage
- Client serving
- End-to-end monitoring behavior

---

# Stopping the Stack

Stop the running Compose services:

```bash
docker compose down
```

This removes the containers and network but keeps the named PostgreSQL volume.

To remove the database volume as well:

```bash
docker compose down -v
```

**Warning:** removing the volume deletes the persisted PostgreSQL data stored by the Compose environment.

---

# Containerization

SitePulse uses separate production-oriented Docker images for the major application processes.

```text
docker/
├── client/
│   └── Dockerfile
├── server/
│   └── Dockerfile
└── worker/
    └── Dockerfile
```

The server and worker images use multi-stage Node.js builds.

The client uses:

```text
Node.js
   ↓
Vite production build
   ↓
Nginx
```

Only the generated frontend assets are copied into the final Nginx image.

---

# Production Deployment (EC2 + Docker Compose)

> **Deployments are automated.** A push to `main` validates the code, publishes the
> images to ECR and deploys that exact commit through AWS Systems Manager, using GitHub
> OIDC and a dedicated least-privilege role. See
> [docs/automated-deployment.md](docs/automated-deployment.md) for how it works, the
> required GitHub variables, how to diagnose a failure and how to deploy by hand. **Before
> merging that change to `main`, apply its Terraform and set the GitHub variables:** the
> merge starts a real production deployment (see "Before you merge to `main`" in that
> document). The sections below describe the deployment script that runs on the host.

Production runs on a single EC2 host using `compose.prod.yml`. PostgreSQL is
an external database (Amazon RDS); there is no database container.
Deployments are executed by `scripts/deploy-production.sh`.

## Database connection string (Parameter Store)

The production `DATABASE_URL` is stored in AWS Systems Manager Parameter Store:

| Setting | Value |
|---|---|
| Parameter name | `/sitepulse/production/database-url` |
| Type | `SecureString` |
| Value | A full `postgresql://user:password@host:5432/dbname?sslmode=require` URL |

**Why SecureString:** the value contains the database password. A SecureString
is encrypted at rest with AWS KMS, access is controlled and audited through IAM
and CloudTrail, and the secret never has to exist in Git or in an image. Do not
store it in `/etc/sitepulse/production.env`; the deployment script refuses to
run if `DATABASE_URL` or `DATABASE_URL_FILE` is defined there.

The parameter is created manually (or by infrastructure code that does not
expose the password in state) and is never created by the deployment script.

## How the secret reaches the containers

```text
SSM Parameter Store (SecureString, KMS)
        |  aws ssm get-parameter --with-decryption   (EC2 instance role)
        v
deploy-production.sh / restore-database-secret.sh
        |  shell variable only; written with the printf builtin, never on a command line
        v
/run/sitepulse/database-url        stable path, tmpfs, dir 0700, file 0400 (image user)
        |  Docker Compose file-backed secret, read-only bind mount
        v
/run/secrets/database_url inside server, worker and migration containers
        |  DATABASE_URL_FILE=/run/secrets/database_url
        v
application reads the file at startup
```

**Why not a Docker environment variable.** Environment variables are stored in
the container configuration. Anyone who can talk to the Docker daemon can read
them with `docker inspect`, and they are inherited by child processes and often
appear in crash dumps. A file mount keeps the value out of container metadata.
`docker inspect` shows only `DATABASE_URL_FILE` (a path) and the mount, never
the URL. The deployment script checks this after rollout and fails the
deployment if `DATABASE_URL` is present in any container environment.

## Secret lifecycle

The secret has one stable path, `/run/sitepulse/database-url`. Docker re-mounts
a bind-mounted file by path every time a container starts, so that path must
exist for as long as the services are supposed to be restartable. It is never
edited or deleted in place.

| Event | What happens to the secret file |
|---|---|
| First deployment | Staged as a candidate, checked by the migration, then renamed into place. |
| Later deployment, same value | A new candidate replaces the file atomically. Containers are not recreated unnecessarily. |
| Later deployment, changed value | The new value is staged next to the old file and the migration runs against it. Only if that succeeds is it renamed over the old file. The services are recreated (`--force-recreate`) because running containers hold the old file. |
| Deployment fails before the swap (SSM, pull, user check, migration) | The existing secret file is untouched and the candidate is deleted. Running services are unchanged. |
| Deployment fails after the swap (rollout, readiness) | The new secret file stays in place. Services may be a mix of releases; no automatic rollback. |
| Container crash, `docker restart`, Docker daemon restart | The container re-mounts the same path and starts. |
| Host reboot | `/run` is empty. `sitepulse-database-secret.service` runs `restore-database-secret.sh` **before** `docker.service` and recreates the file from SSM. |
| Deployment killed with `SIGKILL` | Any leftover candidate (`.database-url.*`) is removed at the start of the next deployment or restore. The live file is never a candidate and is never removed. |

**Why atomic replacement matters.** The new file is written next to the old one
and moved over it with `rename(2)`, which is atomic. The path exists at every
instant, and a reader sees either the complete old file or the complete new one,
never a missing or partial file. Containers that already have the old file
mounted keep working with it (it stays alive while mounted). They only see the
new value when they are recreated or restarted.

**Storage and permissions.**

- `/run/sitepulse` is owned by `root` with mode `0700`. It must be memory
  backed: both scripts check the filesystem type of that directory
  (`stat -f -c %T`) and refuse to write the credential unless it is `tmpfs` or
  `ramfs`. Amazon Linux 2023 and current Ubuntu mount `/run` as `tmpfs`, so the
  credential is never written to the EBS volume. This is an assumption about the
  host that the scripts enforce rather than trust.
- The file is mode `0400`, owned by the numeric user and group the application
  images run as (`id -u` and `id -g` inside the image, currently `100:101`).
  Compose bind-mounts the file, so the container sees the host file's owner;
  only that unprivileged user, and root, can read it. The deployment script
  verifies both images agree and are not root.
- The deploy script records two **non-secret** values on persistent storage in
  `/var/lib/sitepulse`: the owner (`secret-owner`) and the AWS region
  (`aws-region`). Boot recovery needs them before Docker, and therefore the
  images, are available. The credential itself is never written to EBS.

## Boot-time recovery

`/run` is cleared by every reboot, and `restart: unless-stopped` containers are
started by `docker.service`. The unit `deploy/systemd/sitepulse-database-secret.service`
runs `scripts/restore-database-secret.sh` before `docker.service`:

1. Reads the owner and region recorded by the last deployment. If none exist
   (a host that has never deployed), it does nothing and succeeds.
2. Waits for the deployment lock, so it cannot race a running deployment.
3. Verifies tmpfs, then fetches the SecureString with the instance role,
   retrying 12 times, 10 seconds apart, because the network and instance
   credentials can lag after boot.
4. Stages the file with the recorded owner and mode `0400` and renames it into
   place.

The script takes no arguments, passes the credential only through shell
variables, and logs only the path, owner and mode.

**Preferred:** `scripts/bootstrap-ec2.sh` does all of this for you (Docker, the
Compose plugin, the directories, these files and enabling the unit), repeatably
and without SSH, through AWS Systems Manager Run Command. See
[docs/ec2-bootstrap.md](docs/ec2-bootstrap.md).

To do the same by hand on the instance instead:

```bash
sudo install -d -m 0755 /opt/sitepulse/scripts/lib
sudo install -m 0755 scripts/deploy-production.sh scripts/restore-database-secret.sh /opt/sitepulse/scripts/
sudo install -m 0644 scripts/lib/sitepulse-secret.sh /opt/sitepulse/scripts/lib/
sudo install -m 0644 deploy/systemd/sitepulse-database-secret.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable sitepulse-database-secret.service
```

If recovery fails (for example SSM is unreachable for longer than the retries),
systemd retries every 30 seconds, but `docker.service` is **not** held back, so
the application containers can fail to start. Once the unit succeeds
(`systemctl status sitepulse-database-secret`), start the containers with
`docker start` on the stopped `sitepulse-*` containers, or run the deployment
script again.

To restore by hand: `sudo bash /opt/sitepulse/scripts/restore-database-secret.sh`.

## Application behaviour

The server, worker and migration CLI all resolve the connection string with one
shared function (`resolveDatabaseUrl` in `backend/src/config/database-url.ts`):

| `DATABASE_URL_FILE` | `DATABASE_URL` | Result |
|---|---|---|
| set, readable, non-empty | anything | The file is used. `DATABASE_URL` is ignored. |
| set, but missing, unreadable, empty or not a URL | anything | Startup fails. There is no fallback to `DATABASE_URL`. |
| unset or blank | set | `DATABASE_URL` is used (local development). |
| unset or blank | unset | Startup fails. |

Error messages name the file path and the error code only. They never include
the file contents or the URL. Local development keeps working with a plain
`DATABASE_URL` in `.env`. The applications read the file once at startup.

## Security boundary

A Docker Compose file secret is a plain bind mount, not encrypted storage. The
protection is the combination of:

- memory-backed storage (never on disk, gone at power-off),
- directory mode `0700` and file mode `0400` owned by the container user,
- an instance role that can read one parameter,
- keeping the value out of Git, images, container metadata, command lines and logs.

It does **not** protect against `root` on the host or anyone with access to the
Docker daemon. They can read the file at any time (it now lives as long as the
services), run `docker exec` into a container, or read process memory and
`/proc/<pid>/environ`. The Docker daemon and host `root` are trusted components
in this design. Access to the instance (SSM Session Manager, SSH) and to the
Docker socket must therefore be restricted accordingly. A separately managed
secret store or per-container credentials would be needed to change that trust
boundary. Because the file is now long-lived, a rotated password only reaches
running containers after the next deployment (or a container restart plus a
fresh file).

## IAM permissions required on the EC2 instance role

The script uses the instance's own AWS identity. No access keys are used.

```json
{
  "Effect": "Allow",
  "Action": "ssm:GetParameter",
  "Resource": "arn:aws:ssm:<region>:<account-id>:parameter/sitepulse/production/database-url"
}
```

- If the parameter is encrypted with a customer-managed KMS key, the role also
  needs `kms:Decrypt` on that key. The default AWS managed key (`alias/aws/ssm`)
  needs no extra grant.
- ECR image pulls additionally need `ecr:GetAuthorizationToken` (on `*`) and
  `ecr:BatchGetImage`, `ecr:GetDownloadUrlForLayer` and
  `ecr:BatchCheckLayerAvailability` on the three `sitepulse/*` repositories.

## Host layout

| Path | Purpose |
|---|---|
| `/opt/sitepulse/compose.prod.yml` | Production Compose file (required) |
| `/etc/sitepulse/production.env` | Optional. Non-secret settings only, for example `SCAN_INTERVAL_MS`. Must be mode `600`. |
| `/opt/sitepulse/scripts/` | `deploy-production.sh`, `restore-database-secret.sh` and `lib/sitepulse-secret.sh` (the scripts must stay together) |
| `/etc/systemd/system/sitepulse-database-secret.service` | Boot-time secret recovery unit |
| `/var/lock/sitepulse-deploy.lock` | Deployment lock file (created automatically) |
| `/run/sitepulse/database-url` | The runtime secret. tmpfs, directory `root:root` `0700`, file `0400` owned by the image user (created automatically) |
| `/var/lib/sitepulse/` | Non-secret recovery state: `secret-owner` and `aws-region` (persistent, created automatically) |

Required host commands: `docker` (with the Compose plugin), `aws` (CLI v2),
`curl`, `flock`, plus `grep`, `install`, `mktemp`, `mv`, `stat`, `chown` and
`chmod` from coreutils. `/run` must be a `tmpfs`.

## Script usage

```text
deploy-production.sh <release-sha> <aws-region> <ecr-registry>
```

| Argument | Format |
|---|---|
| `release-sha` | Full 40-character lowercase commit SHA. It must already be published to ECR as the image tag for `server`, `worker` and `client`. |
| `aws-region` | For example `ap-south-2` |
| `ecr-registry` | `<account-id>.dkr.ecr.<region>.amazonaws.com` |

The script must run as root. Run it manually on the instance (for example from
an SSM Session Manager session):

```bash
sudo bash /opt/sitepulse/scripts/deploy-production.sh \
  "<40-char-sha>" "<aws-region>" "<account-id>.dkr.ecr.<aws-region>.amazonaws.com"
```

## What the script does

1. Validates arguments, required commands, the Compose file and the optional
   environment file. Nothing is changed.
2. Takes an exclusive `flock` lock. If another deployment is running, it exits
   immediately with an error and changes nothing.
3. Verifies `/run/sitepulse` is `tmpfs` and removes leftover candidate files
   from killed earlier runs.
4. Reads the database URL from Parameter Store into a shell variable. It is
   never placed on a command line, in an environment variable, or in a log.
5. Validates the Compose configuration. The rendered configuration contains
   only the file path.
6. Logs in to ECR and pulls the `server`, `worker` and `client` images, reads
   the non-root user they run as, and stages the secret as a candidate file
   with that owner and mode `0400`. The existing secret file is untouched.
7. Runs database migrations **using the candidate**. This proves the new
   credential works before it replaces the file restarting containers rely on.
   If migration fails, the candidate is deleted and the application and the
   existing secret are untouched.
8. Records the non-secret owner and region in `/var/lib/sitepulse`, then
   atomically renames the candidate over `/run/sitepulse/database-url`.
9. Starts `server`, `worker` and `client` (recreating them if the secret
   changed), then verifies the containers are running, that none has
   `DATABASE_URL` in its environment, and that `GET /api/ready` succeeds through
   the client (nginx) on port 8080. The secret file is kept.

Steps 1 to 7 do not modify running application containers or the existing
secret. If the script fails at step 9 or later, it prints that the deployment
failed **after rollout started**, together with container status and the last
log lines (with the database URL redacted). There is no automatic rollback, and the script never
deletes volumes or database data. To roll back, run the script again with the
previous known-good SHA. Check that the migrations that were applied are
compatible with the older release first.

## Inspecting a failed deployment

The script output (shown in your terminal, or in the SSM command output)
states which step failed. `docker compose` commands need
`DATABASE_URL_SECRET_FILE=/run/sitepulse/database-url` in the environment, so
plain Docker commands are simpler for inspection:

```bash
docker ps -a --filter label=com.docker.compose.project=sitepulse
docker logs --tail 100 <container-name>
docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' <container-name>
```

Common causes:

| Message | Likely cause |
|---|---|
| `Another deployment is already running` | A deployment is in progress. Wait for it, then retry. |
| `Could not read /sitepulse/production/database-url` | Missing IAM permission, wrong region, or the parameter does not exist. |
| `DATABASE_URL and DATABASE_URL_FILE must not be defined in ...` | Remove them from `/etc/sitepulse/production.env`. |
| `/run is not memory backed` | The host's `/run` is not `tmpfs`. The script refuses to write the credential to disk. |
| `... images run as root` / `different users` | The server or worker Dockerfile no longer ends in the same non-root `USER`. |
| `DATABASE_URL_FILE could not be read` or `bind source path does not exist` (container will not start) | `/run/sitepulse/database-url` is missing, for example after a reboot where recovery failed. Check `systemctl status sitepulse-database-secret`, run `restore-database-secret.sh`, then `docker start` the containers. |
| `Could not retrieve the database secret after 12 attempts` (journal of the recovery unit) | SSM unreachable at boot or the instance role lacks `ssm:GetParameter`. Fix it, then restart the unit. |
| `Service ... has DATABASE_URL in its container environment` | A Compose change put the URL back into `environment:`. Remove it. |
| `Image pull failed` | The SHA was not published to ECR, or the role lacks ECR permissions. |
| `Database migration failed` | Check the database is reachable from the host and TLS is configured in the URL. |

## CloudWatch logs, alarms and dashboard

Production containers (`server`, `worker`, `client`, `migration`) send their output to CloudWatch Logs
with the Docker `awslogs` driver, configured in `compose.prod.yml`:

| Log group (default) | Retention |
|---|---|
| `/sitepulse/production/server`, `/worker`, `/client`, `/migration` | 14 days |

- Terraform creates the log groups (`infra/terraform/observability.tf`). Docker is not allowed to create
  them, and the instance role may only create log streams and write events in those four groups.
- The region comes from `AWS_REGION`, which `scripts/deploy-production.sh` exports. Running
  `docker compose` by hand against `compose.prod.yml` now needs `AWS_REGION` set.
- Docker keeps a local copy (10 MB x 3, as before), so `docker logs` and the deployment diagnostics still work.
- Four alarms (EC2 CPU above 80 %, EC2 status check failed, RDS CPU above 80 %, RDS free storage below 2 GiB)
  publish to an SNS topic with an email subscription (`alert_email` Terraform variable). **Confirm the
  subscription email or nothing is delivered.** A dashboard `sitepulse-production-overview` shows EC2 and RDS
  metrics (`terraform output cloudwatch_dashboard_url`).
- Cost is well under 1 USD a month at current log volume (4 alarms at 0.10 each; the rest is cents).
  EC2 memory and disk metrics are not included: they need the CloudWatch Agent.

**Order matters.** `deploy-production.sh` uses the `compose.prod.yml` already installed on the host, which
only `scripts/bootstrap-ec2.sh` updates. Apply Terraform first (13 resources to add), confirm the email, then
re-run the bootstrap, then deploy. In `non-blocking` mode a missing group or permission does not stop
containers, but their logs are not delivered (see `journalctl -u docker`). Full details, thresholds,
costs and limits: [infra/terraform/README.md](infra/terraform/README.md#cloudwatch-observability).
Checks: `bash scripts/tests/check-observability.sh` (also run in CI).
## Testing the deployment scripts

The scripts are tested with fake `aws`, `docker` and `curl` binaries inside a
throwaway Debian container, so nothing real is contacted. From the repository
root:

```bash
docker run --rm --tmpfs /run:rw,mode=755 -v "$PWD:/repo:ro" debian:12-slim \
  bash /repo/scripts/tests/run-script-tests.sh

docker run --rm -v "$PWD:/repo:ro" debian:12-slim \
  bash /repo/scripts/tests/run-script-tests.sh notmpfs
```

Static checks:

```bash
docker run --rm -v "$PWD/scripts:/mnt:ro" koalaman/shellcheck:stable -x --severity=style \
  /mnt/deploy-production.sh /mnt/restore-database-secret.sh /mnt/lib/sitepulse-secret.sh
```

These tests do not replace a test on a real EC2 instance (real SSM, KMS, ECR,
systemd boot ordering and a real reboot).

---

# Security Considerations

SitePulse intentionally keeps secrets outside the repository.

Local secrets belong in:

```text
.env
```

and the repository provides:

```text
.env.example
```

as a configuration template.

Docker image security is also checked during development using Docker Scout.

The current images have known base-image and transitive dependency vulnerabilities that are tracked for a subsequent container security-hardening effort.

The container images also have further hardening opportunities, including running application processes as non-root users.

These concerns are intentionally treated as a separate security-hardening milestone rather than mixing unrelated changes into the initial containerization milestone.

---

# Current Project Status

The core monitoring backend is operational.

### Implemented

- [x] Monitored target management
- [x] Target validation
- [x] Website scanning
- [x] Scan persistence
- [x] Scan error persistence
- [x] Background scan worker
- [x] Scan history repository
- [x] Scan history API
- [x] Target health API
- [x] PostgreSQL persistence
- [x] Database migrations
- [x] Isolated PostgreSQL test database
- [x] Automated backend/server/worker tests
- [x] TypeScript builds
- [x] Production Docker images
- [x] Docker Compose orchestration
- [x] PostgreSQL readiness checks
- [x] Explicit migration service
- [x] Container-to-container database networking
- [x] End-to-end containerized monitoring verification
- [x] Prometheus application metrics (API server and worker)
- [x] Prometheus and kube-state-metrics on Kind, managed by Argo CD

### In Progress / Future

- [ ] Functional monitoring dashboard
- [ ] Improved frontend UX
- [ ] Authentication and authorization
- [ ] Alerting and notifications
- [ ] Container security hardening
- [ ] CI/CD automation
- [ ] Production deployment
- [ ] Dashboards (Grafana) and alerting (Alertmanager, alert rules)

---

# Engineering Principles

SitePulse is intentionally developed around a few core principles.

### Explicit boundaries

The HTTP server, worker, shared backend library, database, and frontend have separate responsibilities.

### Reuse without over-abstraction

Shared functionality belongs in `@sitepulse/backend`, while application-specific orchestration remains in the server or worker.

### Real integration testing

Database behavior is tested against PostgreSQL instead of replacing the database with mocks.

### Explicit database migrations

Database schema changes are versioned and applied through a dedicated migration process.

### Reproducible environments

Docker and Docker Compose provide a repeatable environment for running the complete system.

### Small, reviewable changes

Features and architectural changes are developed in focused branches and reviewed independently.

### Operational correctness

The project is not considered complete merely because individual functions work. The complete system must also start correctly, communicate correctly, persist data correctly, and perform real monitoring work.

---

# License

MIT
