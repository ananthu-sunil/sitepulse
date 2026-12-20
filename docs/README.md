# Operational documentation

- [`ec2-bootstrap.md`](ec2-bootstrap.md) covers host setup for Amazon Linux 2023, including the SSM-driven bootstrap flow and prerequisites before deployment.
- [`automated-deployment.md`](automated-deployment.md) describes the GitHub Actions → ECR → SSM → EC2 Compose production deployment path.
- [`../infra/terraform/shutdown-procedure.md`](../infra/terraform/shutdown-procedure.md) covers stopping the AWS deployment and related resources.
- [`../infra/terraform/STATE-MIGRATION.md`](../infra/terraform/STATE-MIGRATION.md) documents Terraform state migration.

The production workflow deploys the validated commit SHA after the image publication job succeeds on `main`. The EC2 deployment script obtains the database URL through SSM Parameter Store and mounts it to containers as a file-backed secret. Kubernetes/Argo CD procedures are documented separately in [`../infra/argocd/README.md`](../infra/argocd/README.md).
