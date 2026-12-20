# SitePulse

SitePulse is a website availability monitoring application and DevOps portfolio project. A React dashboard manages monitored URLs through an Express API; an independent worker periodically checks active targets and stores results in PostgreSQL. The repository also contains reproducible local container and Kubernetes deployments, an AWS deployment path, infrastructure as code, CI/CD, and monitoring/alerting configurations.

## Features

- Manage monitored targets and pause or resume checks.
- Persist scan status, response time, timestamps, and scan errors; query recent history and 24-hour health.
- Dashboard pages for overview, monitors, monitor details, incidents, and settings. Views use API data; unavailable API capabilities are identified in the UI.
- Prometheus metrics from the API and worker, plus Kubernetes observability with Prometheus, kube-state-metrics, Grafana, and Alertmanager/Slack.
- PostgreSQL migrations, Docker images, Compose orchestration, Kind manifests, Helm charts, and Argo CD GitOps.
- Terraform for an AWS VPC, EC2 application host, private RDS PostgreSQL, IAM, logging, alarms, and deployment prerequisites.

## Architecture

```mermaid
flowchart LR
  Browser -->|HTTP :8080| Nginx[Client container / Nginx]
  Nginx -->|/api| API[Express API :3000]
  API --> DB[(PostgreSQL)]
  Worker[Scan worker] --> DB
  Worker --> Targets[Monitored websites]
  Prom[Prometheus] -->|scrape| API
  Prom -->|scrape :9464| Worker
  Prom --> KSM[kube-state-metrics]
  Grafana --> Prom
  Prom --> Alertmanager --> Slack
```

Local Compose and Kind use an in-cluster/local PostgreSQL service. The Terraform AWS design places EC2 in a public subnet and RDS in two private subnets; production Compose runs on EC2 and connects to RDS. Kubernetes observability is a separate Argo CD application and is not the AWS production monitoring path (AWS CloudWatch resources are provisioned by Terraform).

## Technology

TypeScript, Node.js 24 in CI, React 19, Vite, Express 5, PostgreSQL, `pg`, Zod, Prometheus client, Docker/Compose, Kubernetes/Kind, Helm, Argo CD, Terraform, AWS EC2/RDS/ECR/SSM/CloudWatch, and GitHub Actions.

## Repository map

| Path | Purpose |
|---|---|
| `client/` | React dashboard; see [client README](client/README.md). |
| `server/` | Express API and API metrics. |
| `worker/` | Scheduled scan process and worker metrics. |
| `backend/` | Shared database, migrations, scanning, and health library. |
| `docker/`, `compose*.yml` | Container builds and local/production Compose definitions. |
| `infra/terraform/` | AWS application infrastructure. |
| `infra/state-bootstrap/` | S3 Terraform state bucket bootstrap. |
| `infra/kubernetes/local/` | Plain manifests for local Kind. |
| `infra/helm/sitepulse/` | Application Helm chart. |
| `infra/helm/observability/` | Prometheus, Grafana, Alertmanager, and KSM chart. |
| `infra/argocd/` | SitePulse and observability Applications/AppProjects. |
| `scripts/`, `deploy/`, `docs/` | Host bootstrap, deployment, restore, and operational procedures. |
| `.github/workflows/` | CI, ECR publishing/production deployment, and Terraform validation. |

## Application and API

`backend` owns database access, migrations, scan execution, outbound network safety, and health calculations. `server` exposes `/health`, database-backed `/ready`, `/metrics`, and target routes: `GET /targets`, `GET /targets/:id`, `POST /targets`, `PATCH /targets/:id`, `GET /targets/:id/scans` (default 50, maximum 100), and `GET /targets/:id/status` (24-hour window). `worker` loads active targets, scans them on `SCAN_INTERVAL_MS`, persists results, and shuts down gracefully. Its metrics endpoint defaults to port 9464 (`WORKER_METRICS_PORT`).

The dashboard is served at `/` and uses Nginx to proxy API requests under `/api`; see the client README for route details, CSP, and current limitations. Server metrics are exposed at `/metrics` on the API port (3000 by default).

## Local development

Prerequisites: Node.js 24, npm, Docker with Compose, and Git. From the repository root:

```bash
cp .env.example .env
npm ci
npm run dev:up
```

PowerShell equivalent for the first command: `Copy-Item .env.example .env`. Compose builds/starts PostgreSQL, the migration job, API, worker, and client; the browser dashboard is at <http://localhost:8080>. The API is reachable at `http://localhost:3000` and PostgreSQL at `localhost:5432`. Use `npm run dev:build` to rebuild and start. `compose.dev.yml` publishes the database port; the default `compose.yml` also maps the client to port 8080. Configuration names/defaults are in [`.env.example`](.env.example). Change sample passwords for local use and do not commit `.env`.

To run workspace checks: `npm run typecheck`, `npm test`, and `npm run build`; the client also has `npm run lint --workspace=client`. Tests requiring PostgreSQL use `DATABASE_TEST_URL` and the database setup documented in the workspace scripts.

## Docker Compose

`compose.yml` defines PostgreSQL 18.4, a one-shot migration, API, worker, and client. The API and worker wait for successful migrations. It has a named PostgreSQL volume. `compose.dev.yml` publishes PostgreSQL on 5432. `compose.prod.yml` is a separate EC2 production overlay: it consumes SHA-tagged ECR images, file-backed `DATABASE_URL_FILE`, and sends container logs to pre-created CloudWatch log groups. Production deployment and secret handling are described in [automated deployment](docs/automated-deployment.md) and [Terraform](infra/terraform/README.md).

## AWS architecture and provisioning

Terraform in `infra/terraform/` creates a VPC with one public EC2 subnet and two private RDS subnets, internet gateway (no NAT), encrypted gp3 EC2/RDS storage, IAM instance/deploy roles, RDS-managed master credentials, CloudWatch log groups, SNS/email alarms, and a dashboard. App ingress is restricted by `allowed_app_cidrs`; the database is private. EC2 has no SSH key and is administered through SSM. Review costs and the detailed resource/security notes in the [Terraform README](infra/terraform/README.md).

Provision the state bucket separately using [state bootstrap](infra/state-bootstrap/README.md), then initialize/plan/apply the Terraform root as documented there. Terraform does not publish images or deploy the app; credentials, ECR publication, and host bootstrap/deployment are separate steps documented in `docs/`.

## CI/CD

The workflows under `.github/workflows/` are:

- `ci.yml` (`CI`): PR validation, tests/builds, container builds, client/Nginx and CloudWatch logging checks, Helm rendering, and Argo CD/observability policy checks.
- `ecr-publish.yml` (`Publish SitePulse Images to ECR`): on `main`, validates the commit, publishes server/worker/client images to ECR tagged by commit SHA and `latest`, then submits production deployment through SSM using GitHub OIDC.
- `terraform-ci.yml` (`Terraform CI`): PR format, validate, and offline tests for both Terraform roots.

The production deployment uses `scripts/ci/ssm-deploy.sh` to submit and poll the SSM command; the host runs `scripts/deploy-production.sh`. This path is distinct from Argo CD GitOps.

## Kubernetes, Helm, and GitOps

For plain Kind manifests, follow [`infra/kubernetes/local/README.md`](infra/kubernetes/local/README.md). The application chart is [`infra/helm/sitepulse`](infra/helm/sitepulse/README.md); observability is [`infra/helm/observability`](infra/helm/observability/README.md). Argo CD configuration lives in [`infra/argocd`](infra/argocd/README.md): `00-appproject.yaml` and `10-application.yaml` define SitePulse, while `20-observability-appproject.yaml` and `30-observability-application.yaml` define observability. Namespaces and database/monitoring secrets are created outside Argo CD as documented; secrets are not committed.

## Observability and alerts

The API serves Prometheus metrics on its HTTP port. The worker has a dedicated metrics listener. The observability Helm chart configures Prometheus scraping for application endpoints and Kubernetes state, provisions Grafana dashboards, and loads SitePulse alert rules. Alertmanager routes alerts to Slack using a pre-created Secret-backed webhook file; no webhook belongs in Git. This Kubernetes stack is separate from Terraform's CloudWatch logs, alarms, SNS notifications, and dashboard for AWS infrastructure. See the [observability README](infra/helm/observability/README.md) for metrics, rules, secret setup, validation, and troubleshooting.

## Configuration and operations

Local example variables are in [`.env.example`](.env.example); Terraform inputs are in `infra/terraform/variables.tf` and `terraform.tfvars.example`; Helm values and Kubernetes ConfigMaps are under `infra/helm/` and `infra/kubernetes/local/`. Production secrets are provided at runtime (SSM Parameter Store to the EC2 host and Kubernetes Secrets created out of band). Do not paste credentials into README files or Git.

Operational references: [EC2 bootstrap](docs/ec2-bootstrap.md), [automated production deployment](docs/automated-deployment.md), Terraform [shutdown procedure](infra/terraform/shutdown-procedure.md), and [state migration](infra/terraform/STATE-MIGRATION.md).

## Validation and project status

The repository includes unit/integration tests and offline CI checks for app builds, container builds, Terraform roots, chart rendering, Kubernetes schemas, Prometheus/Alertmanager configuration, alert behavior, dashboard queries, and Argo CD policy. Those checks do not prove a live AWS deployment or every operational procedure; consult the individual infrastructure READMEs for the scope and evidence of their verification. No future features are described here as implemented.
