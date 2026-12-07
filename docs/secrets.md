# Secrets

Encryption hierarchy for secrets at rest. The SOPS files in git have two recipients: OpenBao Transit as primary and AWS KMS as fallback. An Age-encrypted copy kept offline, outside git, is the last resort.

## Architecture

```mermaid
flowchart TB
    subgraph Encryption["Encryption Tiers"]
        direction TB
        Transit["<b>OpenBao Transit</b><br/><i>Primary · Server-side encryption</i><br/><i>Key never leaves OpenBao</i>"]
        KMS["<b>AWS KMS</b><br/><i>Fallback · Cloud-managed</i><br/><i>Requires AWS credentials</i>"]
        Age["<b>Age (offline copy)</b><br/><i>Emergency · Air-gapped · Not in git</i><br/><i>Works when everything is down</i>"]
    end

    SOPS[SOPS] --> Transit
    Transit -.->|fallback| KMS
    KMS -.->|both gone| Age

    style Transit fill:#d4f0e7,stroke:#6ac4a0
    style KMS fill:#d4e5f7,stroke:#6a9fd4
    style Age fill:#f0e4d4,stroke:#c4a06a
```

| Tier | Provider        | When Used                    | Key Location |
| ---- | --------------- | ---------------------------- | ------------ |
| 1    | OpenBao Transit | Normal operations            | Server-side  |
| 2    | AWS KMS         | OpenBao unavailable          | AWS managed  |
| 3    | Age (offline copy, not a SOPS recipient) | Disaster recovery | Air-gapped   |

**Either of the first two can decrypt the files in git.** SOPS tries in order and uses the first available.

The Age recipient was removed from the SOPS files on 2026-12-03 and each file got a new data key
(`sops rotate --rm-age`). Transit and KMS wrap the data key with AES-256 inside the service; the
Age recipient was an X25519 wrap stored in every copy of the file, and this repo's history is
public. Commits before that date still carry the Age-wrapped data key for the values they held.

## OpenBao

Secrets management platform running as an LXC on Oracle.

| Setting     | Value                                              |
| ----------- | -------------------------------------------------- |
| URL         | https://bao.home.shdr.ch                           |
| Storage     | Integrated Raft                                    |
| TLS         | step-ca certificate with auto-renewal              |
| Auto-unseal | AWS KMS via IAM Roles Anywhere (certificate-based) |
| Audit log   | File device to standard output: `journalctl -u openbao` on the host |

Every request and response is recorded, with token and secret values HMAC-hashed. The device is
declared in `ansible/playbooks/openbao/templates/openbao.hcl.j2`; OpenBao refuses audit devices
created through the API. Deploy a config change with
`ansible-playbook ansible/playbooks/openbao/deploy_openbao.yml --tags config`, which reloads
OpenBao (SIGHUP) instead of restarting it.

There is no standing root token: the initial one was revoked on 2026-12-03. Day-to-day
administration uses the `admin` policy from a Keycloak login (`task login`). A root token is
minted only when needed, with `bao operator generate-root` and three recovery keys.

The LXC has 1 GiB RAM (`config/vm.yml`). Its monitoring collector is bounded
separately: `GOMEMLIMIT=256MiB`, memory-limiter hard limit 320 MiB with a
64 MiB spike allowance, and systemd `MemoryMax=384M`. These inventory overrides
apply only to OpenBao, leaving memory for the secrets service. A collector
restart or telemetry backpressure is preferable to starving OpenBao.

Redeploy inside the Nix dev shell with
`ANSIBLE_CONFIG=./ansible/ansible.cfg ansible-playbook ansible/playbooks/openbao/site.yml --tags monitoring-agent --limit openbao`.
This preserves the common secret loaders and certificate-exporter scrapes.
After deployment, validate the collector config and inspect its memory,
restart count, and OpenBao `/v1/sys/health`; a healthy collector alone does not
prove the secrets service is responsive.

### Secrets Engines

| Engine  | Path      | Purpose                        |
| ------- | --------- | ------------------------------ |
| Transit | `aether/` | SOPS encryption (AES256-GCM96) |

### Policies

| Policy  | Access                  | Assigned To             |
| ------- | ----------------------- | ----------------------- |
| `sops`  | Transit encrypt/decrypt | All authenticated users |
| `admin` | Full access             | Keycloak `admin` role   |

## SOPS Configuration

Defined in `.sops.yaml`:

| Pattern               | Description        |
| --------------------- | ------------------ |
| `secrets/*.yml`       | Main secrets       |
| `ansible/*vault*.yml` | Ansible vaults     |
| `*.enc.*`             | Any encrypted file |

## Cloudflare API tokens

Every Cloudflare API token except one is created by OpenTofu, through the
`cloudflare.token_admin` provider alias. That alias uses `cloudflare.admin_key`
from the secrets file, a token that can only create and manage tokens.

| Token                 | Defined in                        | Can do                                                        | Used by                                   |
| --------------------- | --------------------------------- | ------------------------------------------------------------- | ----------------------------------------- |
| `aether-tofu-admin`   | Cloudflare dashboard (by hand)    | Create and manage API tokens                                  | The `cloudflare.token_admin` alias        |
| `aether-tofu`         | `tofu/cloudflare_tofu_token.tf`   | Zones, DNS, zone settings, WAF, certificates, cache, tunnels  | OpenTofu's Cloudflare providers           |
| `aether-caddy-home`   | `tofu/cloudflare_caddy_tokens.tf` | Read `shdr.ch` and `attain.ing`, edit their DNS records       | Caddy on the home gateway (DNS-01)        |
| `aether-caddy-public` | `tofu/cloudflare_caddy_tokens.tf` | Read `shdr.ch` and `attain.ing`, edit their DNS records       | Caddy on the public gateway (DNS-01)      |
| `aether-cloud-audit`  | `tofu/cloudflare_cloud_audit.tf`  | Read the audit log and account settings of one account        | vigil, which reads it from OpenBao        |

The value of `aether-tofu` is copied into the secrets file as
`cloudflare.dns_api_key`, and the providers read it from there. The
`osemu-ehis-farms` repo keeps its own copy of that value in its secrets file.

To replace a token, run `tofu apply -replace=<address>` and then redeploy its
consumer; each file's header lists the steps. The home gateway's Caddy takes a
new token without a restart: `ansible-playbook
ansible/playbooks/home_gateway_stack/caddy/reload.yml`.

## GitLab access tokens

Tokens that workloads use against `gitlab.home.shdr.ch`, and where each value
lives. All were replaced on 2026-12-04.

| Token (owner)                              | Value lives in                                              | Consumer picks it up                                      |
| ------------------------------------------ | ----------------------------------------------------------- | --------------------------------------------------------- |
| `daimyo-broker` (user, admin)              | OpenBao `kv/daimyo/gitlab-admin`                            | Daimyo reads OpenBao itself, no restart                   |
| `cicada-lander` (user)                     | OpenBao `kv/cicada/gitlab`, copied by `cicada.tf`           | Read once at start: apply, then restart `cicada`          |
| `sourcegull-reader` ×2 (group tokens)      | OpenBao `kv/sourcegull/gitlab`, `kv/sourcegull/seven30-gitlab`, copied by `sourcegull.tf` | Apply, then restart both `sourcegull` deployments |
| `topaz-collector` (user)                   | `gitlab.topaz_collector_token`                              | Next run of the CronJob after an apply                    |
| `orion-feed-read` (user)                   | `gitlab.orion_feed_token`                                   | Apply restarts `orion`                                    |
| `inquest` (project token)                  | `inquest.gitlab_token`                                      | Apply, then restart `kestra-standalone`                   |
| `pop-api-registry` (project token)         | `gitlab.pop_functions_registry_user` and `_token`           | Apply writes OpenBao; External Secrets syncs in 15 min    |
| `aether-toolbox-glab` (your user, 90 days) | `~/.config/glab-cli/config.yml` on the Mac mini             | Also copied into two other projects' local config there   |
| Runner `k8s-runner`                        | `gitlab.runner_k8s_token`                                   | See [gitlab-k8s-runner.md](gitlab-k8s-runner.md)          |
| `k8s-registry-pull` (your user, `read_registry` only, expires 2027-11-30) | `gitlab.registry_pull_user` and `gitlab.registry_pull_token` | Apply the pull secrets; nodes use it at the next pull |

To replace a token owned by a user, create the new one first
(`POST /api/v4/users/<id>/personal_access_tokens`, as an administrator), store
it, wait until the consumer uses it, then revoke the old one. A project or
group token is rotated in place (`POST /api/v4/personal_access_tokens/<id>/rotate`
with `expires_at`; without it the new token lasts a week): the old value stops
at once, so apply and restart the consumer straight away. Rotating in place
keeps the bot user; creating a second project token makes a new bot user with
a new name.

## WireGuard site keys

The site fabric has four key pairs and five pre-shared keys, all under
`wireguard` in `secrets/secrets.yml`:

| Key | Used by |
| --- | --- |
| `vyos_private_key` / `vyos_public_key` | home router, interfaces `wg10` (link), `wg11` (vigilant) and `wg12` (rama) |
| `aws_private_key` / `aws_public_key` | `link`, the hub |
| `gcp_private_key` / `gcp_public_key` | `vigilant`, interfaces `wg-site` and `wg-home` |
| `oci_private_key` / `oci_public_key` | `rama`, interfaces `wg-site` and `wg-home` |
| `psk_vyos_aws`, `psk_gcp_aws`, `psk_oci_aws` | the tunnels with link, one per tunnel, set on both ends |
| `psk_vyos_gcp`, `psk_vyos_oci` | the router's direct tunnels to vigilant and rama, set on both ends |

The key pairs and the three link pre-shared keys were replaced on 2026-12-04;
before that the tunnels had no pre-shared key. `psk_vyos_gcp` and
`psk_vyos_oci` were created with the direct tunnels on 2026-12-07.

Replacing them:

1. Write new values with `wg genkey`, `wg pubkey` and `wg genpsk`. Each public
   key must be derived from the private key stored next to it.
2. Dry-run the four plays of `task configure:site-fabric` with `--check`. Only
   the WireGuard configuration may show as changed.
3. Run the four plays at the same time, not one after the other. Every tunnel
   is down from the moment the first end changes until its other end has
   changed, and public traffic reaches the house through the `link` to router
   tunnel. On 2026-12-04 the four plays took 22 seconds. vigilant's and
   rama's direct tunnels (`wg-home`) have no endpoint for home, so after
   their change they carry traffic only once the router next handshakes
   (up to about two minutes).
4. Check on each host that the handshake is recent and that a pre-shared key
   is set, then run `task publish:router-declared` so the drift comparison
   knows the new declared configuration.

The router's hourly configuration snapshot
(`ansible/playbooks/home_router/files/config-snapshot-emit.py`) and
`scripts/router-drift.py` hide the `private-key` and `preshared-key` lines. A
new kind of secret line in the router configuration needs the same entry in
both, and in the test next to the script, before it is applied.

## Recovery

The Age key is the last-resort key for disaster recovery. It opens the offline break-glass copy,
not the files in git:

```
Age Key → decrypts → offline break-glass copy → Everything (OpenBao itself unseals only through AWS KMS; its recovery keys authorise rekey and generate-root, not unseal)
```

`task secrets:breakglass` writes that copy: each SOPS file decrypted in a pipe and re-encrypted to
the recipient in `config/public-age-keys.txt`, into `~/.aether-toolbox/breakglass/` (or the
directory passed after `--`). Move it to offline storage next to the Age key and re-run it after
secrets change. Never commit or upload it.

**Keep the Age key and the break-glass copy backed up offline** (printed, USB in safe).

| Scenario                        | Solution                             |
| ------------------------------- | ------------------------------------ |
| OpenBao up, authenticated       | Normal workflow (`task login`)       |
| OpenBao up, need recovery root  | Approved `bao operator generate-root` workflow with recovery keys |
| OpenBao sealed, AWS available   | Auto-unseal on restart               |
| OpenBao sealed, AWS unavailable | Stays sealed until AWS KMS answers again. Recovery keys cannot unseal an `awskms` seal (they only authorise rekey and generate-root); read secrets from SOPS (KMS) or the offline age copy meanwhile |
| OpenBao down, AWS available     | SOPS falls back to KMS               |
| Home site gone, AWS available   | `git clone` the S3 bundle ([Backups](backups.md)), SOPS decrypts with KMS |
| Everything down                 | `age -d -i <age key> <file>.age` on the offline break-glass copy |

## Public mirror

This repo lives in three places, and only one of them is public:

| Copy | Where | Holds |
| ---- | ----- | ----- |
| Canonical, private | GitLab `so/aether/aether` (`origin`) | Full history, the SOPS files, audit findings |
| Disaster recovery | `s3://aether-home-offsite-backup/git-bundles/aether.bundle` | Full history as a git bundle ([Backups](backups.md)) |
| Public | GitHub `shedrachokonofua/aether` | Sanitized snapshots only |

The public repo never receives private commits. Its `main` is a chain of snapshot commits, each
one the tree of the private `main` with the paths in `.public-export-exclude` removed (`secrets/`,
`.sops.yaml`, `docs/todos.md`, worklogs, static SSH keys, and so on).

A snapshot's message is the subject lines of the private commits it adds, so the public history
stays readable: one commit gives its subject, several give the newest subject plus a list. Commit
bodies are never published, a commit that touches only excluded paths is not listed, and a subject
that matches `.public-export-deny` or gitleaks is left out. The `Source-Commit` trailer marks
where the next snapshot's list starts. A subject is public as soon as it is pushed to `main`, so
push a security fix after it is live.

- Every push to `main` on GitLab runs the `public-mirror` job in `.gitlab-ci.yml`, which runs
  `scripts/public-publish.sh`.
- The publish is refused if the snapshot matches any pattern in `.public-export-deny` (SOPS
  ciphertext, private keys, the AWS account id) or if gitleaks finds anything.
- The job pushes with a write deploy key on the GitHub repo. The private half exists only as the
  protected GitLab CI file variable `PUBLIC_MIRROR_SSH_KEY`.
- `task public:export` is the dry run; `task public:publish` does by hand what the job does.
- Do not push anything else to GitHub, and do not turn on GitLab's built-in push mirror: it copies
  every commit as-is, private files and messages included.
- Do not edit files on GitHub either. The publisher only builds on commits it made, so a commit
  made there (for example in the web editor) fails the job until it is dealt with. To recover
  without rewriting the public history, bring the change into this repo and add the commit's full
  hash to `scripts/public-adopted-commits`. The next snapshot sets the public tree to the private
  one, so a change that was not brought over is undone.

The public history was replaced with the first snapshot on 2026-12-03. Clones made before that
date still hold the earlier history, including the SOPS files with their Age-wrapped data keys.

### Expired step-ca machine certificates

Machine certificates are valid for 24 hours and renewed in place by
`step ca renew`. step-ca refuses to renew a certificate that has already
expired, so a step-ca outage longer than that leaves every renewal unit failing
until the certificate is reissued (2026-11-14: OpenBao, backup-stack, bastion,
ids-stack, monitoring-stack, and all five Proxmox journal gateways).

For OpenBao the same certificate signs the IAM Roles Anywhere request for KMS.
With it expired the running server logs `seal backend may be unreachable` and
cannot auto-unseal after a restart, so reissue before anything restarts it.

Each command reissues only a missing or expired certificate, except
backup-stack, which always reissues:

```bash
# OpenBao; checks IAM Roles Anywhere before restarting the server
ansible-playbook ansible/playbooks/openbao/deploy_openbao.yml --tags cert
# backup-stack; restarts Backrest
ansible-playbook ansible/playbooks/backup_stack/configure_offsite_backups/site.yml --tags cert
# Proxmox journal gateways
ansible-playbook ansible/playbooks/setup_journal_gateways.yml
# monitoring-stack vault-agent client certificate
task configure:journal-forwarder
```

NixOS hosts use the per-host targets in [NixOS](nixos.md#machine-certificates).
`step certificate needs-renewal <cert> --expires-in 0s` exits 0 for an expired
certificate and 1 for a valid one.
