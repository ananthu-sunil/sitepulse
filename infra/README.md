# Infrastructure and deployment

This directory contains distinct deployment targets and their source configuration:

- [`terraform/`](terraform/README.md): AWS VPC, EC2, RDS, IAM, CloudWatch, and deployment infrastructure.
- [`state-bootstrap/`](state-bootstrap/README.md): separately managed S3 bucket used for Terraform remote state.
- [`kubernetes/local/`](kubernetes/local/README.md): plain manifests for local Kind.
- [`helm/sitepulse/`](helm/sitepulse/README.md): SitePulse application chart.
- [`helm/observability/`](helm/observability/README.md): Prometheus, kube-state-metrics, Grafana, and Alertmanager chart.
- [`argocd/`](argocd/README.md): Argo CD Applications and restricted AppProjects for the two charts.

These are not one deployment pipeline. The AWS path uses EC2, RDS, ECR, SSM, and CloudWatch. The local Kubernetes path uses Kind and can be installed with manifests, Helm, or Argo CD. Read the component README before applying changes; secrets and namespaces are provisioned separately where specified.
