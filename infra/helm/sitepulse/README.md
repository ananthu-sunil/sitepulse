# SitePulse Helm chart (local Kind cluster)

This chart deploys the existing SitePulse application (API server, scan worker, Nginx client and
PostgreSQL 17) to a local Kubernetes cluster. It packages the plain manifests in
[`infra/kubernetes/local/`](../../kubernetes/local/README.md) as one Helm release, with the same
architecture, images, probes, resources and secret handling.

It is for local learning and testing on Kind. It does not use AWS, EKS, ECR, Terraform or the
production database, and it contains no credentials.

## Prerequisites

- A running Kind cluster created from `infra/kubernetes/local/kind-config.yaml` (port
  `127.0.0.1:8080` → node port 30080). See steps 1 and 2 of
  [the Kind README](../../kubernetes/local/README.md#1-create-the-cluster) to create it and to
  build and load the `:kind` images.
- [Helm](https://helm.sh/docs/intro/install/) 4 (tested with v4.3.3). Windows:
  `winget install Helm.Helm`; macOS: `brew install helm`.
- `kubectl` pointing at the Kind cluster: `kubectl config current-context` must print
  `kind-sitepulse`.
- **Do not mix Helm and the plain manifests in one namespace.** If you deployed with
  `kubectl apply` before, remove those resources first (see [Switching from the plain
  manifests](#switching-from-the-plain-manifests)).

All commands are run from the repository root. They work the same in PowerShell and Bash unless
shown separately (PowerShell uses a backtick `` ` `` for line continuation, Bash a backslash).

## Chart structure

```text
infra/helm/sitepulse/
├── Chart.yaml                  chart name, version, minimum Kubernetes version
├── values.yaml                 defaults (documented inline)
├── values-kind.yaml            local Kind overrides: :kind tags, pullPolicy Never, nodePort 30080
├── files/
│   └── wait-for-migrations.cjs init-container script used by the server and worker
└── templates/
    ├── _helpers.tpl            labels, image names, Secret volume, wait-for-migrations init container
    ├── configmap.yaml          sitepulse-config (settings) and sitepulse-scripts (the script above)
    ├── postgres.yaml           PVC postgres-data, Service postgres, Deployment postgres
    ├── migration-job.yaml      Job sitepulse-migrate-<revision>
    ├── server.yaml             Service server (ClusterIP), Deployment server
    ├── worker.yaml             Deployment worker, Service worker-metrics (ClusterIP :9464, scraped by Prometheus)
    ├── client.yaml             Service client (NodePort), Deployment client
    └── NOTES.txt               printed after install/upgrade
```

Resource names are fixed (`postgres`, `server`, `worker`, `client`, `sitepulse-config`,
`postgres-data`), the same as the plain manifests. `docker/client/nginx.conf` proxies `/api/` to
the hostname `server`, and the database URL in the Secret points at `postgres`, so those names
must not depend on the release name. Consequence: **one SitePulse release per namespace.**

## How migration ordering works

The required order is: PostgreSQL starts → PostgreSQL is ready → migrations run → server and
worker start → client starts. Helm creates all resources of a release at about the same time,
so the chart does **not** rely on creation order and does **not** use a Helm hook. Each step
waits for the previous one inside the cluster instead:

| Step | Who waits | How |
|---|---|---|
| PostgreSQL ready | Migration Job, init container `wait-for-postgres` | Loops on `pg_isready -h postgres` (same as the plain manifests). |
| Migrations applied | Server and worker, init container `wait-for-migrations` | Runs `files/wait-for-migrations.cjs` with the app image's own Node.js and `pg`. It lists the `.sql` files in the image (`/app/backend/dist/db/migrations`) and polls `schema_migrations` until every one is recorded. Read-only; it never applies migrations. |
| Server ready | Client, init container `wait-for-server` | Loops on `wget http://server:3000/ready`. |

The migrations themselves are applied only by the Job, with the existing CLI
(`node backend/dist/db/migrate-cli.js`) from the **server** image. Running it again is safe:
applied migrations are skipped.

Why not a Helm hook: a `pre-install` hook runs before PostgreSQL exists, and a
`post-install`/`post-upgrade` hook runs only after Helm has already created (and, with `--wait`,
waited for) the server and worker. Neither gives "migrations before the app".

**Argo CD.** The same chart is deployed by Argo CD ([`infra/argocd`](../../argocd/README.md)), which
renders it with `helm template`. There the Job is an Argo CD **Sync hook** in sync wave 1
(annotations in `migration-job.yaml`; plain Helm ignores them). Argo CD recreates it on every sync,
after PostgreSQL (wave 0) is healthy and before the server and worker (wave 2), and the client is
wave 3. Do not use `helm upgrade` on a namespace that Argo CD manages.

Failed migration attempts keep their Pods (`restartPolicy: Never`), so
`kubectl logs job/sitepulse-migrate-<revision> -n sitepulse -c migrate` shows the error.
The Job's name contains the release revision (`sitepulse-migrate-1`, `-2`, ...) because a Job
cannot be changed after creation. Every install and upgrade creates a new Job and Helm deletes
the previous one. A rollback re-creates the Job of the revision it rolls back to.

During an upgrade that adds a migration, the **new** server and worker Pods wait in
`Init:0/1` until the new Job has applied it, while the old Pods keep running (rolling update).
This was tested with a throwaway image that added a 20-second no-op migration: the new Pods
waited until the Job completed, the old Pods kept serving (`/api/ready` returned 200 throughout),
and the switch-over happened right after the Job finished.

Verified on Kind (container start times from one install): PostgreSQL started 06:56:26,
`pg_isready` succeeded 06:56:38, migrations ran 06:56:40–41, server and worker started 06:56:45,
client started 06:56:49 after the server was ready. No container restarted.

## Create the database Secret

The chart only **references** an existing Secret (`database.existingSecret`, default
`sitepulse-database`). It never creates it and there are no credentials in any values file.
The Secret needs two keys:

| Key | Used by | Value |
|---|---|---|
| `password` | PostgreSQL (`POSTGRES_PASSWORD`) | The password of the `sitepulse` database user. |
| `database_url` | Migration, server, worker | `postgresql://sitepulse:<password>@postgres:5432/sitepulse`, mounted as the file `/run/secrets/database_url` and read through `DATABASE_URL_FILE` (as in production). |

Create the namespace and the Secret with a random password, **before** the first install:

```powershell
kubectl create namespace sitepulse
$bytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$pw = -join ($bytes | ForEach-Object { $_.ToString('x2') })
kubectl create secret generic sitepulse-database -n sitepulse `
  --from-literal=password=$pw `
  --from-literal=database_url="postgresql://sitepulse:$pw@postgres:5432/sitepulse"
Remove-Variable pw, bytes
```

```bash
kubectl create namespace sitepulse
pw="$(openssl rand -hex 24)"
kubectl create secret generic sitepulse-database -n sitepulse \
  --from-literal=password="$pw" \
  --from-literal=database_url="postgresql://sitepulse:${pw}@postgres:5432/sitepulse"
unset pw
```

Check it without printing it: `kubectl get secret sitepulse-database -n sitepulse` (DATA `2`).
PostgreSQL uses the password only when it initializes an empty volume; changing the Secret later
does not change the password of an existing database (see [Reset the database](#reset-the-database)).

## Install

```powershell
helm lint infra/helm/sitepulse -f infra/helm/sitepulse/values-kind.yaml
helm upgrade --install sitepulse infra/helm/sitepulse -n sitepulse `
  -f infra/helm/sitepulse/values-kind.yaml `
  --wait --wait-for-jobs --timeout 10m
```

- `upgrade --install` installs the first time and upgrades afterwards, so the same command is
  used for both.
- `--wait --wait-for-jobs` makes Helm wait until every Deployment is ready **and** the migration
  Job has completed. The command returns `STATUS: deployed` only when SitePulse is up. On Kind
  this took about one minute.
- Always pass `-n sitepulse`: the release must be in the same namespace as the Secret.

Then check and open the application:

```powershell
kubectl get deployments,pods,jobs -n sitepulse
Invoke-RestMethod http://localhost:8080/api/ready     # status: ready
```

Open <http://localhost:8080>. Bash: `curl http://localhost:8080/api/ready`.

## Upgrade

After changing values or the chart:

```powershell
helm upgrade sitepulse infra/helm/sitepulse -n sitepulse `
  -f infra/helm/sitepulse/values-kind.yaml `
  --wait --wait-for-jobs --timeout 10m
```

Changing a setting from the ConfigMap (for example `--set config.scanIntervalMs=10000`) restarts
the server and worker automatically (`checksum/config` annotation).

### After changing application code

The Deployments use the fixed tag `:kind` with `imagePullPolicy: Never`. The Kind node only has
the images you loaded into it, so **a code change reaches the cluster only after the image has
been rebuilt and loaded again with `kind load docker-image`**. `kubectl rollout restart` on its
own starts new Pods from whatever `:kind` image the node already has; it never rebuilds or
fetches anything. And because the tag does not change, `helm upgrade` alone does not restart the
Deployments either.

Which images to rebuild depends on what changed (see the `COPY` lines in `docker/*/Dockerfile`):

| Changed | Rebuild and load | Then |
|---|---|---|
| `backend/` (shared package, **including `backend/src/db/migrations/`**) | server **and** worker | Procedure A |
| `server/` only | server | `kubectl rollout restart deployment/server -n sitepulse` |
| `worker/` only | worker | `kubectl rollout restart deployment/worker -n sitepulse` |
| `client/` or `docker/client/nginx.conf` only | client | `kubectl rollout restart deployment/client -n sitepulse` |
| `package.json` or `package-lock.json` (root or any workspace) | server, worker **and** client | Procedure A, then restart the client |

Build commands (from the repository root; the same in PowerShell and Bash):

```powershell
docker build -f docker/server/Dockerfile -t sitepulse-server:kind .
docker build -f docker/worker/Dockerfile -t sitepulse-worker:kind .
docker build -f docker/client/Dockerfile -t sitepulse-client:kind .
```

Load only the images you rebuilt, for example the server and worker:

```powershell
kind load docker-image sitepulse-server:kind sitepulse-worker:kind --name sitepulse
```

**Procedure A: `backend/` changes (may contain new migrations).** Both images contain the
migration files: the migration Job runs them from the **server** image, and the worker's
`wait-for-migrations` check reads them from the **worker** image, so rebuild and load both. Then
run the migrations **before** restarting the application:

```powershell
# 1. Run a new migration Job. Every helm upgrade creates sitepulse-migrate-<new revision>,
#    which uses the server image you just loaded. Server and worker are not restarted by this.
helm upgrade sitepulse infra/helm/sitepulse -n sitepulse -f infra/helm/sitepulse/values-kind.yaml --wait --wait-for-jobs --timeout 10m
kubectl logs job/sitepulse-migrate-<new revision> -n sitepulse -c migrate    # "Applied migration: ..." or nothing pending

# 2. Start the server and worker from the new images.
kubectl rollout restart deployment/server deployment/worker -n sitepulse
kubectl rollout status deployment/server -n sitepulse --timeout=300s
kubectl rollout status deployment/worker -n sitepulse --timeout=300s
```

`helm status sitepulse -n sitepulse` shows the new revision number. If you restart the server and
worker before step 1, nothing breaks: their new Pods wait in `Init:0/1` (the image expects a
migration that no Job has applied yet) until you run step 1, while the old Pods keep running.
Do not delete the waiting Pods; run step 1.

**Server-only changes** do not touch migrations, so a restart is enough. Any later
`helm upgrade` runs the migration Job with the newer server image, which is harmless.

**Alternative: a unique tag per build.** Tag the images, for example `sitepulse-server:dev-2`,
load them, and pass the tag to Helm:

```powershell
helm upgrade sitepulse infra/helm/sitepulse -n sitepulse -f infra/helm/sitepulse/values-kind.yaml `
  --set server.image.tag=dev-2 --set worker.image.tag=dev-2 --wait --wait-for-jobs --timeout 10m
```

A changed tag changes the Deployments and the migration Job together, so no restart is needed,
and the init containers keep the order (Job first, then server and worker). Use the same tag for
the server and worker when `backend/` changed.
## Rollback

```powershell
helm history sitepulse -n sitepulse
helm rollback sitepulse <revision> -n sitepulse --wait --wait-for-jobs --timeout 10m
```

A rollback restores the Kubernetes resources and values of that revision. It does **not** undo
database migrations: there are no "down" migrations. Rolling back to an image that expects fewer
migrations works only if the newer schema is compatible with it.

## Values

All defaults are in `values.yaml` with comments. The most important ones:

| Value | Default | `values-kind.yaml` | Meaning |
|---|---|---|---|
| `server.image` / `worker.image` / `client.image` `.repository` | `sitepulse-server` / `-worker` / `-client` | same | Image names. The migration Job always uses `server.image`. |
| `*.image.tag` | `latest` | `kind` | Image tag. |
| `*.image.pullPolicy` | `IfNotPresent` | `Never` | `Never`: use only images loaded with `kind load`; never pull from a registry. |
| `server.replicas`, `worker.replicas`, `client.replicas` | `1` | | Pod count. |
| `worker.metrics.port` / `worker.metrics.service.name` / `.port` | `9464` / `worker-metrics` / `9464` | | Worker metrics port (also passed as `WORKER_METRICS_PORT`) and its internal ClusterIP Service. |
| `*.resources` | see file | | CPU and memory requests and limits (same as the plain manifests). |
| `server.readinessProbe` / `livenessProbe` | `GET /ready` / `GET /health` | | Full probe objects, replaced as a whole. |
| `client.readinessProbe` / `livenessProbe` | `GET /` | | |
| `postgres.readinessProbe` / `livenessProbe` | `pg_isready` | | |
| `postgres.image.tag` | `17` | | PostgreSQL major version. |
| `postgres.persistence.size` | `1Gi` | | PVC size. |
| `postgres.persistence.storageClassName` | `""` (cluster default) | | Kind's default is `standard`. |
| `postgres.persistence.keepOnUninstall` | `true` | | Keep the PVC on `helm uninstall`. |
| `client.service.type` / `nodePort` | `NodePort` / `null` (random) | `NodePort` / `30080` | How the client is exposed. 30080 matches `kind-config.yaml`. |
| `client.waitForServer` | `true` | | Client init container that waits for the server. |
| `database.existingSecret` | `sitepulse-database` | | Existing Secret. Required. |
| `database.passwordKey` / `urlKey` | `password` / `database_url` | | Key names in that Secret. |
| `database.name` / `user` | `sitepulse` / `sitepulse` | | Must match the URL in the Secret. |
| `config.*` | as in `compose.yml` | | `NODE_ENV`, pool settings, `SCAN_INTERVAL_MS`. |
| `migration.backoffLimit` | `4` | | Retries of the migration Job. |
| `waitForMigrations.migrationsPath` | `/app/backend/dist/db/migrations` | | Where the images keep the migration files. |

Show the effective values of the release: `helm get values sitepulse -n sitepulse --all`.

## Validation

No cluster needed:

```powershell
helm lint infra/helm/sitepulse --strict
helm lint infra/helm/sitepulse -f infra/helm/sitepulse/values-kind.yaml --strict
helm template sitepulse infra/helm/sitepulse -n sitepulse -f infra/helm/sitepulse/values-kind.yaml
```

Against the Kind cluster without changing anything (the API server validates every object):

```powershell
helm upgrade --install sitepulse infra/helm/sitepulse -n sitepulse -f infra/helm/sitepulse/values-kind.yaml --dry-run=server
```

Rendering fails with a clear message if `database.existingSecret` is empty.

## Operating

```powershell
kubectl get deployments,pods,jobs,pvc -n sitepulse
kubectl logs deployment/server -n sitepulse -c server --tail=50
kubectl logs deployment/worker -n sitepulse -c worker --tail=50
kubectl logs deployment/server -n sitepulse -c wait-for-migrations     # the ordering check
kubectl logs job/sitepulse-migrate-<revision> -n sitepulse -c wait-for-postgres
kubectl logs job/sitepulse-migrate-<revision> -n sitepulse -c migrate
kubectl exec -it deployment/postgres -n sitepulse -- psql -U sitepulse -d sitepulse
helm status sitepulse -n sitepulse
```

`helm status` prints the current revision, and so the migration Job name. In `psql`,
`select filename, applied_at from schema_migrations;` lists the applied migrations.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `helm upgrade --install` waits and then fails with `context deadline exceeded` | Something never became ready. Run `kubectl get pods -n sitepulse` and look at the first component that is not ready, in the order PostgreSQL → migration → server/worker → client. |
| Pods in `CreateContainerConfigError` | The Secret `sitepulse-database` or one of its keys is missing. `kubectl describe pod <pod> -n sitepulse` names it. Create the Secret, then run the install again. |
| Pods in `ErrImageNeverPull` | The `:kind` image was not loaded into Kind. Run `kind load docker-image ...` (Kind README, step 2). |
| Server/worker stuck in `Init:0/1` | Their `wait-for-migrations` init container is waiting. `kubectl logs deployment/server -n sitepulse -c wait-for-migrations` says why (`ECONNREFUSED`: PostgreSQL down; `schema_migrations does not exist yet` or `Not applied yet: ...`: the Job has not finished). Check the Job logs. |
| Migration Job fails (`BackoffLimitExceeded`) | `kubectl logs job/sitepulse-migrate-<revision> -n sitepulse -c migrate`. A `password authentication failed` usually means the Secret was recreated with a new password while the PVC still has the old database: see [Reset the database](#reset-the-database). |
| `Service "client" is invalid: ... nodePort: Invalid value: 30080: provided port is already allocated` | Another Service (often the plain-manifest deployment) uses 30080. See [Switching from the plain manifests](#switching-from-the-plain-manifests). |
| `... exists and cannot be imported into the current release` | A resource with the same name was created outside Helm. Same fix. |
| Client stuck in `Init:0/1` | It waits for `http://server:3000/ready`; fix the server first. |
| Server and worker restart once when PostgreSQL restarts | Existing application behaviour (the `pg` pool has no `error` handler); they recover by themselves. See the Kind README, "Known issues". |

## Switching from the plain manifests

Helm cannot take over resources created by `kubectl apply`. Delete them first, **keeping the
Secret**. This deletes the local database volume (`postgres-data`), so local data is lost:

```powershell
kubectl delete -n sitepulse `
  -f infra/kubernetes/local/60-client.yaml -f infra/kubernetes/local/50-worker.yaml `
  -f infra/kubernetes/local/40-server.yaml -f infra/kubernetes/local/30-migration-job.yaml `
  -f infra/kubernetes/local/20-postgres.yaml -f infra/kubernetes/local/10-configmap.yaml
```

Then [install](#install). Alternatively delete and recreate the whole Kind cluster.

## Reset the database

Deletes all local SitePulse data:

```powershell
helm uninstall sitepulse -n sitepulse --wait
kubectl delete pvc postgres-data -n sitepulse
```

Then install again. A new, empty database is created with the password currently in the Secret.

## Teardown

Remove the release (keeps the Secret and, by default, the PVC with the data):

```powershell
helm uninstall sitepulse -n sitepulse --wait
```

Helm prints `These resources were kept due to the resource policy: [PersistentVolumeClaim]
postgres-data`. A later install with the same release name and namespace re-uses that volume and
its data (verified). To remove everything:

```powershell
kubectl delete pvc postgres-data -n sitepulse
kubectl delete namespace sitepulse          # also deletes the Secret
kind delete cluster --name sitepulse        # or remove the whole local cluster
```

## Verified on Kind

On kind v0.33.0 (node image v1.36.4), Helm v4.3.3, with the `:kind` images built from this
repository:

- `helm lint --strict` (default and Kind values), `helm template`, and a server-side dry run of
  the rendered manifests passed.
- Install: all Pods ready in about 60 seconds with no restarts; ordering as described above.
  Through <http://localhost:8080>: the page loaded, `/api/ready` returned `ready`, a target was
  created and the worker recorded scans.
- Upgrade with `--set config.scanIntervalMs=10000`: Job `sitepulse-migrate-2` ran (nothing
  pending), server and worker restarted with the new setting, data kept.
- Rollback to revision 1: setting restored, Job `sitepulse-migrate-1` re-created and completed.
- Uninstall kept the PVC; a reinstall re-used the same volume and the earlier data was still there.
- Upgrade to images with an extra (throwaway, 20-second) migration: new Pods waited in `Init:0/1`,
  old Pods served without interruption, switch-over after the Job completed.
- `--dry-run=server` against the installed release validated everything and created no revision.
- Same-tag code change with a new migration (throwaway images re-tagged `:kind`, loaded with
  `kind load`): restarting first left the new server and worker Pods in `Init:0/1` waiting for the
  migration while the old Pods served; the following `helm upgrade` ran `sitepulse-migrate-2` with
  the reloaded server image (same image ID as the new server Pod) and released them. `helm upgrade`
  by itself did not restart the Deployments.

Not covered: EKS, an Ingress controller, and multiple releases in one namespace.
