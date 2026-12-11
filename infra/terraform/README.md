# SitePulse infrastructure (Terraform)

This directory creates the AWS foundation for running SitePulse with Docker
Compose on one EC2 instance and a private PostgreSQL database. It does **not**
deploy the application. Installing Docker on the host, copying the deployment
scripts and running a deployment are the next milestone.

Nothing here has been applied. Read the cost section before you run
`terraform apply`.

## What it creates

```text
                Internet
                   |  TCP 8080, only from allowed_app_cidrs
          +--------v---------+  Internet Gateway
          |  public subnet   |
          |  EC2 (AL2023)    |--- HTTPS (443) ---> ECR, SSM, Secrets Manager
          |  public IP       |
          +--------+---------+
                   |  TCP 5432, only from the EC2 security group
     +-------------v--------------+
     | 2 private subnets, 2 AZs   |   no route to the internet
     |  RDS PostgreSQL, Single-AZ |
     +----------------------------+
```

| File | Resources |
|---|---|
| `network.tf` | VPC, Internet Gateway, 1 public subnet, 2 private subnets in different AZs, public route table (default route to the IGW), private route table (no routes), associations. **No NAT Gateway.** |
| `security-groups.tf` | `app` group: inbound 8080 from `allowed_app_cidrs` only; outbound 443, 80 and 5432 (to the database group). `database` group: inbound 5432 from the `app` group only. **No SSH rule.** |
| `iam.tf` | EC2 role and instance profile with `AmazonSSMManagedInstanceCore`, `AmazonEC2ContainerRegistryReadOnly`, and one inline policy allowing `ssm:GetParameter` on a single parameter. |
| `ec2.tf` | One Amazon Linux 2023 x86_64 instance, public IP, encrypted gp3 root volume, IMDSv2 required, no key pair. |
| `rds.tf` | DB subnet group and one PostgreSQL instance: private, Single-AZ, encrypted, automated backups, password generated and managed by RDS in Secrets Manager. |
| `outputs.tf` | VPC ID, instance ID and public IP, database address/port/endpoint, secret ARN, database name. **Never a password.** |
| `main.tf` | Account, partition, AZ and AMI lookups, shared name and tags. |
| `tests/infrastructure.tftest.hcl` | Offline tests that check the properties above (see [Tests](#tests)). |

Not created: ALB, ACM, Route 53, HTTPS, NAT Gateway, VPC endpoints, Elastic IP,
EKS, the SSM parameter, the ECR repositories (they already exist), or any
deployment automation.

## Prerequisites

1. **Terraform 1.9 or newer** (tested with 1.17.3).
   - Windows: `winget install HashiCorp.Terraform`
   - macOS: `brew tap hashicorp/tap && brew install hashicorp/tap/terraform`
   - Linux and other options: <https://developer.hashicorp.com/terraform/install>
2. **AWS credentials for a person or role that may create these resources**
   (VPC, EC2, IAM, RDS, Secrets Manager). Use SSO or a named profile, for
   example `export AWS_PROFILE=my-admin`. Do **not** use the GitHub Actions
   user: it is for CI and has deliberately small permissions.
3. The AWS CLI (to find your public IP, to create the SSM parameter and to
   start Session Manager sessions) and, for the Session Manager CLI, the
   [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html).

## Quick start

```bash
cd infra/terraform

# 1. Your local, git-ignored variables file
cp terraform.tfvars.example terraform.tfvars        # PowerShell: Copy-Item terraform.tfvars.example terraform.tfvars
#    Edit it: set aws_region and allowed_app_cidrs (see "Variables" below).

# 2. Download the AWS provider (versions are pinned by .terraform.lock.hcl)
terraform init

# 3. Check formatting and validity (no AWS access needed)
terraform fmt -check -recursive
terraform validate
terraform test            # offline tests, no AWS access needed

# 4. Preview. This reads AWS (AZs, AMI, instance type) but changes nothing.
terraform plan -out tfplan

# 5. Only after reading the plan and the cost section:
terraform apply tfplan
```

`terraform init -backend=false` is enough for `fmt`, `validate` and `test` if
you have no credentials yet.

`terraform.tfvars`, `tfplan`, `*.tfstate` and `.terraform/` are in `.gitignore`.
`.terraform.lock.hcl` **is** committed on purpose: it pins the provider version.

## Variables

| Variable | Default | Meaning |
|---|---|---|
| `aws_region` | **none, required** | Region to deploy into. No region is assumed anywhere. |
| `allowed_app_cidrs` | `[]` | IPv4 ranges allowed to open `http://<public-ip>:8080`. **Empty means nobody can reach the app.** Use your own address as `x.x.x.x/32`. Avoid `0.0.0.0/0`: the app is HTTP only and has no login. |
| `project_name`, `environment` | `sitepulse`, `production` | Name prefix and tags. |
| `vpc_cidr` | `10.20.0.0/16` | VPC range, between /16 and /20. Pick one that does not overlap networks you will connect later. |
| `instance_type` | `t3.small` | Must be x86_64 because CI publishes x86_64 images. Graviton types (`t4g`) are rejected at plan time. |
| `root_volume_size_gb` | `20` | Encrypted gp3 root volume. Holds the OS and Docker images. |
| `database_url_parameter_name` | `/sitepulse/production/database-url` | The only SSM parameter the instance may read. Must match `DATABASE_URL_PARAMETER` in `scripts/lib/sitepulse-secret.sh`. |
| `db_instance_class` | `db.t4g.micro` | RDS size. |
| `db_engine_version` | `18` | PostgreSQL major version. RDS picks the current minor release and applies minor upgrades automatically. |
| `db_name`, `db_username` | `sitepulse`, `sitepulse` | Initial database and master user. Only the **username** is set here. |
| `db_allocated_storage_gb` | `20` | gp3 storage. |
| `db_backup_retention_days` | `7` | Automated backups. `0` disables backups and point-in-time recovery. |
| `db_deletion_protection` | `true` | Blocks deletion. Set to `false` and apply before `terraform destroy`. |
| `db_skip_final_snapshot` | `false` | Keeps a final snapshot (`<name>-postgres-final`) when the database is deleted. |
| `tags` | `{}` | Extra tags on everything. |

Find your public address: `curl https://checkip.amazonaws.com`, then use
`["<that-address>/32"]`.

## How the instance reaches ECR and SSM without SSH or a NAT Gateway

- The instance lives in a **public subnet** and has a **public IPv4 address**.
  Its default route goes to the Internet Gateway, so it can reach the public
  AWS endpoints for ECR (image pulls), SSM and Secrets Manager directly over
  HTTPS (port 443). A NAT Gateway is only needed for instances **without** a
  public IP, which is why none is created. A NAT Gateway would add roughly
  one instance's worth of cost every month.
- **Nothing can start a connection to the instance except on port 8080** from
  `allowed_app_cidrs`. Security groups are stateful, so replies to the
  instance's own outbound requests are allowed automatically.
- **Session Manager replaces SSH.** The SSM agent on Amazon Linux 2023 opens an
  outbound HTTPS connection to SSM. The instance role's
  `AmazonSSMManagedInstanceCore` policy lets it register. You then connect from
  your machine with `aws ssm start-session --target <ec2_instance_id>` or the
  console. There is no key pair and no port 22.
- **Image pulls** work through `AmazonEC2ContainerRegistryReadOnly`. The deploy
  script logs in with `aws ecr get-login-password`, using the instance role.
- **The instance role is only for the host.** The metadata service requires
  IMDSv2 with a hop limit of 1, so containers cannot read the role credentials.
- **Outbound is limited** to TCP 443 (AWS APIs and HTTPS monitored sites), TCP
  80 (HTTP monitored sites) and TCP 5432 to the database. DNS, the metadata
  service and time sync use VPC and link-local addresses that security groups
  do not filter. **Limitation:** the worker cannot scan sites on other ports,
  for example `https://example.com:8443`. Add an egress rule in
  `security-groups.tf` if you need that.
- The database subnets have a route table with no routes beyond the VPC, and
  the database has no public address, so it cannot be reached from the
  internet at all.

## Create the database URL parameter (manual step)

The deployment scripts read one SSM SecureString, `/sitepulse/production/database-url`,
whose value is a complete database URL. Terraform grants the instance read
access to that name but **does not create the parameter**, because creating it
from Terraform would put the password in the state file.

Do this once, after `terraform apply`, from a shell that has AWS credentials
that can read the database secret and write the parameter. **AWS CloudShell**
is a convenient place: it is a Linux shell with the AWS CLI and `jq` already
installed, and nothing is stored on your laptop. Use the same region as the
stack.

```bash
export AWS_REGION=<your-region>

# Non-secret values. Copy them from `terraform output` on your machine.
SECRET_ARN="<rds_master_user_secret_arn>"
ENDPOINT_HOST="<rds_address>"
DB_PORT="<rds_port>"                 # normally 5432
DB_NAME="<database_name>"            # normally sitepulse
PARAMETER_NAME="/sitepulse/production/database-url"

# Build the URL. The password flows only through pipes and shell variables: it
# is never written to a file and never appears in a command line. `@uri`
# percent-encodes characters such as @ / : ? # that RDS may put in a password.
DB_URL="$(
  aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" --query SecretString --output text |
  jq -r --arg host "$ENDPOINT_HOST" --arg port "$DB_PORT" --arg db "$DB_NAME" \
    '"postgresql://\(.username | @uri):\(.password | @uri)@\($host):\($port)/\($db)?sslmode=require&uselibpqcompat=true"'
)"
export DB_URL

# Store it as a SecureString. The request body is read from stdin and the value
# comes from the environment, so it is not in the process arguments either.
jq -n --arg name "$PARAMETER_NAME" \
  '{Name: $name, Type: "SecureString", Value: env.DB_URL, Overwrite: true}' |
  aws ssm put-parameter --cli-input-json file:///dev/stdin

unset DB_URL
```

Check it exists without printing it:

```bash
aws ssm get-parameter --name "$PARAMETER_NAME" --query 'Parameter.[Type,Version]' --output text
# SecureString   1
```

Notes:

- Run it from a trusted shell. Do not paste the password anywhere, commit it,
  or add `--with-decryption` to a command whose output is logged.
- The parameter uses the default AWS managed key (`alias/aws/ssm`). The
  instance role has no `kms:Decrypt`; that is only needed for a customer
  managed key.
- **TLS options in the URL.** RDS PostgreSQL 15 and newer requires TLS, so the
  URL must request it. The Node `pg` driver in this repository (8.x) treats
  plain `sslmode=require` as full certificate verification, and Node does not
  trust the RDS certificate authority by default, so that would fail to
  connect. `uselibpqcompat=true` gives standard `require` behaviour: the
  connection is encrypted, but the server certificate is not verified. For
  production, the better follow-up is to ship the RDS CA bundle in the images
  and use `sslmode=verify-full&sslrootcert=...`. That is an application change
  and is not part of this milestone.
- **The managed password rotates.** RDS-managed master passwords are rotated by
  Secrets Manager every seven days by default. A URL that embeds that password
  stops working after the next rotation until you re-run this step **and**
  redeploy (running containers read the file once at startup). Options: change
  or stop the rotation schedule for the managed secret in Secrets Manager, or
  (recommended) use the master user once to create a dedicated application
  user with its own password and put that user in the URL. This milestone keeps
  the contract you asked for, the URL built from the RDS-managed credentials,
  and leaves that choice to you.
- Reaching the database to create such a user needs a path into the private
  subnets, for example a Session Manager port-forwarding session through the
  EC2 instance. That is not set up here.

## Tests

`terraform test` runs `tests/infrastructure.tftest.hcl` against a **mocked** AWS
provider. It needs no credentials and calls no AWS API. It checks that:

- the public subnet assigns public IPs, the two private subnets do not and are
  in different AZs, and the public route table has only the default route;
- the instance has a public IP, IMDSv2 required, an encrypted root volume, and
  the only inbound rules are TCP 8080 (never 22), one per allowed CIDR, none
  when the list is empty;
- the database is private, single-AZ, encrypted, uses an RDS-managed password
  and has no password set in Terraform;
- the custom IAM policy allows only `ssm:GetParameter` on exactly the one
  parameter, and only the SSM and ECR read-only managed policies are attached;
- an ARM instance type, a placeholder region, a bad VPC CIDR and a bad allowed
  CIDR are all rejected.

`aws_route_table.private` having no routes and the absence of a key pair, NAT
Gateway or Elastic IP cannot be asserted at plan time (those values are unknown
until apply), so they are verified by reading the code.

## What it costs

Rough on-demand monthly figures, shown in US dollars using us-east-1 list
prices as a reference. Prices differ by region and change over time: check the
[AWS Pricing Calculator](https://calculator.aws/) for your region before you
apply. Free-tier credits may reduce the first months, but do not rely on them.

| Resource | Charged | Approx. per month |
|---|---|---|
| EC2 `t3.small` (while running) | Per hour | about 15 |
| Public IPv4 address on the instance | Per hour, since 2024 | about 3.65 |
| EC2 root volume, 20 GiB gp3 | Per GiB-month | about 1.60 |
| RDS `db.t4g.micro`, Single-AZ (while running) | Per hour | about 12 |
| RDS storage, 20 GiB gp3 | Per GiB-month | about 2.30 |
| RDS automated backups | Free up to the size of the database, then per GiB-month | about 0 |
| RDS-managed secret in Secrets Manager | Per secret, plus API calls | about 0.40 |
| Data transfer out to the internet | Per GB after the free allowance | usage-based |
| **Typical total** | | **about 35 to 40** |

Things that cost nothing here or are deliberately absent:

- No NAT Gateway (would be roughly 32 per month plus data processing), no load
  balancer, no VPC endpoints, no Elastic IP, no Route 53 zone.
- SSM Session Manager, standard SSM parameters, the AWS managed KMS keys used
  for EBS, RDS and SSM, the VPC, subnets, route tables, security groups and IAM
  are free. IAM roles are free; the managed KMS keys do not have a monthly fee.
- The existing ECR repositories are billed separately for image storage.

To stop most charges without destroying: stop the instance (EBS, RDS and the
secret continue to be billed; the public IP is released and changes on the next
start) and stop the database (RDS restarts it automatically after seven days).

## Public IP and availability

The instance uses an ordinary public IP, not an Elastic IP. The address stays
the same across reboots but changes if the instance is stopped and started.
That is acceptable for this learning setup; an Elastic IP or the load balancer
planned for a later milestone removes the problem. There is one instance in one
AZ and a Single-AZ database: this is not a high-availability design.

## State

State is local by default and is not committed. It contains resource IDs, the
Secrets Manager secret ARN and other infrastructure details, but **no database
password**: the password is generated and held by RDS and Secrets Manager and is
never passed through Terraform. Treat the state file as sensitive anyway, and
back it up. Moving state to an S3 bucket with versioning and encryption is the
recommended next step before more than one person or pipeline uses this stack.

## Tearing down

```bash
# 1. In terraform.tfvars set:  db_deletion_protection = false
terraform apply          # applies only that change
terraform destroy
```

The database is deleted with a final snapshot (`<name>-postgres-final`) unless
you set `db_skip_final_snapshot = true`. The snapshot and the manually created
SSM parameter keep existing (and the snapshot keeps costing money) until you
delete them.
