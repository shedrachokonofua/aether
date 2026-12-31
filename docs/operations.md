# Operations

Day-to-day operator runbook for Aether. Code is the source of truth; read
[`AGENTS.md`](../AGENTS.md) before applying changes for remote state-lock rules,
live-patching approval gates, and shared-repository guardrails.

## Prerequisites & Dev Shell

[Nix](https://nixos.org/) is the sole host prerequisite. [`flake.nix`](../flake.nix)
pins OpenTofu, Ansible, SOPS, OpenBao, cloud CLIs, `kubectl`, `talosctl`,
Cilium, Istio, Helm, Babashka, `gitleaks`, and `go-task`.

The toolchain comes from NixOS 26.11 (the `nixpkgs` input, locked to the same
revision as the guests' `nixos` input), except OpenTofu, `kubectl`,
`talosctl`, Cilium, Istio and the AWS CLI, which come from the
`nixpkgsUnstable` pin so they can keep up with the live systems. Ansible's
collections are the ones bundled with nixpkgs' `ansible` package, so they move
with it. CI's tools (`scripts/ci-nix-run.sh`) come from the `nixpkgs`
revision too.

```bash
nix develop        # enter the pinned toolchain (direnv loads this automatically)
task --list-all    # discover all supported compound workflows
```

For non-interactive commands, invoke tools through `nix develop --command ...`
(using non-login `bash -c` rather than `bash -lc` on macOS so `path_helper`
does not shadow Nix tools with Homebrew binaries).

## Unified Login & Credentials

A single `task login` runs one Keycloak OIDC device-auth flow and mints
short-lived credentials for AWS STS, Google WIF, Oracle Cloud UPST, OpenBao,
Ceph RGW, and an SSH user certificate:

```bash
task login:status     # verify cached short-lived credentials
task login            # authenticate and refresh expired sessions
task login:oci-renew  # silently re-mint the ~1h OCI UPST from cached Keycloak session
```

`task login` loads the SSH user certificate into an agent at
`~/.aether-toolbox/ssh/agent.sock`. Non-interactive shells must export it before
invoking `ssh` or `git push`:

```bash
export SSH_AUTH_SOCK="$HOME/.aether-toolbox/ssh/agent.sock"
```

Interactive dev shells alias `oci` to `scripts/aether-oci` (which auto-renews
the UPST before calling OCI). In non-interactive shells, invoke
`./scripts/aether-oci <args>` directly or run `task login:oci-renew` first.

## Kubernetes Context

Always verify the exact cluster context before running `kubectl`, `helm`, or
`talosctl`:

```bash
kubectl config current-context    # expect: admin@aether-k8s
```

If another project's `KUBECONFIG` is active, clear it and regenerate Aether's
kubeconfig and talosconfig from OpenTofu state (`task k8s:auth` overwrites
`~/.kube/config` rather than merging):

```bash
unset KUBECONFIG
task k8s:auth
kubectl config current-context
```

OpenTofu's Kubernetes providers already target the Talos API VIP
(`https://10.0.3.20:6443`). Generated workstation kubeconfigs still reference
a single control-plane node; pass `--server=https://10.0.3.20:6443` when that
node is down (see [Networking](networking.md)).

## Control-plane reboot rule

Reboot one control-plane node at a time. Before the next reboot, wait until all
of these are Ready:

- Every node in the cluster.
- All pods of the four mesh certificate services in `cert-manager`:
  `cert-manager-istio-csr`, `cert-manager`, `cert-manager-webhook`, and
  `step-issuer`.
- All databases.

## Planned niobe reboot

This procedure reboots the Proxmox host `niobe`, which runs the control-plane
node `talos-niobe` (VM 1032). The drain task has not yet run against the live
cluster. Do the steps in this order.

1. Log in and verify the context.

   ```bash
   task login
   task k8s:auth
   kubectl config current-context    # expect: admin@aether-k8s
   ```

   Before the drain, apply the capacity and database rules in
   [Single-node reboot](paas.md#single-node-reboot):

   - Each database on `talos-niobe` needs room on another non-ARM node. If one
     cannot move, state the outage window and get the owner's acceptance. The
     drain task deletes every pod it drains, so do not run it in that case
     until the owner accepts.
   - If the Foundry database (`postgres-seven30-1-x-seven30-x-seven30` in
     `vc-seven30`) is on the node, its move is untested and needs an approved
     window. Cordon the node, delete that pod and wait until it is Ready on
     another node, before you run the drain task. Other Seven30 services share
     this database.
   - The drain task does not use eviction budgets, so it does not need the
     CNPG maintenance switch.

2. Run the drain task. Continue only if it exits 0.

   ```bash
   task talos:drain-for-reboot -- talos-niobe
   ```

   The task checks the control plane, etcd, the `cnpg-system` Deployments and
   the workloads on the node. It cordons the node, moves the `cnpg-system` pods,
   drains the node and checks that the workloads are Ready on other nodes. It
   does not shut down the node.

   - It deletes pods without eviction, so disruption budgets do not apply.
   - Pods lose their `emptyDir` data.
   - Single-replica services have a short outage.
   - The drain also deletes finished pods, including pods without a controller.
   - It checks Seven30 tenant workloads only through their host pods.

3. If the task fails, do not reboot. The output shows the failed step and the
   objects that caused it. Choose one of these actions:

   - Fix the cause and run the task again. The node stays cordoned. The task
     remembers the workloads from the earlier run in
     `${AETHER_CACHE_DIR:-$HOME/.aether-toolbox}/drain/talos-niobe.json`.
     If you reduce the replica count of a recorded workload on purpose, remove
     this file before the next run.
   - Abandon the reboot. Uncordon the node and remove the recorded state file:

     ```bash
     kubectl uncordon talos-niobe
     rm -f "${AETHER_CACHE_DIR:-$HOME/.aether-toolbox}/drain/talos-niobe.json"
     ```

   A pod can block the run because it has no controller, is a running Job, or
   has a kind that the script cannot verify. Wait for the pod to finish. As an
   alternative, get approval and delete that named pod. The script does not
   check a replacement for a pod that you delete this way.

4. Shut down the Talos node. Then wait until Proxmox shows that the VM stopped.

   ```bash
   NIOBE_IP="$(kubectl get node talos-niobe -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
   talosctl -n "$NIOBE_IP" shutdown
   # on niobe, repeat until the output is "status: stopped"
   qm status 1032
   ```

5. Reboot `niobe`. Proxmox is expected to start VM 1032 automatically, as it did
   on 12-21.

6. Wait until the node is Ready and etcd has 3 healthy members. Check that no
   `node.kubernetes.io/out-of-service` taint remains. Then uncordon the node.
   If your kubeconfig points at `talos-niobe`, add
   `--server=https://10.0.3.20:6443` while the node is down.

   ```bash
   kubectl get node talos-niobe
   talosctl -n "$NIOBE_IP" etcd status    # also check the other control-plane nodes
   kubectl get node talos-niobe -o jsonpath='{.spec.taints}'
   kubectl uncordon talos-niobe
   ```

7. If the node is not Ready for more than 10 minutes, the health check requests
   remediation after 600 seconds
   (`tofu/k8s-platform/node_remediation.tf`). If ports 10250 and 50000 both
   fail, the node gets the `out-of-service:NoExecute` taint. Kubernetes can then
   delete pods and release volumes. This does not reboot the VM. Restore the host
   and confirm that VM 1032 runs. If the taint remains on a Ready node, remove
   it manually:

   ```bash
   kubectl taint node talos-niobe node.kubernetes.io/out-of-service:NoExecute-
   ```

8. After the first live run, record the drain duration, the remaining pods, the
   database ready times and the VM stop time. The run is a success if the drain
   ends before the shutdown request and Proxmox does not force-stop VM 1032.

## OpenTofu & yuba

```bash
yuba doctor                        # check S3 ledger CAS, lockfiles, and creds
yuba status                        # show mainline SHA, WIP leases, and drift
yuba plan kestra-flows             # safe plan (supports --fast and --profile remote)
yuba apply kestra-flows
```

See [yuba](yuba.md) for the full multiplayer workflow (WIP snapshots, remote execution on `management-stack`, and destructive-change gates). Direct OpenTofu targets remain available:

```bash
task tofu:plan
task tofu:apply
task tofu:refresh
task tofu:write-outputs
```

- Five OpenTofu root stacks live in the repo (all coordinated via `yuba.yml` in a strict DAG):
  - [`tofu/identity/`](../tofu/identity) (`identity`, state key `identity.tfstate`, remote on `management-stack`): Keycloak realms/clients/scopes and shared OpenBao mounts/policies/auth/PKI.
  - [`tofu/`](../tofu) (`core`, state key `terraform.tfstate`, `run: local`): cloud modules (`module.aws`, `module.google[0]`, `module.oci[0]`), Cloudflare, Tailscale, Proxmox VMs/LXCs, Talos cluster, and VM/cloud OpenBao KV secrets.
  - [`tofu/k8s-platform/`](../tofu/k8s-platform) (`k8s-platform`, state key `k8s-platform.tfstate`, remote on `management-stack`): Kubernetes cluster plumbing (Cilium, Istio, Gateway, CSI, CNPG operator, Kyverno, cert-manager, ESO, Grafana, OTel, HyperDX, NATS, Temporal, Kestra, GitLab Runner, Nix Cache, vCluster, WasmCloud, namespaces).
  - [`tofu/k8s-apps/`](../tofu/k8s-apps) (`k8s-apps`, state key `k8s-apps.tfstate`, remote on `management-stack`): Kubernetes applications (OCI charts from `registry.gitlab.home.shdr.ch`), app CNPG backups, and SeaweedFS S3/IAM config (`kv/aether/seaweedfs-config`).
  - [`tofu/home/kestra-flows/`](../tofu/home/kestra-flows) (`kestra-flows`, state key `kestra-flows.tfstate`, remote on `management-stack`): Aether-owned Kestra flows.
- `task tofu:write-outputs` atomically merges outputs from `tofu/`, `tofu/identity/`, `tofu/k8s-platform/`, and `tofu/k8s-apps/` into `secrets/tf-outputs.json`.
- Even a targeted plan parses all loaded root configuration — `-target` does
  not isolate syntax or provider errors elsewhere in the root.
- **State locks:** Remote state uses S3 + DynamoDB. If a plan or apply hits a
  lock error, wait and retry every 30 seconds. Never run `tofu force-unlock`
  without confirming no apply is in flight; when confirmed stuck, unlock via
  `task tofu:unlock -- <lock-id>`.

## Scoped Configuration

There is deliberately no `configure:all`: router, gateway, monitoring, DNS,
identity, backup, and multi-site fabric components own independent failure
domains and are converged one subsystem at a time.

Prefer `task` targets over raw CLI commands — they wire cached credentials,
exported OpenTofu outputs, SSH agent state, and Ansible inventory settings.
Never use Ansible `--start-at-task` on secret-dependent playbooks (it can skip
secret loaders and leave SOPS ciphertext in variables); use playbook tags
instead.

```bash
# Ansible-managed hosts, router, and multi-site fabric
task configure:router
task audit:router-drift            # live-vs-IaC diff over SSH (exits 1 on drift)
task audit:router-drift-remote     # zero-SSH drift check (both sides from ClickHouse)
task configure:gateway
task configure:monitoring
task configure:keycloak            # NixOS LXC (nix/hosts/oracle/keycloak)
task configure:backup
task configure:site-fabric
task configure:site-metrics
task configure:journal-gateways    # mTLS systemd-journal-gatewayd on Proxmox hosts
task configure:journal-forwarder   # pull-based OTel journal forwarder
task configure:vm-serial-consoles  # QEMU serial0 panic capture to host journal

# NixOS guests (built on-demand via nix-builder)
task configure:adguard             # Technitium DNS ns1 (legacy guest name)
task configure:adguard-secondary   # Technitium DNS ns2 (legacy guest name)
task configure:bastion
task configure:ids-stack
task configure:seaweedfs
task configure:nix-builder
```

## Secrets (Canonical Private Repo)

Encrypted secret files live only in the canonical private repository. SOPS
encrypts with OpenBao Transit as primary and AWS KMS as fallback (see
[Secrets](secrets.md)):

```bash
task sv                  # view decrypted secrets
task se                  # edit secrets in-place
task sg -- '.path'       # read a single secret path
task sl                  # list secret keys without values
task sops:rotate         # rewrap encrypted files with current recipients
task secrets:breakglass  # write offline Age-encrypted recovery bundle
task backup:step-ca      # back up step-ca CA key material into SOPS
```

## Public Mirror & Offsite Bundles

```bash
task public:export       # dry-run sanitized snapshot + deny-list + gitleaks
task public:publish      # publish snapshot (automated in GitLab CI on main)
task backup:git-bundle   # push full-history git bundle to offsite S3
```

## Bootstrap (Blank Environment)

`task login` depends on identity resources and OpenTofu outputs that do not
exist in a blank environment. Bootstrap the remote state backend first with
human AWS administrator credentials available through the standard AWS profile
or environment chain:

```bash
aws sts get-caller-identity   # confirm admin credentials
task bootstrap                # backend CloudFormation stack + state config + root init
```

1. `task bootstrap` prepares only the remote OpenTofu S3/DynamoDB backend; it
   does not provision the rest of Aether.
2. The first root apply also requires bootstrap credentials for federated cloud
   providers whose identity pools do not exist yet — `gcloud auth
   application-default login` for Google Cloud and `oci session authenticate`
   for Oracle Cloud.
3. Once identity resources are applied and outputs written, switch to
   `task login` for keyless access and provision each subsystem with its scoped
   task.
