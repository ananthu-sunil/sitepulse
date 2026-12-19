# SitePulse GitOps with Argo CD (local Kind cluster)

Argo CD keeps the SitePulse deployment on the local Kind cluster equal to what is in Git: the
Helm chart `infra/helm/sitepulse` with `values-kind.yaml`, on the `main` branch of
`https://github.com/ananthu-sunil/sitepulse.git`. A second, separate Application deploys the
metrics and alerting stack (Prometheus, kube-state-metrics, Grafana and Alertmanager) from
`infra/helm/observability`; see [section 15](#15-observability-prometheus-kube-state-metrics-grafana-and-alertmanager).

Everything here is local. No EKS, no AWS, no public endpoints. The Argo CD UI is reached only
through `kubectl port-forward`.

## 1. What GitOps is

The desired state of the deployment lives in Git. A controller in the cluster (Argo CD)
continuously compares the cluster with Git and changes the cluster until both match. You
change the deployment by committing to Git, not by running `kubectl apply` or `helm upgrade`.

| | GitHub Actions (CI) | Argo CD (GitOps) |
|---|---|---|
| Runs | On GitHub, on every pull request | In the Kind cluster, all the time |
| Does | Tests, builds images, validates the chart and these manifests | Renders the chart from Git and applies it; undoes manual changes |
| Touches the cluster | Never | Yes, it is the only thing that should |

## 2. Architecture

```text
Developer --git push--> GitHub (main)
                           |  Argo CD polls the repository (about every 3 minutes)
                           v
   Kind cluster ---------------------------------------------------------------
   | namespace argocd:    repo-server  ->  helm template infra/helm/sitepulse   |
   |                                       -f values-kind.yaml                  |
   |                      application-controller  -> compare with live state,   |
   |                                                 sync in waves, self-heal    |
   | namespace sitepulse: ConfigMaps, PostgreSQL + PVC, migration Job,          |
   |                      server, worker, client (NodePort 30080)               |
   ------------------------------------------------------------------------------
                           |  127.0.0.1:8080 (kind-config.yaml)
                           v
                     http://localhost:8080
```

| File | Purpose |
|---|---|
| `00-appproject.yaml` | AppProject `sitepulse`: only this repository, only namespace `sitepulse` on the local cluster, no cluster-scoped resources, and only the kinds the chart renders (ConfigMap, Service, PersistentVolumeClaim, Deployment, Job). **No Secrets.** |
| `10-application.yaml` | Application `sitepulse`: chart `infra/helm/sitepulse`, `targetRevision: main`, `valueFiles: [values-kind.yaml]`, release name `sitepulse`, automated sync with **prune** and **self-heal**, retry 3 times. |
| `20-observability-appproject.yaml` | AppProject `sitepulse-observability`: same repository, only namespace `observability`, cluster-scoped kinds limited to **ClusterRole and ClusterRoleBinding**, namespaced kinds ConfigMap, PVC, Service, ServiceAccount, Deployment. **No Secrets, no Namespaces.** See section 15. |
| `30-observability-application.yaml` | Application `sitepulse-observability`: chart `infra/helm/observability`, `targetRevision: main`, namespace `observability`, prune and self-heal, retry 3 times, no finalizer. |

Argo CD renders the chart with `helm template`. It does not run `helm install`, so `helm list`
shows nothing for an Argo CD-managed app, and **you must not run `helm upgrade` on it**.

### Sync order and the migration Job

Argo CD applies resources in sync waves and waits until each wave is healthy before it starts
the next one. The annotations are in the chart. Plain Helm ignores them.

| Wave | Resources | Waits for |
|---|---|---|
| -1 | ConfigMaps `sitepulse-config`, `sitepulse-scripts` | applied |
| 0 | PVC `postgres-data`, Service and Deployment `postgres` | PostgreSQL ready, PVC Bound |
| 1 | Job `sitepulse-migrate-1` (**Sync hook**) | Job completed |
| 2 | Service and Deployment `server`, Deployment `worker` | server ready (`/ready`) |
| 3 | Service and Deployment `client` | client ready |

Why it is built this way:

- **The Job is an Argo CD Sync hook.** Under `helm template`, `.Release.Revision` is always 1,
  so the Job name never changes. An ordinary Job would then fail with `field is immutable` as
  soon as its image changed. As a hook with `hook-delete-policy: BeforeHookCreation`, Argo CD
  deletes the old Job and creates a fresh one on every sync. The migration CLI skips applied
  migrations, so running it on every sync is safe.
- **No PreSync hook.** A PreSync hook runs before PostgreSQL exists on a fresh install. The
  hook is in the Sync phase, in wave 1, after PostgreSQL (wave 0) is healthy.
- **The PVC is in the same wave as PostgreSQL.** Kind's StorageClass binds a volume only when a
  Pod uses it, and Argo CD considers a PVC healthy only when it is Bound. An earlier wave would
  wait forever.
- **A failed migration stops the sync.** Waves 2 and 3 are not applied, so the old server and
  worker keep running. The failed Job's Pods are kept (`restartPolicy: Never`) so you can read
  the error.
- **The init containers stay** (`wait-for-migrations`, `wait-for-server`). They protect the order
  when Pods restart outside a sync and when the chart is used with plain Helm.

### Pruning and the database

`prune: true` deletes resources that are removed from Git. The database is protected:

- The PVC has `argocd.argoproj.io/sync-options: Prune=false,Delete=false`: never pruned, and kept
  even if the Application is deleted with cascade.
- The Application has **no** `resources-finalizer.argocd.argoproj.io`, so deleting the
  Application leaves all SitePulse resources running.
- The Secret `sitepulse-database` is created by hand, so Argo CD never tracks or prunes it.
- `PruneLast=true`: pruning happens only after every wave is healthy.

## 3. Install Argo CD on Kind

Prerequisites: the Kind cluster from `infra/kubernetes/local/` and the `:kind` images loaded into
it (see [the Kind README](../kubernetes/local/README.md), steps 1 and 2). Check that `kubectl`
points at it:

```powershell
kubectl config current-context        # must print kind-sitepulse
```

Install the pinned release **v3.6.6** (latest stable release when this was written, 10 December
2026) with the official manifest. `--server-side` is required by the Argo CD docs because some
CRDs are too large for client-side apply.

```powershell
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.6/manifests/install.yaml
kubectl wait --for=condition=Available deployment --all -n argocd --timeout=15m
kubectl rollout status statefulset/argocd-application-controller -n argocd --timeout=15m
```

The first start pulls several images and took more than 10 minutes in testing. To upgrade
later, change the version in the URL (and `ARGOCD_VERSION` in `.github/workflows/ci.yml`).

## 4. UI access

Port-forward the API server to your machine only (in a separate terminal, leave it running):

```powershell
kubectl port-forward service/argocd-server -n argocd 8443:443
```

Open <https://localhost:8443>. The certificate is self-signed, so the browser warns once. Do not
change the Service to NodePort or LoadBalancer.

The user is `admin`. The initial password is in a Secret. This copies it to the clipboard
without printing it:

```powershell
$b64 = kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath='{.data.password}'
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) | Set-Clipboard
Remove-Variable b64
```

```bash
kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath='{.data.password}' | base64 -d; echo
```

Change the password after the first login (User Info > Update Password), then delete the
bootstrap Secret: `kubectl delete secret argocd-initial-admin-secret -n argocd`.

### Optional: Argo CD CLI

Download v3.6.6 from the [release page](https://github.com/argoproj/argo-cd/releases/tag/v3.6.6)
(`argocd-windows-amd64.exe`, rename to `argocd.exe`, and check it against `cli_checksums.txt`),
or `brew install argocd` on macOS/WSL. The simplest login uses your kubeconfig and needs no
password or port-forward:

```powershell
kubectl config set-context --current --namespace=argocd
argocd login --core
argocd app list
argocd app get sitepulse
argocd app sync sitepulse
argocd app history sitepulse
kubectl config set-context --current --namespace=default
```

## 5. Repository connection

The repository is public, so Argo CD reads it anonymously. **No repository credentials are
configured and none belong in Git.** If the repository ever becomes private, add a read-only
deploy key through the UI (Settings > Repositories) or `argocd repo add`, never in these files.

## 6. AppProject and Application

See section 2 for what they allow. Apply both:

```powershell
kubectl apply -f infra/argocd/
```

`kubectl apply` reads only the `.yaml` files, in name order, so each project is created before
its Application. After that, change them only through Git. The directory also contains the
observability Application: create its namespace first (section 15), or that Application stays
in an error state until you do. The SitePulse Application is not affected either way.

## 7. Secret prerequisites

Create the namespace and the database Secret **before** the first sync. The chart only
references `sitepulse-database` (keys `password` and `database_url`). The AppProject does not
even allow Argo CD to manage Secrets.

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
If SitePulse already runs in the namespace, the Secret already exists: do not recreate it,
because the existing database keeps its password.

## 8. Initial deployment

### On a clean cluster (or a new namespace)

1. Install Argo CD (section 3) and create the namespace and Secret (section 7).
2. `kubectl apply -f infra/argocd/`
3. Watch it: `kubectl get application sitepulse -n argocd -w`, or the UI. In testing the first
   sync took about two minutes and went through the waves in order.
4. Open <http://localhost:8080>.

### Taking over the existing deployment

Your cluster may already run SitePulse. **Do not delete the namespace or the PVC.**

**If it was installed with the Helm chart** (`helm list -n sitepulse` shows `sitepulse`), Argo CD
can adopt it in place. The release name is `sitepulse` in both, so the Deployment selectors match.

1. Stop using `helm upgrade`/`helm rollback` on this namespace from now on.
2. `kubectl apply -f infra/argocd/`
3. Argo CD applies the chart over the existing resources. The Pods are replaced once (the chart
   version label changed), PostgreSQL re-mounts the **same** PVC, and the old Helm migration Job
   `sitepulse-migrate-1` is replaced by the hook Job. Tested: data written before the takeover was
   still there afterwards.
4. Optional: Helm's release record (`sh.helm.release.v1.sitepulse.v1` Secret) is left behind and is
   harmless. Deleting it only removes Helm's bookkeeping, not SitePulse:
   `kubectl delete secret -n sitepulse -l owner=helm,name=sitepulse`. Do **not** run
   `helm uninstall`: it would delete the resources.

**If it was deployed with the plain manifests** (`infra/kubernetes/local/*.yaml`, no Helm release),
the Deployments have different, immutable selectors, so Argo CD cannot update them. Controlled
replacement that keeps the data (downtime of about two minutes):

```powershell
kubectl delete deployment client worker server postgres -n sitepulse
kubectl delete job sitepulse-migrate -n sitepulse --ignore-not-found
kubectl apply -f infra/argocd/
```

This deletes only Deployments and the old Job. The PVC `postgres-data`, the Services, the
ConfigMap and the Secret stay. Argo CD takes over the PVC and Services and recreates the
Deployments, and PostgreSQL starts on the existing data. This path was not run in testing.

**Operations that destroy local data:** `kubectl delete namespace sitepulse`,
`kubectl delete pvc postgres-data -n sitepulse`, `helm uninstall` followed by deleting the PVC,
and `kind delete cluster`. None of them is part of the procedures above.

## 9. Automatic synchronization

The Application has `automated` sync. Argo CD checks Git about every three minutes. A new commit
that changes the rendered manifests is synced without anyone running a command. To check
immediately, refresh the Application: UI **Refresh**, `argocd app get sitepulse --refresh`, or

```powershell
kubectl annotate application sitepulse -n argocd argocd.argoproj.io/refresh=normal --overwrite
```

Every sync runs the migration hook again (it finds nothing to do unless the image has new
migrations).

## 10. Self-healing demonstration

`selfHeal: true` undoes manual changes to tracked resources. This is only for demonstrating drift
detection; **never use `kubectl edit`/`scale`/`patch` as a way to deploy**.

```powershell
kubectl scale deployment/worker -n sitepulse --replicas=0
kubectl get deployment worker -n sitepulse -w          # back to 1 within seconds

kubectl patch configmap sitepulse-config -n sitepulse --type merge -p '{\"data\":{\"SCAN_INTERVAL_MS\":\"1\"}}'
kubectl get configmap sitepulse-config -n sitepulse -o jsonpath='{.data.SCAN_INTERVAL_MS}'   # back to the Git value
```

(Windows PowerShell 5.1 needs the escaped `\"` quotes in `-p`. In Bash use
`-p '{"data":{"SCAN_INTERVAL_MS":"1"}}'`.) In testing, the worker was back after 8 seconds and the
ConfigMap after 4 seconds. These self-heal syncs only re-applied the changed resources and did
not run the migration hook.

`kubectl rollout restart` is **not** treated as drift: it only adds an annotation that is not in
Git, and Argo CD leaves it alone (tested).

## 11. Git-based configuration updates

Example: scan every 10 seconds instead of 5. Edit `infra/helm/sitepulse/values-kind.yaml`:

```yaml
config:
  scanIntervalMs: "10000"
```

Commit it, open a pull request (CI validates the chart and the Argo CD manifests), merge to `main`.
Argo CD then syncs: ConfigMap → PostgreSQL (unchanged) → migration hook → server and worker
roll with the new setting → client. Check it:

```powershell
kubectl get configmap sitepulse-config -n sitepulse -o jsonpath='{.data.SCAN_INTERVAL_MS}'
kubectl exec deployment/worker -n sitepulse -c worker -- printenv SCAN_INTERVAL_MS
```

In testing (on a test branch), Argo CD picked up the commit 11 seconds after the push and was
Synced and Healthy after 89 seconds.

**Application code changes** (new images): the Kind images use the fixed tag `:kind`, so Git does
not change. Rebuild and load the images as in the [Helm README](../helm/sitepulse/README.md#after-changing-application-code),
then run `argocd app sync sitepulse` (or UI **Sync**). That runs the migration hook with the newly
loaded server image. Then run `kubectl rollout restart deployment/server deployment/worker -n sitepulse`.
A unique image tag committed to `values-kind.yaml` makes this a normal Git change instead.

## 12. Rollback

With GitOps, a rollback is a Git change: **`git revert <commit>`**, push, merge to `main`, and Argo
CD syncs back to the previous state.

`argocd app rollback` is refused while automated sync is on (`rollback cannot be initiated when
auto-sync is enabled`, tested). It would also be undone by the next sync. Use it only in an
emergency, after disabling auto-sync in the UI, and fix Git afterwards.

Database migrations are never rolled back (there are no down-migrations). An older image must work
with the newer schema.

After reverting a change whose migration **failed**, the cluster already matches Git again, so the
app shows `Synced`/`Healthy` and Argo CD does not start a new sync on its own. The last operation
still says `Failed` and the failed Job remains. Run `argocd app sync sitepulse` (or UI **Sync**)
once to clear it (tested).

## 13. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Application `Unknown` / `ComparisonError` mentioning the repository | Argo CD cannot reach GitHub. Check `kubectl logs deployment/argocd-repo-server -n argocd`. |
| `application destination ... is not permitted in project` / `resource ... is not permitted` | The AppProject forbids it. Only namespace `sitepulse` and the five whitelisted kinds are allowed. Change the project in Git if a new kind is really needed. |
| Sync stuck at `waiting for healthy state of apps/Deployment/postgres` | PostgreSQL does not start. Usually the Secret is missing: `kubectl describe pod -n sitepulse -l app.kubernetes.io/component=postgres`. |
| Sync stuck at `waiting for completion of hook batch/Job/sitepulse-migrate-1`, then `Failed` | The migration failed. Read it: `kubectl logs job/sitepulse-migrate-1 -n sitepulse -c migrate` (failed Pods are kept: `kubectl get pods -n sitepulse -l app.kubernetes.io/component=migration`). The old server and worker keep running. Fix the migration in Git or revert. Argo CD retries 3 times (30 s, 60 s, 120 s), then waits for the next change. |
| `ErrImageNeverPull` | The `:kind` image is not loaded into Kind. Run `kind load docker-image ...`. |
| `Service "client" is invalid: ... 30080: provided port is already allocated` | Another Service uses node port 30080, often the plain-manifest deployment. See section 8. |
| `field is immutable` on a Deployment | The Deployment was created by the plain manifests (other selector). See section 8, plain manifests. |
| App keeps going `OutOfSync` after you change something | Self-heal is reverting a manual change. Make the change in Git. |
| `helm list` does not show the app | Expected. Argo CD uses `helm template`, not Helm releases. |

## 14. Teardown

Stop Argo CD from managing SitePulse but **keep SitePulse running** (no finalizer, so nothing is
deleted):

```powershell
kubectl delete -f infra/argocd/10-application.yaml
kubectl delete -f infra/argocd/00-appproject.yaml
```

The same works for the observability Application (`30-...`, then `20-...`). Prometheus and
kube-state-metrics keep running, and the Prometheus PVC is never deleted by Argo CD.

Remove Argo CD itself (SitePulse in namespace `sitepulse` is not affected):

```powershell
kubectl delete -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.6/manifests/install.yaml
kubectl delete namespace argocd
```

Removing SitePulse and its data is a separate, deliberate step. See the
[Helm README](../helm/sitepulse/README.md#teardown).

## 15. Observability: Prometheus, kube-state-metrics, Grafana and Alertmanager

A second Application, `sitepulse-observability`, deploys `infra/helm/observability` (Prometheus
v3.13.7 with alert rules, kube-state-metrics v2.21.0, Grafana 13.4.0 and Alertmanager v0.35.1) into
the namespace `observability`. What the chart does,
the scrape targets, PromQL and troubleshooting are in
[`infra/helm/observability/README.md`](../helm/observability/README.md).

**Why a separate Application and AppProject.** kube-state-metrics needs a read-only ClusterRole and
a ClusterRoleBinding (Nodes and Namespaces are cluster-scoped, and it reports Pods in every
namespace). The `sitepulse` project deliberately allows **no** cluster-scoped kinds, and that stays
unchanged. The new project `sitepulse-observability` allows exactly those two cluster-scoped kinds
and nothing else: no Namespaces, no CRDs, no webhooks. Its namespaced kinds are limited to what the
chart renders (ConfigMap, PVC, Service, ServiceAccount, Deployment), with no Secrets and no
wildcards. A mistake in the observability chart can therefore never touch the SitePulse
namespace, and vice versa.

**Why the namespace is created by hand.** A Namespace is cluster-scoped, and allowing Argo CD to
create it (`CreateNamespace=true` or a whitelisted Namespace kind) would widen the project for a
one-time step. The same rule already applies to `sitepulse`.

Bootstrap, once, after the change is merged to `main`:

```powershell
kubectl config current-context          # must print kind-sitepulse
kubectl create namespace observability --dry-run=client -o yaml | kubectl apply -f -
# Grafana's admin Secret and the Slack webhook Secret (never in Git). Commands, PowerShell and Bash:
# infra/helm/observability/README.md, "Grafana admin Secret" and "Slack webhook Secret".
kubectl apply -f infra/argocd/
kubectl get application sitepulse sitepulse-observability -n argocd
```

**Grafana needs no project change.** It is a Deployment, a Service, a PVC and three ConfigMaps:
kinds the `sitepulse-observability` project already allows. It has no ServiceAccount, no RBAC and no
Secret of its own; it reads the hand-made `grafana-admin` Secret by reference, which Argo CD does
not manage. The same Application syncs it, with the same prune and self-heal. The Grafana PVC is
protected like the Prometheus PVC. Grafana's first start can take over 10 minutes (database
migrations), and the Application shows `Progressing` until then.

**Alertmanager and the alert rules need no project change either.** The rules and the
Alertmanager configuration are ConfigMaps, and Alertmanager is a Deployment with a ClusterIP Service:
kinds the project already allows. The Slack webhook lives in the hand-made Secret
`alertmanager-slack` (key `webhook-url`), which the Pod mounts as a file. Mounting an existing
Secret needs no Argo CD permission, and because the project still has no Secret kind, Argo CD can
never create, overwrite or prune it. No PVC: Alertmanager keeps its silences on an `emptyDir`.
`infra/argocd/` itself is unchanged by this milestone. The existing Application syncs the new
resources once the branch is merged to `main`. Create `alertmanager-slack` **before** that sync,
otherwise the Alertmanager Pod waits in `ContainerCreating`.

`kubectl apply -f infra/argocd/` re-applies the two existing files unchanged and adds the two new
ones. The `--dry-run=client -o yaml | kubectl apply` form makes namespace creation repeatable: it
does nothing if the namespace already exists.

The same merge also updates the `sitepulse` chart (new `worker-metrics` Service and the worker's
`metrics` port), which the existing Application syncs by itself. Its Pods restart once because the
chart version label changed. The Prometheus targets for the server and worker show `up == 0`
until the images are rebuilt with the Milestone 1 metrics code; the steps are in the
[observability README](../helm/observability/README.md#rebuild-the-sitepulse-images-first).

Health: the first sync takes a few minutes while the two images are pulled. The Application is
`Healthy` once Prometheus is ready and the PVC is bound.

## Validation in CI

The `argocd` job in `.github/workflows/ci.yml` runs on every pull request, with no cluster and no
credentials:

- `helm template` with `values-kind.yaml` (as Argo CD renders it) and with the default values, and
  of `infra/helm/observability`.
- `kubeconform` v0.8.0, strict, against Kubernetes 1.36.4 schemas (pinned commit).
- `kubeconform` against JSON schemas generated from the **Argo CD v3.6.6** Application and
  AppProject CRDs.
- `promtool check config` on the rendered `prometheus.yml` and alert rules, `promtool check rules`
  and `promtool test rules` (unit tests of every alert), with the same pinned Prometheus image the
  chart deploys (`scripts/tests/extract-prometheus-config.py` enforces that they match).
- `amtool check-config` on the rendered `alertmanager.yml`, with the pinned Alertmanager image.
- `scripts/tests/check-alerting.py`: the ten alerts with severity, component, runbook and only real
  metrics, severity routes and inhibition, the webhook only from the Secret file, and no Slack
  webhook URL anywhere in the repository.
- `scripts/tests/check-argocd.py`: the decisions a schema cannot check, for **both** Applications and
  AppProjects:
  - SitePulse: the sync-wave order, the migration hook and its delete policy, PVC
    `Prune=false,Delete=false`, the project limits (no cluster-scoped kinds) and no Secrets, `main`
    and `values-kind.yaml`, the release name matching the Deployment selectors, and the
    `worker-metrics` Service selecting exactly the worker Pods on port 9464.
  - Observability: branch, path and namespace, the project's exact whitelists, the rendered resource
    set (no other monitoring components), ClusterIP Services, pinned images, the protected
    Prometheus PVC, 7-day retention, the five scrape jobs, and read-only KSM RBAC without Secrets,
    bound only to its own ServiceAccount.
  - Grafana: protected PVC, no token, non-root 472, the admin password only from `grafana-admin`,
    no anonymous access, one default read-only datasource with uid `sitepulse-prometheus`, a file
    provider the UI cannot change, and the rendered dashboards identical to the files in Git.
  - Alerting: the rules mounted and loaded by `rule_files`, Prometheus sending only to the
    Alertmanager Service, Alertmanager unclustered, non-root, read-only, without a PVC or token,
    the Secret `alertmanager-slack` mounted (not optional) exactly where `api_url_file` reads it,
    no webhook in environment variables, and nothing exposed outside the cluster.
- `scripts/tests/check-grafana-dashboard.py`: dashboard JSON, datasource uids, only real metric
  names, and every query parsed by the pinned Prometheus image.

Run the policy check locally:

```powershell
helm template sitepulse infra/helm/sitepulse -n sitepulse -f infra/helm/sitepulse/values-kind.yaml | Out-File -Encoding utf8 $env:TEMP\render-kind.yaml
# cmd redirect, not a PowerShell pipe: Windows PowerShell re-encodes native output and would corrupt
# the dashboard's UTF-8 title, which the byte-for-byte dashboard check then reports.
cmd /c "helm template sitepulse-observability infra/helm/observability -n observability > %TEMP%\render-observability.yaml"
python scripts/tests/check-argocd.py $env:TEMP\render-kind.yaml $env:TEMP\render-observability.yaml
```

## What was tested

On a separate Kind test cluster (kind v0.33.0, node v1.36.4) with Argo CD v3.6.6, with the
Application pointed at a test branch instead of `main`:

- **Adopting a Helm-installed SitePulse:** synced in wave order, the same PVC was kept and the
  earlier data was still there.
- **Clean install in a new namespace:** PVC bound in wave 0, then the hook, then server and worker,
  then the client. No restarts.
- **Git change of `scanIntervalMs`:** synced automatically, and the worker used the new value.
- **Self-heal:** the scaled-down worker and an edited ConfigMap were both restored, and
  `rollout restart` was left alone.
- **Failing migration** (throwaway images): the sync failed after retries, server and worker stayed
  on the old images, the API stayed ready, and the failed Pods' logs were readable.
- **Recovery:** `git revert` plus a manual sync returned the app to Healthy. `argocd app rollback`
  was refused while auto-sync is on.
- **Repeated syncs** recreated the hook Job each time, with no immutable-field errors.

Not tested: the plain-manifest takeover (section 8), the UI through port-forward, and the
Application tracking `main` itself (that only works after this branch is merged).

**Observability (section 15)**, on another throwaway Kind cluster with Argo CD v3.6.6 and both
Applications pointed at the feature branch: after creating the namespace and applying this
directory, both Applications became Synced and Healthy with the restricted projects. All four
Prometheus targets were `up`, kube-state-metrics logged no RBAC errors, and self-heal restored a
manually scaled kube-state-metrics.
