# SitePulse on a local Kind cluster

This directory runs the existing SitePulse application (server, worker, Nginx client and
PostgreSQL) on a **local** Kubernetes cluster created with [Kind](https://kind.sigs.k8s.io/)
("Kubernetes in Docker"). It is for learning and local testing only.

- It does not use AWS, EKS, ECR, Terraform or the production database.
- It uses the same Dockerfiles as production, built locally and tagged `:kind`.
- The application is reachable only from your own machine, at <http://localhost:8080>.

> The same deployment is also packaged as a Helm chart: [`infra/helm/sitepulse`](../../helm/sitepulse/README.md).
> Use either these manifests **or** the chart in the `sitepulse` namespace, not both.
> For GitOps with Argo CD (the chart, deployed from Git), see [`infra/argocd`](../../argocd/README.md).

## Architecture

```text
 your browser
      |  http://localhost:8080  (bound to 127.0.0.1 only, kind-config.yaml)
      v
 Kind node port 30080
      |
 Service "client" (NodePort) ---> Deployment "client"   (Nginx, sitepulse-client:kind)
                                     |  /api/  ->  http://server:3000/   (docker/client/nginx.conf)
                                     v
 Service "server" (ClusterIP) --> Deployment "server"   (sitepulse-server:kind, /health, /ready)
                                     |
                                     v
 Service "postgres" (ClusterIP) -> Deployment "postgres" (postgres:17) --- PVC "postgres-data" (1Gi)
                                     ^
 Deployment "worker" (sitepulse-worker:kind, scans every 5 s) --+
 Job "sitepulse-migrate" (server image, backend/dist/db/migrate-cli.js, runs first) --+
```

Everything lives in the namespace `sitepulse`. Only the client is reachable from outside the
cluster; the server and PostgreSQL Services are internal (`ClusterIP`).

| File | Contents |
|---|---|
| `kind-config.yaml` | One-node cluster named `sitepulse`. Maps `127.0.0.1:8080` to node port 30080. Pins the node image and raises two kubeadm start-up timeouts (see [Known issues](#known-issues)). |
| `00-namespace.yaml` | Namespace `sitepulse`. |
| `10-configmap.yaml` | Non-secret settings: `NODE_ENV`, `PORT`, pool settings, `SCAN_INTERVAL_MS`, `DATABASE_URL_FILE`, database name and user. **No passwords.** |
| `secret.template.yaml.example` | Documents the Secret `sitepulse-database`. Template only; the real Secret is created with `kubectl` (below). |
| `20-postgres.yaml` | PVC, Service and Deployment for PostgreSQL 17, with `pg_isready` probes. |
| `30-migration-job.yaml` | Job that waits for PostgreSQL (`pg_isready` init container) and then runs the existing migration CLI. |
| `40-server.yaml` | Service and Deployment for the API server. Readiness: `GET /ready` (checks the database). Liveness: `GET /health`. |
| `50-worker.yaml` | Deployment for the scan worker (no HTTP port, so no HTTP probes). |
| `60-client.yaml` | NodePort Service (30080) and Deployment for Nginx. Probes: `GET /`. |

### How it matches the existing application

- **Database URL from a file.** The migration, server and worker read the connection string
  from `DATABASE_URL_FILE=/run/secrets/database_url`, exactly as in production
  (`backend/src/config/database-url.ts`). The file is the `database_url` key of the Secret,
  mounted read-only. `DATABASE_URL` is not set in any container.
- **No Nginx changes.** `docker/client/nginx.conf` proxies `/api/` to `http://server:3000/`.
  The Kubernetes Service is called `server` in the same namespace, so that name resolves as is.
- **Same migrations.** The Job runs `node backend/dist/db/migrate-cli.js` from the server image,
  the same command as `compose.yml` and production. Running it again is safe: already applied
  migrations are skipped.
- **Non-root.** The server, worker and migration containers run as the image's `sitepulse`
  user (uid 100, gid 101) with no privilege escalation and all capabilities dropped.
- **Ordering.** Kubernetes has no "wait for this Job" setting for Deployments, so the order is
  part of the procedure: PostgreSQL ready → migration Job complete → server and worker → client.
  **Do not run `kubectl apply -f .`** on this directory: it would start the server and worker
  before the migrations have run.

### Resources

| Container | CPU request / limit | Memory request / limit |
|---|---|---|
| postgres | 100m / 500m | 256Mi / 512Mi |
| server | 100m / 500m | 128Mi / 384Mi |
| worker | 50m / 500m | 128Mi / 256Mi |
| client | 25m / 250m | 32Mi / 128Mi |
| migrate (Job) | 50m / 500m | 64Mi / 256Mi |

In total about 0.3 CPU and 0.6 GiB of memory requested. Docker Desktop needs a few GiB free for
the Kind node itself.

## Prerequisites

- Docker Desktop running (Linux containers), or Docker Engine on Linux/WSL.
- `kind` (tested with v0.33.0) and `kubectl` (tested with v1.36.1).
  - Windows: `winget install Kubernetes.kind` and `winget install Kubernetes.kubectl`
  - macOS: `brew install kind kubectl`
  - Linux: see <https://kind.sigs.k8s.io/docs/user/quick-start/#installation>
- Port 8080 free on your machine. **Stop the Docker Compose stack first** (`docker compose down`
  in the repository root) because `compose.yml` also publishes port 8080.

All commands below are run from the **repository root** unless stated otherwise.

## 1. Create the cluster

```powershell
kind create cluster --config infra/kubernetes/local/kind-config.yaml
kubectl config current-context        # must print: kind-sitepulse
kubectl wait --for=condition=Ready node --all --timeout=300s
```

Creating the cluster takes about two to three minutes. `kind create cluster` switches `kubectl` to the new context `kind-sitepulse`. Check the context
before every `kubectl apply`, so nothing is applied to another cluster by mistake.

## 2. Build the images and load them into Kind

The manifests use the tags `sitepulse-server:kind`, `sitepulse-worker:kind` and
`sitepulse-client:kind` with `imagePullPolicy: Never`, so Kubernetes uses only the images you
load and never tries to pull from a registry (and never touches the private ECR images).

```powershell
docker build -f docker/server/Dockerfile -t sitepulse-server:kind .
docker build -f docker/worker/Dockerfile -t sitepulse-worker:kind .
docker build -f docker/client/Dockerfile -t sitepulse-client:kind .

kind load docker-image sitepulse-server:kind sitepulse-worker:kind sitepulse-client:kind --name sitepulse
```

The commands are the same in Bash/WSL. After code changes, rebuild, load again and restart the
Deployment (see [Restart a Deployment](#restart-a-deployment)).

## 3. Create the namespace, settings and Secret

```powershell
kubectl apply -f infra/kubernetes/local/00-namespace.yaml -f infra/kubernetes/local/10-configmap.yaml
```

Create the Secret with a random password. Nothing is written to a file or committed; the
password exists only in the cluster.

**PowerShell:**

```powershell
$bytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$pw = -join ($bytes | ForEach-Object { $_.ToString('x2') })
kubectl create secret generic sitepulse-database -n sitepulse `
  --from-literal=password=$pw `
  --from-literal=database_url="postgresql://sitepulse:$pw@postgres:5432/sitepulse"
Remove-Variable pw, bytes
```

**Bash/WSL:**

```bash
pw="$(openssl rand -hex 24)"
kubectl create secret generic sitepulse-database -n sitepulse \
  --from-literal=password="$pw" \
  --from-literal=database_url="postgresql://sitepulse:${pw}@postgres:5432/sitepulse"
unset pw
```

The password is hexadecimal, so it needs no URL encoding. Check that the Secret exists without
printing it: `kubectl get secret sitepulse-database -n sitepulse` (DATA must be `2`).

The Secret must exist **before** PostgreSQL starts for the first time: PostgreSQL sets the
password only when it creates a new, empty data directory. If you recreate the Secret with a
different password later, the existing database keeps the old one (see
[Reset the database](#reset-the-database)).

`secret.template.yaml.example` shows the shape of the Secret for reference. Do not fill it in
and commit it.

## 4. Start PostgreSQL

```powershell
kubectl apply -f infra/kubernetes/local/20-postgres.yaml
kubectl rollout status deployment/postgres -n sitepulse --timeout=300s
kubectl get pvc -n sitepulse          # STATUS must be Bound
```

## 5. Run the migrations and wait for them

```powershell
kubectl apply -f infra/kubernetes/local/30-migration-job.yaml
kubectl wait --for=condition=complete job/sitepulse-migrate -n sitepulse --timeout=300s
kubectl logs job/sitepulse-migrate -n sitepulse -c migrate
```

On an empty database the log shows `Applied migration: 001_create_monitoring_tables.sql` and
`Applied migration: 002_add_scan_error.sql`. Do not continue unless `kubectl wait` printed
`condition met`.

## 6. Start the server, worker and client

```powershell
kubectl apply -f infra/kubernetes/local/40-server.yaml -f infra/kubernetes/local/50-worker.yaml
kubectl rollout status deployment/server -n sitepulse --timeout=300s
kubectl rollout status deployment/worker -n sitepulse --timeout=300s

kubectl apply -f infra/kubernetes/local/60-client.yaml
kubectl rollout status deployment/client -n sitepulse --timeout=300s

kubectl get deployments,pods -n sitepulse
```

All Deployments must show `READY 1/1`. The migration Pod shows `Completed`.

## 7. Open SitePulse

Open <http://localhost:8080> in a browser. Check the API through Nginx:

```powershell
Invoke-RestMethod http://localhost:8080/api/health     # status: ok
Invoke-RestMethod http://localhost:8080/api/ready      # status: ready (database reachable)
Invoke-RestMethod http://localhost:8080/api/targets
```

Bash/WSL: `curl http://localhost:8080/api/ready`.

## Operating the local cluster

All commands use the namespace `sitepulse`.

### Inspect Pods and Services

```powershell
kubectl get pods -n sitepulse -o wide
kubectl describe pod <pod-name> -n sitepulse     # events, probe failures, restarts
kubectl get services -n sitepulse
kubectl get endpointslices -n sitepulse          # which Pod IPs each Service sends traffic to
```

### Read logs

```powershell
kubectl logs deployment/server -n sitepulse --tail=50
kubectl logs deployment/worker -n sitepulse --tail=50 -f      # follow; Ctrl+C to stop
kubectl logs deployment/server -n sitepulse --previous        # the container before its last restart
```

The worker prints `Scan cycle completed.` every 5 seconds.

### Check the migration Job

```powershell
kubectl get job sitepulse-migrate -n sitepulse             # COMPLETIONS 1/1
kubectl logs job/sitepulse-migrate -n sitepulse -c wait-for-postgres
kubectl logs job/sitepulse-migrate -n sitepulse -c migrate
```

To run the migrations again (for example after adding a migration and rebuilding the server
image), delete the Job and apply it again. A Job cannot be changed once it has been created.

```powershell
kubectl delete job sitepulse-migrate -n sitepulse
kubectl apply -f infra/kubernetes/local/30-migration-job.yaml
kubectl wait --for=condition=complete job/sitepulse-migrate -n sitepulse --timeout=300s
```

### Inspect PostgreSQL

```powershell
kubectl exec -it deployment/postgres -n sitepulse -- psql -U sitepulse -d sitepulse
```

Useful commands inside `psql`: `\dt` (tables: `monitored_targets`, `scans`,
`schema_migrations`), `select filename, applied_at from schema_migrations;`,
`select count(*) from scans;`, `\q` to quit. Inside the Pod, `psql` connects over the
local socket and does not ask for the password.

### Check the readiness endpoint

Through Nginx, as above: `Invoke-RestMethod http://localhost:8080/api/ready`. Directly against
the server Service from inside the cluster, bypassing Nginx (the client image includes `wget`):

```powershell
kubectl exec deployment/client -n sitepulse -- wget -qO- http://server:3000/ready
```
`/ready` returns 200 only when the server can query the database; Kubernetes uses it as the
readiness probe, so a server that cannot reach the database receives no traffic.

### Restart a Deployment

```powershell
kubectl rollout restart deployment/server -n sitepulse
kubectl rollout status deployment/server -n sitepulse
```

The same works for `worker`, `client` and `postgres`. Restarting `postgres` keeps the data
(it is on the PVC). The server and worker usually restart once while PostgreSQL is down (see
[Known issues](#known-issues)) and recover by themselves.

### Reset the database

This deletes all local SitePulse data:

```powershell
kubectl delete deployment postgres -n sitepulse
kubectl delete pvc postgres-data -n sitepulse
kubectl apply -f infra/kubernetes/local/20-postgres.yaml
```

Then run the migration Job again (delete and apply, as above).

### Remove the cluster

```powershell
kind delete cluster --name sitepulse
```

This deletes the cluster, the Secret and the database volume. The locally built `:kind` images
remain in Docker; remove them with
`docker image rm sitepulse-server:kind sitepulse-worker:kind sitepulse-client:kind`.

## Validation

The manifests can be checked against a running cluster without changing it:

```powershell
kubectl apply --dry-run=server -f infra/kubernetes/local/00-namespace.yaml -f infra/kubernetes/local/10-configmap.yaml -f infra/kubernetes/local/20-postgres.yaml -f infra/kubernetes/local/30-migration-job.yaml -f infra/kubernetes/local/40-server.yaml -f infra/kubernetes/local/50-worker.yaml -f infra/kubernetes/local/60-client.yaml
```

## Known issues

- **Slow cluster start on Docker Desktop.** Without changes, `kind create cluster` failed in about
  most attempts on the Windows/Docker Desktop machine this was tested on (5 of 7: all 3 with
  kind's default v1.37.0 node image and 2 of 4 with v1.36.4), with
  `could not bootstrap the admin user ... context deadline exceeded`: the API server answered too
  slowly for kubeadm's default 1-minute limit. `kind-config.yaml` raises kubeadm's
  `kubernetesAPICall` and `controlPlaneComponentHealthCheck` timeouts to 4 minutes; with that,
  4 of 4 attempts succeeded. If creation still fails, run
  `kind delete cluster --name sitepulse` and try again, and give Docker Desktop more memory.
- **Node image pinned.** `kind-config.yaml` pins `kindest/node:v1.36.4` by digest (from the kind
  v0.33.0 release notes), matching the tested `kubectl` v1.36, so everyone gets the same
  Kubernetes version.- **Server and worker restart when PostgreSQL restarts.** The application's `pg` connection pool
  has no `error` handler, so when PostgreSQL closes idle connections the Node.js process exits
  with `Unhandled 'error' event ... terminating connection due to administrator command`.
  Kubernetes restarts the container and it reconnects. This is existing application behaviour
  (production relies on `restart: unless-stopped` in the same way) and is not changed here.
- **Ordering is manual.** See [Ordering](#how-it-matches-the-existing-application).

## Not included (later units)

No Helm chart, no Argo CD, no Ingress controller, no HorizontalPodAutoscaler, no NetworkPolicy,
no EKS. PostgreSQL here is a single Pod for local use; it is not a production database setup.
