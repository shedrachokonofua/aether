# AWS

## Budget

Monthly budget of $15 USD with notifications at 50%, 80%, and 100% of actual costs, plus 100% of forecasted costs.

## Security

Access Analyzers monitor for:

- Unused IAM roles and users with a 90-day unused access threshold
- External access to account resources

## State Management

### OpenTofu Backend

CloudFormation stack providing remote state storage:

- **S3 bucket** - State files with KMS encryption, versioning, delete protection
- **DynamoDB table** - State locking (pay-per-request)
- **KMS key** - Encryption for S3 and DynamoDB
- **Access logs bucket** - S3 access logs archived to Glacier

## Identity

### IAM Roles Anywhere

Trust anchor for step-ca certificates, enabling certificate-based AWS authentication without static credentials.

| Profile             | Role                | Trusted CN       | Permissions         |
| ------------------- | ------------------- | ---------------- | ------------------- |
| openbao-auto-unseal | openbao-auto-unseal | bao.home.shdr.ch | KMS Encrypt/Decrypt |
| offsite-backup      | offsite-backup      | backup-stack.home.shdr.ch | Scoped access to the offsite S3 bucket |

### KMS Keys

| Key                 | Purpose                            | Rotation |
| ------------------- | ---------------------------------- | -------- |
| opentofu-backend    | State file and DynamoDB encryption | Disabled |
| openbao-auto-unseal | OpenBao seal/unseal operations     | Enabled  |

## Compute

### Public Gateway

Lightsail instance in us-east-1b running Amazon Linux 2023 on nano bundle, serving as a public entry point to expose internal home network applications. Acts as a DMZ, bridging the public internet with the home network over routed WireGuard via the Caddy reverse proxy.

- Static IP address
- Only HTTPS (TCP 443) and WireGuard (UDP 51820) are open to the internet. SSH is closed since 2026-12-07: manage it over WireGuard (`ssh ec2-user@10.1.0.10` from the Personal VLAN; Ansible uses that address). Break-glass: open 22 for your /32 in the Lightsail firewall (command in `tofu/aws/public-gateway.tf`); the next tofu apply closes it again.
- Dedicated key pair for access
- CrowdSec IDS/IPS (see Networking)
- Home WAN CrowdSec allowlist reconciled by Kestra over a forced-command WireGuard SSH path

## Storage

### Offsite Backup

S3 bucket for offsite backups of home storage layer and virtual machines with:

- Server-side encryption (AES256)
- Versioning enabled so deletes retain recoverable noncurrent objects
- Restic data packs under `restic/data/` and `restic-v2/data/` transition to
  S3 Glacier Deep Archive after one day; repository metadata remains immediately readable
- IAM Roles Anywhere authentication using the step-ca certificate for
  `backup-stack.home.shdr.ch`, with fresh temporary credentials minted for each
  Restic process
- Public access blocked

## Email

### SES (Simple Email Service)

Domain identity for `shdr.ch` providing outbound email capability for the home network. Postfix on the notifications stack acts as an SMTP relay, allowing any internal service to send emails through SES.

- Domain identity with DKIM authentication
- Dedicated SMTP user with send-only permissions
- DNS records managed in Cloudflare (DKIM CNAMEs, verification TXT)

## Audit collection (vigil)

CloudTrail is collected by **vigil** (`cloud-audit` namespace, sibling repo
`~/projects/vigil`): `aws.cloudtrail` tails `LookupEvents` every 5 min into
ClickHouse `otel.otel_logs`, and daily snapshot gauges
(`vigil_aws_access_analyzer_findings`, `vigil_aws_ses_*`) land in `otel.otel_metrics_gauge`.
Auth is keyless: pod SA token → Keycloak federated-jwt (`aud=cloud-audit`) →
`AssumeRoleWithWebIdentity` on `aether-cloud-audit` (read-only inline policy,
tofu/aws/cloud-audit.tf). Alert rules are in
`tofu/k8s-platform/grafana_assets/alerting/rules/cloud-audit.yml` (warning-first,
soak-then-promote); the emitted-data contract is vigil `docs/schema.md`. The
five AWS audit log rules read `aether.vigil_audit_arrivals` (Goose migration
053) and count each `(Provider, Collector, EventId)` event from the last 24
hours when its first arrival is in the last 20 minutes. Events older than 24
hours do not alert and need a manual search in `otel.otel_logs`. The separate
Vigil collector limitation (intent 199) stays. Do not deploy these rules
before the arrival view is live, because a rule that reads a missing table
goes to Error.
