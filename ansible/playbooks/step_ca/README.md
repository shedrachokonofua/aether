# step-ca

This playbook deploys [step-ca](https://smallstep.com/docs/step-ca), a private Certificate Authority. step-ca runs as an unprivileged LXC on Oracle and provides:

- SSH certificates (host and user)
- X.509 certificates for mTLS
- Keycloak OIDC integration for user authentication

## Usage

```bash
task provision:step-ca
```

## Sub-Playbooks

### Provision LXC

Creates the Fedora LXC container on Proxmox.

```bash
task ansible:playbook -- step_ca/provision_lxc.yml
```

### Bootstrap LXC

Configures SSH access and Python for Ansible.

```bash
task ansible:playbook -- step_ca/bootstrap_lxc.yml
```

### Deploy step-ca

Installs step-ca, initializes the PKI, and configures provisioners.

```bash
task ansible:playbook -- step_ca/deploy_step_ca.yml
```

## Provisioners

| Name                | Type   | Purpose                              |
| ------------------- | ------ | ------------------------------------ |
| `machine-bootstrap` | JWK    | VM/container enrollment              |
| `keycloak`          | OIDC   | User auth → SSH/X.509 certs          |
| `gitlab-ci`         | OIDC   | GitLab CI JWT → certs (no secrets)   |
| `sshpop`            | SSHPOP | SSH cert renewal                     |

### GitLab CI Integration

The `gitlab-ci` provisioner enables CI runners to obtain certificates using GitLab's native OIDC JWTs (`CI_JOB_JWT_V2`). No static secrets required.

**Usage in `.gitlab-ci.yml`:**

```yaml
deploy:
  id_tokens:
    STEP_TOKEN:
      aud: https://gitlab.home.shdr.ch
  script:
    # `step ca certificate --token "$STEP_TOKEN"` does not work: the CLI reads
    # the GitLab token's `sha` claim (the commit id) as a CA root fingerprint.
    # Send a CSR and the token to the sign API instead.
    - step certificate create "ci" csr.pem cert.key --csr --no-password --insecure
    - jq -n --rawfile csr csr.pem --arg ott "$STEP_TOKEN" '{csr: $csr, ott: $ott}' > req.json
    - curl -sS --fail-with-body --cacert root_ca.crt -H 'Content-Type: application/json' --data-binary @req.json https://ca.shdr.ch/1.0/sign | jq -r .crt > cert.crt
```

The certificate's CN is the token's `sub` claim whatever the CSR asks for, for example
`project_path:so/aether/aether:ref_type:branch:ref:main`. Working example:
`scripts/ci-offsite-bundle.sh` (verified 2026-12-03), which uses the certificate with IAM Roles
Anywhere.

**SSH certificates** use principals based on project path:
- `gitlab-ci/{project_path}` — e.g., `gitlab-ci/infra/deploy`
- `gitlab-ci/{project_path}/{ref}` — e.g., `gitlab-ci/infra/deploy/main`
- `gitlab-ci/{project_path}/env/{environment}` — e.g., `gitlab-ci/infra/deploy/env/production`

## Required Secrets

```yaml
step_ca:
  lxc_password: "<lxc-root-password>"
  password: "<ca-key-password>"
  provisioner_password: "<jwk-provisioner-password>"
```
