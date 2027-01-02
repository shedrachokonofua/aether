# Backup Stack

This playbook will configure the backup stack virtual machine. The backup stack is a Debian LXC that hosts the following services:

- Proxmox Backup Server
- Restic + Backrest (offsite S3 backups)

The current site configures PBS, Proxmox backup jobs, Backrest/Restic offsite
backup, and scheduled Talos etcd snapshots. Sanoid remains planned in the
backup strategy and is not deployed by this site.

See the [backup overview](../../../docs/backups.md) for the current architecture.

## Usage

```bash
task configure:backup
```

## Sub-Playbooks

### Configure Proxmox Backup Server

Installs Proxmox Backup Server and creates vm backup datastore

```bash
task ansible:playbook -- backup_stack/configure_pbs.yml
```

### Configure proxmox cluster backups

Adds proxmox backup server as a storage target to the proxmox cluster and creates a backup job schedule.

```bash
task ansible:playbook -- backup_stack/configure_proxmox_backups.yml
```

### Configure offsite backups

Configures Restic and Backrest for offsite backups to S3. Uses IAM Roles Anywhere with step-ca certificates for authentication (no static credentials).

**Components:**

- **Restic** - Deduplicating backup program
- **Backrest** - Web UI and scheduler for Restic (runs on port 9898)
- **aws_signing_helper** - Fetches temporary AWS credentials via IAM Roles Anywhere

**Prerequisites:**

- step-ca certificate for `backup-stack.home.shdr.ch` in `/etc/step-ca/certs/`
- AWS Trust Anchor deployed (`aether-step-ca-trust` CloudFormation stack)
- Terraform applied with IAM role and Roles Anywhere profile

```bash
task ansible:playbook -- backup_stack/configure_offsite_backups/site.yml
```

**Web UI:** `https://backrest.home.shdr.ch`

#### Backrest operation metrics

The restic metrics exporter (`127.0.0.1:19100`) also reports the Backrest
operation queue. The existing `aether-restic` scrape collects it. Use it to see
if Backrest is idle without opening the web UI.

To deploy only the exporter, run this command from the repository root:

```bash
nix develop --command task ansible:playbook -- backup_stack/configure_offsite_backups/site.yml --tags backrest-operation-metrics
```

The command writes the exporter script and restarts
`aether-restic-metrics-exporter.service` if the script changed. It does not
change Backrest, the timers or the credentials on the host. The exporter service
must already exist. Install a new host with the full playbook. Do not use
`--start-at-task`.

All names start with `aether_backrest_operations_`.

| Name | Meaning |
| --- | --- |
| `read_success` | `1` for a complete observation, otherwise `0` |
| `observed_timestamp_seconds` | UTC time of the API observation |
| `covered` | Operations in the complete response |
| `pending` | Operations with `STATUS_PENDING` |
| `due_pending` | Pending operations with a start at or before the observation |
| `in_progress` | Operations with `STATUS_INPROGRESS` |
| `next_pending_timestamp_seconds` | Earliest future pending start, or `0` if there is none |
| `response_bytes` | Size of the API response |
| `read_duration_seconds` | Time to read and count the response |

The exporter reads Backrest at most once per 60 seconds. A scrape inside that
time gets the same observation, with the same observation time. One read has a
limit of 5 seconds and 16 MiB. Backrest is idle only when `read_success` is `1`,
the observation is recent, and both `due_pending` and `in_progress` are `0`.

When a read fails, the exporter reports only `read_success 0`. The file metrics
stay available. The journal of the exporter service gives the reason, for
example `saturated_result` (10001 operations or more). Do not increase the
limits only to get a successful observation.
