# SitePulse architecture

SitePulse is a website-monitoring platform. A background worker checks every active website on a
fixed interval and stores each result in PostgreSQL. An Express API exposes the monitored targets,
their scan history and a 24-hour health summary. A React dashboard, served by nginx, shows them.

The same application source code and Dockerfiles (`docker/server`, `docker/worker`,
`docker/client`) support three separate environments. Each environment gets its images its own
way, so the image artifacts themselves are **not** shared between them:

| Environment | Purpose | Images | How it is deployed | Database | Monitoring |
|---|---|---|---|---|---|
| **Docker Compose (local)** | Development and integration testing | Built locally by `docker compose build` (`sitepulse-*:latest`) | `docker compose up` (`compose.yml`) | `postgres:18.4` container | none |
| **AWS production** | The production deployment | Built by GitHub Actions and pushed to Amazon ECR, tagged with the full commit SHA | GitHub Actions → Amazon ECR → AWS Systems Manager (SSM) → Docker Compose on one EC2 host (`compose.prod.yml`) | Amazon RDS for PostgreSQL 17 | Amazon CloudWatch (logs, alarms, dashboard) and SNS email |
| **Kubernetes (local Kind)** | GitOps and Kubernetes practice | Built locally (`sitepulse-*:kind`) and loaded into the cluster with `kind load docker-image` | Argo CD syncs Helm charts from Git to a local Kind cluster | `postgres:17` Deployment with a PVC | Prometheus, kube-state-metrics, Grafana, Alertmanager → Slack |

> **AWS production and the Kind cluster are independent deployment targets.** They share the
> source code and the Dockerfiles, nothing else. No pipeline deploys to Kubernetes, Kind does not
> pull from ECR (its images are built locally and loaded with `kind load`), and the
> Prometheus/Grafana/Alertmanager stack runs only on Kind. AWS production is monitored by
> CloudWatch.

## Environment status

- **AWS production: shut down. No AWS production endpoint is running.** The AWS environment was
  previously deployed with Terraform and verified by the project owner. It was then shut down
  with the [shutdown and reactivation runbook](infra/terraform/shutdown-procedure.md) to avoid
  ongoing costs. The runbook destroys everything in `infra/terraform` (VPC, EC2, RDS and its data,
  IAM roles, the SSM document, log groups, alarms, dashboard, SNS). It keeps the Terraform state
  bucket and the resources Terraform does not manage, such as the GitHub OIDC provider and the
  image-publishing role, and leaves the ECR repositories and the database URL parameter for
  review.
- **What the AWS sections describe.** The architecture as defined in Terraform, the workflows
  and the deployment scripts, which a reactivation (`terraform apply`, see the runbook) recreates.
  They do not describe running resources. While AWS is shut down, the `deploy` job of
  `ecr-publish.yml` has no instance to deploy to. The "What has and has not been verified"
  sections in [`docs/automated-deployment.md`](docs/automated-deployment.md#what-has-and-has-not-been-verified)
  and [`infra/terraform/README.md`](infra/terraform/README.md) record what had been tested when
  each change was written; this document adds no runtime verification of its own.
- **Local Kind cluster: runs only when started.** It is independent of AWS and lives on the
  developer machine. When the cluster (or Docker) is stopped, nothing in it is running or
  reachable, including the Prometheus stack and its Slack alerts.
- **Local Docker Compose:** started on demand for development.

---

## Contents

1. [Environment status](#environment-status)
2. [System overview](#system-overview)
3. [Application architecture](#1-application-architecture)
4. [CI/CD and production deployment](#2-cicd-and-production-deployment)
5. [AWS infrastructure](#3-aws-infrastructure)
6. [Kubernetes and GitOps](#4-kubernetes-and-gitops)
7. [Observability](#5-observability)
8. [Key architecture decisions](#6-key-architecture-decisions)
9. [Security boundaries](#7-security-boundaries)
10. [Implementation documentation](#8-implementation-documentation)

---

## System overview

```mermaid
flowchart LR
    user(["Operator / browser"])
    sites(["Monitored websites<br/>(external, HTTP/HTTPS)"])

    subgraph github["GitHub: ananthu-sunil/sitepulse"]
        repo[("Git repository<br/>main branch")]
        ci["ci.yml + terraform-ci.yml<br/>pull-request checks"]
        publish["ecr-publish.yml<br/>validate → publish → deploy"]
    end

    subgraph aws["AWS production (Terraform, one region) · currently shut down"]
        ecr[("Amazon ECR<br/>sitepulse/server · worker · client")]
        ssm["SSM Run Command<br/>sitepulse-production-deploy"]
        ec2["EC2 host (Docker Compose)<br/>client · server · worker"]
        rds[("RDS PostgreSQL 17<br/>private subnets")]
        cw["CloudWatch logs, alarms,<br/>dashboard → SNS email<br/>(no Prometheus metrics)"]
    end

    subgraph kind["Local Kind cluster (GitOps) · runs only when started"]
        argocd["Argo CD"]
        nsapp["namespace sitepulse<br/>client · server · worker · postgres"]
        nsobs["namespace observability<br/>Prometheus · kube-state-metrics<br/>Grafana · Alertmanager"]
    end

    slack(["Slack channel"])

    repo --> ci
    repo -- "push to main" --> publish
    publish -- "OIDC: push images" --> ecr
    publish -- "OIDC: send command" --> ssm
    ssm --> ec2
    ecr -- "pull by commit SHA" --> ec2
    ec2 --> rds
    ec2 -- "container logs" --> cw
    ec2 -. "AWS/EC2 service metrics" .-> cw
    rds -. "AWS/RDS service metrics" .-> cw
    user -- "HTTP :8080" --> ec2
    ec2 -- "scans" --> sites

    repo -- "desired state (Helm charts)" --> argocd
    argocd --> nsapp
    argocd --> nsobs
    nsobs -- "scrapes /metrics" --> nsapp
    nsobs -- "alerts" --> slack
    user -- "127.0.0.1:8080 (NodePort 30080)" --> nsapp
    nsapp -- "scans" --> sites
    dev(["Developer machine<br/>docker build + kind load"]) -. "local :kind images" .-> nsapp
```

---

## 1. Application architecture

```mermaid
flowchart LR
    browser(["Browser"])
    sites(["Monitored websites"])

    subgraph client["client container: nginx"]
        spa["React + TypeScript + Vite<br/>dashboard (static files)"]
        proxy["nginx :80<br/>serves the SPA, proxies /api/<br/>blocks /api/metrics, CSP headers"]
    end

    subgraph server["server container: Express API :3000"]
        api["/targets · /targets/:id<br/>/targets/:id/scans · /targets/:id/status<br/>/health · /ready"]
        smetrics["/metrics (Prometheus)"]
    end

    subgraph worker["worker container: scan worker"]
        sched["Scheduler<br/>every SCAN_INTERVAL_MS (5 s)"]
        wmetrics[":9464 /metrics (Prometheus)"]
    end

    backend[["@sitepulse/backend<br/>shared library compiled into server and worker:<br/>DB repositories · migrations · scanner<br/>SSRF-safe fetch · health calculation"]]

    db[("PostgreSQL<br/>monitored_targets<br/>scans<br/>schema_migrations")]
    migrate["migration (one-off)<br/>backend/dist/db/migrate-cli.js"]

    browser -- "GET / (SPA)" --> proxy
    proxy --- spa
    browser -- "fetch /api/..." --> proxy
    proxy -- "/api/* → http://server:3000/*" --> api
    api -. "uses" .-> backend
    sched -. "uses" .-> backend
    api -- "SQL (pg)" --> db
    sched -- "list active targets,<br/>insert scan results" --> db
    sched -- "HTTP GET, 5 s timeout" --> sites
    migrate -- "applies SQL migrations" --> db
```

### Components

| Component | Implementation | Port | Role |
|---|---|---|---|
| Dashboard | React 19, TypeScript, Vite, React Router (`client/`) | – | Overview, Monitors, Monitor details, Incidents (current outages only), Settings. Calls only same-origin `/api`. |
| nginx | `nginx:alpine` with `docker/client/nginx.conf` | 80 (published as 8080) | Serves the built SPA with an `index.html` fallback for client-side routes. Proxies `/api/` to `server:3000`. Answers `/api/metrics` with 404. Adds a strict Content-Security-Policy and security headers. |
| API server | Express (`server/`) | 3000 | Target CRUD (create, read, activate/deactivate), scan history, 24 h health, `/health` (liveness), `/ready` (database check), `/metrics`. |
| Scan worker | Node.js process (`worker/`) | 9464 (metrics only) | A separate process with no HTTP API. It lists active targets, scans them and records the results. It is independent of the API: either can run, restart or fail without the other. |
| Shared backend | `@sitepulse/backend` (`backend/`) | – | **A library, not a service.** Built once and compiled into the server and worker images. It contains database access, migrations, the scanner, SSRF protection (blocks private and reserved addresses) and the health calculation. |
| Database | PostgreSQL | 5432 | `monitored_targets` (URL, active flag), `scans` (status code, response time, availability, error, timestamp) and `schema_migrations`. |
| Migration | `server` image, `migrate-cli.js` | – | Applies `backend/src/db/migrations/*.sql` before the application starts. Compose: a `migration` service. Production: run by the deploy script. Kubernetes: an Argo CD Sync-hook Job. |

### Request flow (dashboard → API)
1. The browser loads the SPA from nginx. Hashed assets are cached for a year; `index.html` is revalidated.
2. The SPA calls `/api/targets`, `/api/targets/:id/status` and `/api/targets/:id/scans?limit=N`.
   nginx strips `/api` and forwards them to the Express server.
3. The server validates input with Zod, queries PostgreSQL through the shared backend and returns
   JSON. The browser never talks to the server or the database directly.

### Scan flow (worker → websites → database)
1. Every `SCAN_INTERVAL_MS` (5 s) the worker reads the active targets from `monitored_targets`.
2. For each target, the scanner resolves the host, refuses private and reserved addresses, and
   sends an HTTP request with a 5 s timeout. 2xx means available.
3. The result goes into `scans`. Failures are stored too, with `timeout`, `network_error` or
   `unsafe_target`.
4. The API computes health (status, 24 h uptime, average response time, consecutive failures) from
   the stored scans when it is asked.

---

## 2. CI/CD and production deployment

This is the pipeline as implemented. AWS production is currently shut down (see
[Environment status](#environment-status)), so the `deploy` job has no instance to deploy to.

| Workflow | Trigger | AWS access | What it does |
|---|---|---|---|
| `.github/workflows/ci.yml` | pull request to `main` | none | Typecheck, lint, tests on a real PostgreSQL, builds, Docker images, nginx and CSP browser checks, deployment-script tests, Helm lint/render, kubeconform, Argo CD policy checks, promtool/amtool, Grafana dashboard checks |
| `.github/workflows/terraform-ci.yml` | pull request to `main` that changes `infra/terraform/`, `infra/state-bootstrap/` or the workflow | none (mocked provider) | `terraform fmt`, `validate` and `test` for `infra/terraform` and `infra/state-bootstrap` |
| `.github/workflows/ecr-publish.yml` | push to `main` (or a manual run on `main`) | GitHub OIDC, two separate roles | `validate` → `publish` → `deploy` (below) |

```mermaid
sequenceDiagram
    autonumber
    participant Dev as Developer
    participant GH as GitHub (main)
    participant GA as GitHub Actions<br/>ecr-publish.yml
    participant STS as AWS STS (OIDC)
    participant ECR as Amazon ECR
    participant SSM as AWS SSM
    participant EC2 as EC2 host
    participant PS as SSM Parameter Store
    participant RDS as RDS PostgreSQL

    Dev->>GH: merge pull request (ci.yml passed)
    GH->>GA: push event on main
    Note over GA: validate job: no AWS access.<br/>Tests, builds and the three Docker images.
    GA->>STS: publish job: OIDC token → AssumeRoleWithWebIdentity<br/>(image-publishing role, secret AWS_ROLE_ARN)
    GA->>ECR: push sitepulse/server, worker, client<br/>tags: full commit SHA and latest
    GA->>STS: deploy job: OIDC token → sitepulse-production-github-deploy<br/>(trust: this repository, refs/heads/main only)
    GA->>SSM: SendCommand sitepulse-production-deploy<br/>(ReleaseSha, Region, EcrRegistry, each pattern-validated)
    SSM->>EC2: run /opt/sitepulse/scripts/deploy-production.sh
    EC2->>PS: GetParameter /sitepulse/production/database-url (instance role)
    Note over EC2: URL written to tmpfs /run/sitepulse/database-url<br/>and mounted as a Compose secret (never an env var)
    EC2->>ECR: docker login and pull images for this SHA (instance role)
    EC2->>RDS: run the migration with the new configuration
    Note over EC2: docker compose up server worker client<br/>then wait for http://127.0.0.1:8080/api/ready
    GA->>SSM: poll GetCommandInvocation until success or failure
```

Points worth knowing:
- **Two OIDC roles, no access keys.** The image-publishing role (pre-existing, referenced by the
  `AWS_ROLE_ARN` secret, not managed by this Terraform) pushes to ECR. The deployment role
  `sitepulse-production-github-deploy` (Terraform, `github-deploy.tf`) can only call
  `ssm:SendCommand` with the one document `sitepulse-production-deploy` on the one instance, plus
  read the command's result. Both roles trust the account's existing GitHub OIDC provider.
- **Immutable releases.** Production runs exactly the images tagged with the commit SHA that was
  validated and published in the same workflow run. `latest` is never deployed.
- **One deployment at a time.** A concurrency group serializes deployments, and the host script
  takes a lock.
- **No automatic rollback.** A failed deployment stops and reports. The database is never rolled
  back. See [`docs/automated-deployment.md`](docs/automated-deployment.md).

---

## 3. AWS infrastructure

Defined in [`infra/terraform`](infra/terraform/README.md) (names use the prefix
`sitepulse-production`). The state is kept in an encrypted, versioned S3 bucket with S3-native
locking (`use_lockfile`), created by [`infra/state-bootstrap`](infra/state-bootstrap/README.md).
The region is a required variable (`aws_region`) and is not fixed in the repository. The diagram
shows what Terraform defines. These resources are currently destroyed
([Environment status](#environment-status)).

```mermaid
flowchart LR
    internet(["Internet<br/>operators (allowed CIDRs)<br/>monitored websites"])
    gha(["GitHub Actions<br/>(OIDC)"])
    email(["Email subscription<br/>(optional)"])

    subgraph region["AWS region (var.aws_region)"]
        subgraph vpc["VPC sitepulse-production-vpc · 10.20.0.0/16"]
            igw["Internet Gateway"]
            subgraph pub["Public subnet 10.20.0.0/24 · AZ 1"]
                subgraph sgapp["SG sitepulse-production-app"]
                    ec2["EC2 sitepulse-production-app<br/>t3.small · Amazon Linux 2023 x86_64<br/>public IP · IMDSv2 · encrypted root<br/>Docker Compose: client :8080,<br/>server :3000 (internal), worker"]
                end
            end
            subgraph priv["Private subnets 10.20.1.0/24 · 10.20.2.0/24 (AZ 1, AZ 2)<br/>no route to the internet"]
                subgraph sgdb["SG sitepulse-production-database"]
                    rds[("RDS sitepulse-production-postgres<br/>PostgreSQL 17 · db.t4g.micro<br/>gp3 20 GiB · encrypted · Single-AZ<br/>not public · 7-day backups<br/>deletion protection")]
                end
            end
        end

        subgraph regional["Regional services (HTTPS through the Internet Gateway)"]
            ec2role["IAM instance role sitepulse-production-ec2<br/>SSM core · ECR read-only<br/>ssm:GetParameter on one parameter<br/>logs:CreateLogStream / PutLogEvents on 4 groups"]
            deployrole["IAM role sitepulse-production-github-deploy<br/>ssm:SendCommand: one document, one instance"]
            ssmdoc["SSM document<br/>sitepulse-production-deploy"]
            param["SSM Parameter Store SecureString<br/>/sitepulse/production/database-url<br/>(created by hand)"]
            ecr[("ECR sitepulse/server · worker · client<br/>(pre-existing, not in Terraform)")]
            secret["Secrets Manager<br/>RDS-managed master password"]
        end

        subgraph cw["CloudWatch and SNS"]
            logs["Log groups /sitepulse/production/<br/>server · worker · client · migration<br/>14-day retention"]
            alarms["4 alarms<br/>EC2 CPU · EC2 status check<br/>RDS CPU · RDS free storage"]
            dash["Dashboard<br/>sitepulse-production-overview"]
            sns["SNS topic<br/>sitepulse-production-alerts"]
        end
    end

    internet -- "TCP 8080, allowed_app_cidrs only" --> igw
    igw --> ec2
    ec2 -- "egress TCP 443 and 80" --> igw
    ec2 -- "TCP 5432, SG to SG" --> rds
    ec2role -. "attached to" .- ec2
    gha -- "AssumeRoleWithWebIdentity" --> deployrole
    deployrole -- "SendCommand" --> ssmdoc
    ssmdoc -- "runs deploy-production.sh" --> ec2
    ec2 -- "pull images" --> ecr
    ec2 -- "read database URL" --> param
    rds -. "password managed in" .-> secret
    ec2 -- "awslogs driver" --> logs
    ec2 -. "AWS/EC2 service metrics" .-> alarms
    rds -. "AWS/RDS service metrics" .-> alarms
    alarms --> sns
    alarms --- dash
    sns --> email
```

### Traffic boundaries

| Path | Rule |
|---|---|
| Internet → EC2 | Only TCP **8080** (the client nginx), only from `allowed_app_cidrs`. Default: **no ingress at all**. No SSH: administration uses SSM Session Manager. |
| EC2 → internet | Egress TCP 443 (ECR, SSM, CloudWatch, HTTPS sites) and TCP 80 (HTTP sites) through the Internet Gateway. |
| EC2 → RDS | TCP 5432, allowed security group to security group (`app` → `database`). |
| RDS | `publicly_accessible = false`, private subnets whose route table has only the local VPC route. |
| Inside the host | Only nginx publishes a port. The server (`expose: 3000`) and the worker are reachable only on the Compose network. |

**Not implemented** (deliberately, for cost or scope): no load balancer, no HTTPS/ACM, no Route 53,
no NAT Gateway, no VPC endpoints, no Elastic IP, no EKS, no Multi-AZ database. The EC2 host is
prepared by [`scripts/bootstrap-ec2.sh`](docs/ec2-bootstrap.md). After a reboot,
`sitepulse-database-secret.service` restores the tmpfs secret before Docker starts.

---

## 4. Kubernetes and GitOps

A local [Kind](infra/kubernetes/local/README.md) cluster (`kindest/node:v1.36.4`, cluster name
`sitepulse`) runs the same application, built from the same source and Dockerfiles, through Helm
and Argo CD v3.6.6. Its images are not the ECR images: they are built on the developer machine,
tagged `sitepulse-*:kind` and loaded with `kind load docker-image`. Git is the desired state:
Argo CD tracks `main` of `https://github.com/ananthu-sunil/sitepulse.git`.

```mermaid
flowchart LR
    repo[("GitHub main<br/>infra/helm/sitepulse<br/>infra/helm/observability")]
    dev(["Developer machine<br/>docker build + kind load<br/>sitepulse-*:kind images"])
    manual(["Created by hand (never in Git)<br/>namespaces · Secrets"])

    subgraph kind["Kind cluster sitepulse (single node)"]
        subgraph ns_argocd["namespace argocd"]
            argo["Argo CD"]
            proj1["AppProject sitepulse<br/>one repo, one namespace,<br/>no cluster-scoped kinds, no Secrets"]
            app1["Application sitepulse<br/>chart infra/helm/sitepulse<br/>values-kind.yaml"]
            proj2["AppProject sitepulse-observability<br/>one repo, one namespace,<br/>ClusterRole/Binding only, no Secrets"]
            app2["Application sitepulse-observability<br/>chart infra/helm/observability"]
        end

        subgraph ns_app["namespace sitepulse"]
            pg[("postgres:17 Deployment<br/>PVC postgres-data 1Gi<br/>Prune=false, Delete=false")]
            job["Job sitepulse-migrate<br/>Argo CD Sync hook (wave 1)"]
            srv["server Deployment<br/>Service server :3000"]
            wrk["worker Deployment<br/>Service worker-metrics :9464"]
            cli["client Deployment (nginx)<br/>Service client NodePort 30080"]
            sec1["Secret sitepulse-database"]
        end

        subgraph ns_obs["namespace observability"]
            obs["Prometheus · kube-state-metrics<br/>Grafana · Alertmanager"]
            sec2["Secrets grafana-admin,<br/>alertmanager-slack"]
        end
    end

    host(["Host 127.0.0.1:8080"])

    repo -- "desired state" --> argo
    argo --- proj1 --- app1
    argo --- proj2 --- app2
    app1 -- "sync: waves -1 → 3,<br/>prune, self-heal" --> ns_app
    app2 -- "sync: prune, self-heal" --> ns_obs
    dev -. "images" .-> ns_app
    manual -.-> sec1
    manual -.-> sec2
    job --> pg
    srv --> pg
    wrk --> pg
    cli -- "/api/ → server:3000" --> srv
    host --> cli
```

- **Sync order** (sync waves): ConfigMaps (−1) → PostgreSQL, its Service and PVC (0) → migration
  Job (1, a Sync hook recreated on every sync) → server, worker and `worker-metrics` (2) → client
  (3). Init containers make the server and worker wait for the migrations, and the client wait for
  the server's `/ready`.
- **Two Applications, two AppProjects.** `sitepulse` may create only namespaced kinds in
  `sitepulse`. `sitepulse-observability` may additionally create the two cluster-scoped kinds
  kube-state-metrics needs (a read-only ClusterRole and its binding), and only in
  `observability`. Neither project allows Secrets or Namespaces.
- **Automated sync** with `prune`, `selfHeal` and `PruneLast`. The Applications have no cascade
  finalizer, and every PVC is annotated `Prune=false,Delete=false`, so a Git mistake cannot delete
  data.
- **Not part of CI/CD.** No workflow deploys to Kind. The cluster is local, and its images are
  built and loaded by hand.

---

## 5. Observability

SitePulse has two monitoring stacks, one per deployment target. They do not share data.
**Application Prometheus metrics (the server and worker `/metrics` endpoints) are collected only
on Kind. They are not scraped in AWS production**, where CloudWatch receives the container logs
and the EC2 and RDS service metrics only.

```mermaid
flowchart LR
    subgraph k8s["Kind cluster: Prometheus stack (namespace observability)"]
        direction LR
        apim["server /metrics :3000<br/>HTTP rate, latency, in-flight"]
        wrkm["worker /metrics :9464<br/>scans, durations, heartbeat,<br/>last (successful) scan"]
        ksm["kube-state-metrics v2.21.0 :8080<br/>Pods, Deployments, restarts, PVCs"]
        prom["Prometheus v3.13.7 :9090<br/>scrape 15 s · 7 days on PVC<br/>10 alert rules"]
        graf["Grafana 13.4.0 :3000<br/>dashboard uid sitepulse-overview<br/>(provisioned from Git)"]
        am["Alertmanager v0.35.1 :9093<br/>group · route by severity · inhibit"]
        slack(["Slack #sitepulse-alerts<br/>(incoming webhook from Secret)"])
        apim --> prom
        wrkm --> prom
        ksm --> prom
        prom -- "PromQL" --> graf
        prom -- "firing alerts" --> am
        am --> slack
    end

    subgraph awsmon["AWS production: CloudWatch (currently shut down)"]
        direction LR
        dlogs["Docker awslogs driver<br/>server · worker · client · migration"]
        lg["CloudWatch Logs<br/>/sitepulse/production/*"]
        ec2met["AWS/EC2 service metrics<br/>CPU, status checks"]
        rdsmet["AWS/RDS service metrics<br/>CPU, free storage"]
        al["4 CloudWatch alarms"]
        db["Dashboard<br/>sitepulse-production-overview"]
        topic["SNS sitepulse-production-alerts"]
        mail(["Email"])
        noprom["Not collected in AWS:<br/>application Prometheus metrics<br/>(server and worker /metrics are not scraped)"]
        dlogs -- "container logs" --> lg
        ec2met --> al
        rdsmet --> al
        al --> topic --> mail
        ec2met --> db
        rdsmet --> db
        al --> db
    end
    classDef absent stroke-dasharray: 5 5
    class noprom absent
```

| | Kind (Prometheus stack) | AWS production (CloudWatch) |
|---|---|---|
| Application metrics | Yes: Prometheus scrapes the server and worker `/metrics` | **No.** There is no Prometheus in AWS; the server and worker `/metrics` endpoints are not scraped |
| Infrastructure signals | kube-state-metrics (object state, not CPU or memory) | AWS/EC2 and AWS/RDS service metrics: CPU, status checks, free storage |
| Logs | `kubectl logs` | CloudWatch Logs, 14-day retention |
| Alerts | 10 Prometheus rules (API down, worker metrics down, heartbeat missing, scans stalled, error rate, latency, scan failures, missing replicas, restarts, missing targets) → Alertmanager → Slack | 4 alarms → SNS → email |
| Dashboards | Grafana, provisioned from `dashboards/*.json` | CloudWatch dashboard |
| Defined in | [`infra/helm/observability`](infra/helm/observability/README.md) | [`infra/terraform/observability.tf`](infra/terraform/README.md#cloudwatch-observability) |

Alertmanager routing: `critical` alerts go to `slack-critical` (reminder every hour) and `warning`
alerts to `slack-warning` (every 4 hours); anything else goes to `slack-default`. A critical alert
suppresses the warnings of the same component. The `/metrics` endpoints are internal: nginx
answers `/api/metrics` with 404 in every environment.

---

## 6. Key architecture decisions

| Decision | Why |
|---|---|
| Separate API and worker processes on a shared library | Scanning load and failures never block the API, and both scale and restart independently. The library keeps the database and scanner code in one place without a third network service. |
| PostgreSQL as the only state | Targets and scan history are relational and small. Migrations are explicit SQL files tracked in `schema_migrations`. |
| Same-origin `/api` behind nginx | The browser needs no CORS and no server address. One public port (8080), and the API is never exposed directly. |
| One EC2 host with Docker Compose instead of ECS/EKS | Lowest cost and complexity for one small service. The same Compose model as local development. |
| No NAT Gateway | The public-subnet host reaches AWS APIs through the Internet Gateway; RDS needs no internet. Saves the NAT cost. |
| GitHub OIDC with narrowly scoped roles | No long-lived AWS keys. The deployment role can run exactly one command on one instance. |
| SSM Run Command instead of SSH | No inbound administration port and no SSH keys. Every deployment is recorded by SSM and CloudTrail. |
| Immutable SHA-tagged images in ECR (AWS) | What the pipeline validated is what production runs, and every release is traceable to a commit. Kind uses separately built local `:kind` images. |
| Database URL in Parameter Store, mounted as a file | The password never appears in Git, images, environment variables or `docker inspect`. |
| Kind with Argo CD for Kubernetes | Demonstrates GitOps (pull-based, self-healing, auditable) without the cost of a managed cluster, kept separate from production. |
| Separate AppProjects for app and observability | Only the observability project may create the read-only ClusterRole that kube-state-metrics needs; the application project stays namespace-only. |
| Native Prometheus files, no Operator | Rules, dashboards and Alertmanager configuration are plain files in Git, validated in CI with promtool and amtool. |

---

## 7. Security boundaries

- **Network:** in AWS, only port 8080 from explicitly allowed CIDRs; RDS reachable only from the
  application security group; no SSH. On Kind, the NodePort is bound to `127.0.0.1`, and every
  observability Service is ClusterIP (reach them with `kubectl port-forward`).
- **Identity:** GitHub Actions uses OIDC only, with two separate roles. The deployment role is
  limited to `main` and to one SSM document on one instance. The instance role can read one SSM
  parameter and write to four log groups.
- **Secrets:** nothing in Git. AWS: RDS manages its master password in Secrets Manager; the
  application URL is a SecureString parameter, delivered as a tmpfs file. Kind: `sitepulse-database`,
  `grafana-admin` and `alertmanager-slack` are created by hand, and the AppProjects cannot manage
  Secrets at all. CI fails if a Slack webhook URL is ever committed.
- **Application:** Zod input validation; parameterized SQL; the scanner refuses private and
  reserved addresses (SSRF protection); `/metrics` is not reachable through nginx.
- **Browser:** a strict Content-Security-Policy (`'self'` only, no inline scripts or styles),
  `X-Frame-Options: DENY` and `nosniff`. The dashboard stores only its theme preference locally.
- **Known gap:** the API and dashboard have **no authentication**. Anyone who can reach port 8080
  can add and pause monitors, which is why ingress is limited to allowed CIDRs.

---

## 8. Implementation documentation

| Area | Document |
|---|---|
| Project overview, API, local development | [README.md](README.md) |
| Dashboard (React client) | [client/README.md](client/README.md) |
| API server · worker · shared backend | [server/README.md](server/README.md) · [worker/README.md](worker/README.md) · [backend/README.md](backend/README.md) |
| AWS infrastructure (Terraform) | [infra/terraform/README.md](infra/terraform/README.md) |
| Terraform state bucket | [infra/state-bootstrap/README.md](infra/state-bootstrap/README.md) |
| Shutdown and reactivation runbook | [infra/terraform/shutdown-procedure.md](infra/terraform/shutdown-procedure.md) |
| EC2 host bootstrap | [docs/ec2-bootstrap.md](docs/ec2-bootstrap.md) |
| Automated deployment (OIDC, SSM) | [docs/automated-deployment.md](docs/automated-deployment.md) |
| Kind cluster | [infra/kubernetes/local/README.md](infra/kubernetes/local/README.md) |
| Helm application chart | [infra/helm/sitepulse/README.md](infra/helm/sitepulse/README.md) |
| Argo CD GitOps | [infra/argocd/README.md](infra/argocd/README.md) |
| Prometheus, Grafana, Alertmanager | [infra/helm/observability/README.md](infra/helm/observability/README.md) |
