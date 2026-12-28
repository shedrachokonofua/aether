# PaaS

Talos-based Kubernetes cluster is the application platform. Legacy
Dokku and Dokploy offerings have both been decommissioned; their
workloads were migrated onto Talos k8s.

Colony was undeployed on 2026-11-09 after Cicada replaced it, releasing
100m CPU and 2 GiB memory requests. Its SQLite volumes and backups remain;
Cicada's deployment is unchanged. See [AI/ML](ai-ml.md) for retained state.

## Kubernetes (Talos)

Talos-based Kubernetes cluster with Cilium networking, Gateway API ingress, and a growing platform layer.

### Platform Components

| Component      | Purpose                                               |
| -------------- | ----------------------------------------------------- |
| Cilium         | CNI, kube-proxy replacement, L2 LoadBalancer VIP      |
| Gateway API    | Cluster ingress via Cilium GatewayClass               |
| Ceph CSI       | RBD storage provisioning (default StorageClass)       |
| OTEL Collector | Cluster + node telemetry to external monitoring stack |
| Metrics Server | metrics.k8s.io for HPA/VPA, kubectl top, Headlamp     |
| VPA Recommender | VPA recommendation engine only; updater/admission disabled |
| Goldilocks     | Resource request right-sizing dashboard for opt-in namespaces |
| Tetragon       | eBPF runtime security observability, observe-only      |
| Trivy Operator | Vulnerability/config/RBAC/security report generation   |
| Headlamp       | Kubernetes dashboard with OIDC auth                   |
| Hubble UI      | Cilium network observability UI                       |
| GitLab Agent   | CI/CD deploys via GitLab KAS tunnel                   |
| Kestra OSS     | YAML automation plane and Inquest flow runtime         |
| HolmesGPT      | Read-only Kubernetes/ClickHouse investigation agent |
| Keel           | Auto-updates our GitLab `:latest` app images on new digests |
| wasmCloud      | WebAssembly component runtime (WorkloadDeployment CRs on shared hosts) |
| Seshi          | Coding-agent session store (`seshi.home.shdr.ch`, SeaweedFS bucket `seshi`, Keycloak device-flow sign-in; `tofu/home/kubernetes/seshi.tf`) |

Goldilocks is advisory only: it creates VPA objects with `updateMode: Off` in
namespaces labeled `goldilocks.fairwinds.com/enabled=true`. Resource changes
stay manual and flow back through OpenTofu. VPA reads live resource metrics from
metrics-server and persists history through VPA checkpoints rather than a
Prometheus history provider (`tofu/home/kubernetes/goldilocks.tf`).

Knative Serving and its operator were removed on 2026-10-14: no Knative
Service had existed since at least 2026-07-10, while 25 control-plane pods
reserved 2.4 CPU. Reinstalling is a new `knative.tf` plus one apply.

Tetragon and Trivy Operator are observability/reporting
components only. They do not block admissions, mutate workloads, or enforce
runtime policy.

Trivy's node collector is configured with Talos-safe host paths and small scan
job requests so per-node scans can run on the ARM pool without hard arch pins.

### CPU request sizing

These deployed reductions release 13.5 cores of CPU requests without changing
CPU limits, memory or GPU allocations. Requests control scheduling and
relative CPU shares under contention; they are not usage caps.

| Workload | Previous CPU request | Deployed CPU request | CPU limit |
| --- | ---: | ---: | ---: |
| Coder 16-core workspace | 8 | 2 | 16 |
| Game server main container | 8 | 3 | None |
| Siren browser pool | 5 x 250m | 2 x 50m (2 replicas since 2026-11-24) | 2 per replica |
| Orion QA browser | 1 | 100m | 12 |
| SnapOtter effective pod request | 500m | 100m | 4 |

Coder owns its request in `aether-coder-templates/templates/nix/main.tf`:
an eighth of the selected CPU limit, with a one-core minimum. Siren owns its
browser request in its application chart; the other three changes live in
`tofu/home/kubernetes/{game_server,orion_qa_browser,snapotter}.tf`.
SnapOtter's sequential GPU-package init container sets the 100m scheduling
floor; its main container still requests 50m. The game's MCP sidecar adds
an unchanged 10m, making the game pod's total request 3.01 cores.

### Memory request sizing (2026-11-24)

Each new request is at least 1.15x the workload's 30-day peak working set
(ClickHouse `container_memory_working_set_bytes`); limits are unchanged.

| Workload | Previous request | Request | 30-day peak |
| --- | ---: | ---: | ---: |
| SnapOtter (lowered again 2026-12-23) | 3.5Gi | 512Mi | 1,032Mi |
| qBittorrent | 2Gi | 256Mi | 109Mi |
| OpenWebUI | 2Gi | 1280Mi | 1,049Mi |
| Karakeep Meilisearch | 1Gi | 256Mi | 82Mi |
| celld (2 replicas, decommissioned 2026-11-27) | 512Mi | 128Mi | 65Mi |
| Game server main container | 8Gi | 2Gi | 9.5Gi while in use, 1.6Gi idle |

SnapOtter is an exception to the 1.15x rule: it idles at about 0.4Gi and runs
jobs only occasionally, so it reserves 512Mi for both its main container and its
GPU-package init container, and bursts to its 12Gi limit during a job.

The game server is also an exception: it is idle most of the
time and bursts to its 16Gi limit only while a game runs, which talos-neo's
real memory headroom (30-day peak 67% used) absorbs. Goldilocks' targets were
not used directly: for the game server and Siren's browsers they were below
the measured peaks. The Coder workspace autostops 4 hours after starting
unless it is in use (`coder schedule stop`), and `coder ssh` restarts it.

### Kubernetes and Talos upgrades

The cluster runs Kubernetes v1.36.5 on Talos v1.14.2 (Kubernetes upgraded from
v1.35.0 on 2026-10-06, Talos from v1.13.2 on 2026-10-07). Talos must support
the target Kubernetes minor (1.14 supports 1.33-1.37), so a Talos upgrade can
precede a Kubernetes one. `kubernetes_version` in `tofu/home/talos_cluster.tf`
pins the machine-config component images, but upgrades are not done by bumping
that pin:

1. Bring addons to releases that support the target minor first. CNI, mesh,
   and Gateway API CRDs come first: Cilium 1.20 requires Gateway API >= v1.6.1,
   and Istio 1.30 requires >= v1.5. Hop one minor at a time wherever upstream
   asks (Cilium, cert-manager, external-secrets).
2. `talosctl --nodes <cp-ip> upgrade-k8s --to <version> --dry-run`, then the
   same command without `--dry-run`. It rolls the control plane one node at a
   time, then kubelets, then re-syncs bootstrap manifests (CoreDNS).
3. Set `kubernetes_version` to the new version and plan
   `module.home.talos_machine_configuration_apply.this`. The regenerated configs
   should equal each node's live `MachineConfig`, making the apply a no-op on the nodes.

Talos OS upgrades reboot every node, one at a time:

1. Set `cnpg_node_maintenance = true` in `tofu/k8s-platform/cnpg.tf`. Commit
   the change, merge it to `main`, and apply it (see "Applying the maintenance
   switch" below). The switch removes only the budgets of CNPG (PostgreSQL
   operator) Clusters that read `cnpg_node_maintenance` (directly in
   `k8s-platform`, or via `platform_config.cnpg_node_maintenance` in
   `k8s-apps`). It does not remove application budgets (such as those that Helm charts create), and
   it does not control `daimyo-system/daimyo-pg` (created by the Daimyo Helm
   chart), `osprey/osprey-cnpg`, or the recovery Cluster in
   `tofu/k8s-apps/pg19_recovery.tf`. While a primary budget exists, it allows
   0 disruptions (`minAvailable: 1`), including for two-instance Clusters, which
   makes `talosctl upgrade`'s drain time out and abort without rebooting. For
   single-instance Clusters with the switch `true`, a drained primary restarts
   on another node (`ceph-rbd` PVCs reattach), and `smartShutdownTimeout` is
   15s so each move takes well under a minute (not the 2-6 min seen at the 180s
   default). For two-instance Clusters with the switch `true`, removing the
   budget lets a drain evict the active primary without a block, so move the
   primary first in step 3.
2. Confirm that both `k8s-platform` and `k8s-apps` applied `true` before the
   first node upgrade (see the confirmation commands under "Applying the
   maintenance switch"). Also verify the `kubectl-cnpg` plugin before the first
   cordon: the pinned `flake.nix` dev shell does not include it. Install a
   version matching or newer than the live CNPG operator (`1.30.1`) using one of
   the methods at `https://cloudnative-pg.io/docs/1.30/kubectl-plugin/` (for
   example, `kubectl krew install cnpg`, or the release `.deb`/`.rpm` package,
   or the upstream install script), then confirm that it runs:

   ```sh
   kubectl cnpg version
   ```
3. Before each node's drain, prepare every two-instance CNPG Cluster and check
   remaining disruption budgets:

   a. Confirm the CNPG operator and the `plugin-barman-cloud` backup plugin are
      healthy. If `plugin-barman-cloud` runs on `<node-name>`, move it to
      another `amd64` node first.
   b. Find every live CNPG primary on `<node-name>` and its Cluster's instance
      count (read-only). A removed budget does not show a primary, so the
      budget list alone is not enough:

      ```sh
      kubectl get clusters.postgresql.cnpg.io,pods -A -o json | jq -r --arg node <node-name> '
        ([.items[] | select(.kind == "Cluster")
          | {key: "\(.metadata.namespace)/\(.metadata.name)", value: .spec.instances}] | from_entries) as $instances
        | .items[]
        | select(.kind == "Pod"
            and .spec.nodeName == $node
            and .status.phase != "Succeeded"
            and .status.phase != "Failed"
            and (.metadata.labels["cnpg.io/instanceRole"] // .metadata.labels["role"]) == "primary")
        | .metadata.labels["cnpg.io/cluster"] as $cluster
        | "\(.metadata.namespace)/\($cluster) pod=\(.metadata.name) instances=\($instances["\(.metadata.namespace)/\($cluster)"] // "unknown")"'
      ```

      Do not rely on a fixed Cluster list. A Cluster declared with two
      instances on `main` (such as `grafana-cnpg` or `turmeric-cnpg`) can still
      run one instance live until reconciled.
   c. For every Cluster with two instances whose primary runs on `<node-name>`,
      confirm both instances are Ready and the streaming standby is healthy and
      current:

      ```sh
      kubectl get pods -n <namespace> -l cnpg.io/cluster=<cluster> \
        -L cnpg.io/instanceRole -o wide
      kubectl cnpg status -n <namespace> <cluster>
      ```

      For `grafana-cnpg` (a two-copy database), move the primary to the standby
      before its node drains. Only `talos-smith` and `talos-trinity` can hold a
      copy because `grafana-cnpg` excludes `talos-niobe`, `talos-neo`, and the
      ARM pool. While `talos-smith` or `talos-trinity` is cordoned or drained,
      the drained copy stays `Pending` until you uncordon that node.

      Then cordon `<node-name>` so the CNPG operator promotes the replica on
      another node:

      ```sh
      kubectl cordon <node-name>
      ```

      In CNPG 1.30.1, `node.kubernetes.io/unschedulable` (set by `kubectl
      cordon`) is in the default `DRAIN_TAINTS` list, so the operator triggers
      a switchover when a healthy replica runs on another schedulable node
      (CloudNativePG operator configuration documentation:
      `https://cloudnative-pg.io/docs/1.30/operator_conf/`). If both
      instances run on `<node-name>`, delete the replica pod after the cordon
      and wait until it is Ready on another node (`kubectl wait` can return
      `NotFound` if it runs before the operator creates the replacement pod, so
      run it again if that happens):

      ```sh
      kubectl delete pod -n <namespace> <replica-pod>
      kubectl wait -n <namespace> --for=condition=Ready pod/<replica-pod> --timeout=5m
      ```

      Re-run the primary-on-node command and `get pods` command above. Confirm
      that the primary moved to another node and both instances are Ready. If
      automatic switchover does not start (for example, in CNPG 1.30.1 when no
      valid candidate replica was Ready at cordon time; see
      `https://github.com/cloudnative-pg/cloudnative-pg/issues/12149`), promote
      the Ready replica explicitly with the supported CNPG 1.30 command
      (`https://cloudnative-pg.io/docs/1.30/kubectl-plugin/`):

      ```sh
      kubectl cnpg promote -n <namespace> <cluster> <replica-pod>
      ```

      Re-run both checks. If the primary still has not moved or either instance
      is not Ready, do not drain. Run `kubectl uncordon <node-name>`, resolve
      the cause, and repeat step 3.
   d. List the budgets that cover pods on `<node-name>`, with the disruptions
      each one allows now (read-only):

      ```sh
      kubectl get pods,pdb -A -o json | jq -r --arg node <node-name> '
        def covers($labels):
          . != null
          and ((.matchLabels // {}) | to_entries | all(.value == $labels[.key]))
          and ((.matchExpressions // []) | all(. as $e | $labels[$e.key] as $v
            | if $e.operator == "In" then any($e.values[]; . == $v)
              elif $e.operator == "NotIn" then all($e.values[]; . != $v)
              elif $e.operator == "Exists" then $v != null
              else $v == null end));
        [.items[] | select(.kind == "Pod" and .spec.nodeName == $node
          and .status.phase != "Succeeded" and .status.phase != "Failed")] as $pods
        | .items[] | select(.kind == "PodDisruptionBudget") as $pdb
        | select(any($pods[]; .metadata.namespace == $pdb.metadata.namespace
            and (.metadata.labels // {} | . as $labels | $pdb.spec.selector | covers($labels))))
        | "\($pdb.metadata.namespace)/\($pdb.metadata.name) allowed=\($pdb.status.disruptionsAllowed // 0)"'
      ```

      Do not start the drain while any listed budget shows `allowed=0`. Resolve
      the cause and run the list again. Because `daimyo-pg` ignores the switch,
      `daimyo-system/daimyo-pg-primary` shows `allowed=0` until the `daimyo-pg`
      primary moves off `<node-name>` in step 3c.
   e. Upgrade one node at a time:
      `talosctl -n <ip> upgrade --image
      factory.talos.dev/metal-installer/<schematic>:<version> --drain-timeout 10m`.
      Talos 1.14 stopped publishing `ghcr.io/siderolabs/installer`. Wait for
      the node Ready, Cilium and envoy OK, and etcd 3/3. After the upgraded node
      is Ready, run `kubectl uncordon <node-name>`. Then wait for every
      two-instance standby (including `grafana-cnpg`) to be Ready and caught up
      before the next node. Upgrade `talos-neo` last: it hosts
      most primaries, all GPU pods, and the most evictable memory.
      API availability: the Turmeric API runs two pods. The chart requires
      different nodes for the two API pods. A pod with no eligible node stays
      Pending. A disruption budget keeps at least one API pod during a voluntary
      disruption, such as a node drain. Before a planned reboot, confirm two
      Ready API pods on different nodes. If both pods run on one node, delete one
      pod and confirm the placement again. After the reboot, confirm two Ready
      API pods on different nodes before you reboot the next node.
4. Bump `talos_version` in `tofu/home/cloud_images.tf` and apply the machine
   configs. Talos already set the new install image, so this is a no-op on the
   nodes. `talos_iso_version` (VM boot media) moves separately.
5. Set `cnpg_node_maintenance = false` in `tofu/k8s-platform/cnpg.tf`. Commit
   the change, merge it to `main`, and confirm that both stacks applied `false`
   (see "Applying the maintenance switch" below).

**Applying the maintenance switch**

Use the same path for `true` and `false`. A Cicada merge to `main`, or an
owner push or run of `main`, can apply a stack through `yuba-apply`
(`user_login = "shdrch,cicada"` and `environment = "aether-prod"` on protected
`main` in `tofu/identity/openbao_management_stack.tf`). Do not run raw
`tofu apply` or `task tofu:apply`.
The job can defer a stack (exit code 2, a warning badge), so a green or
warning pipeline does not prove that the change is live. An apply can also
include other changes already on `main`.

`k8s-platform` must apply before `k8s-apps`. `k8s-apps` reads the switch from
the `platform_config.cnpg_node_maintenance` output in the `k8s-platform` remote
state. Do not assume that the job selects `k8s-apps` when only `k8s-platform`
files changed. Read the job log. If a stack did not apply, run these commands
from an up-to-date `main` checkout in this order (if only `k8s-apps` did not
apply, run only the second):

```sh
yuba apply k8s-platform
yuba apply k8s-apps
```

Confirm the live state of both stacks (read-only) before the first node upgrade
and after the return to `false`:

```sh
kubectl get clusters.postgresql.cnpg.io -A \
  -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,ENABLE_PDB:.spec.enablePDB
kubectl get pdb -A -o json | jq -r '.items[]
  | select(any(.metadata.ownerReferences[]?;
      .kind == "Cluster" and (.apiVersion | startswith("postgresql.cnpg.io/"))))
  | "\(.metadata.namespace)/\(.metadata.name)"'
```

- With `true`: switch-controlled Clusters show `ENABLE_PDB` `false`.
  `daimyo-system/daimyo-pg` stays `true`, and its
  `daimyo-system/daimyo-pg-primary` budget stays listed.
- With `false`: switch-controlled Clusters show `ENABLE_PDB` `true`, and their
  budgets are listed again.
- Always `false`: `osprey/osprey-cnpg` and the recovery Cluster
  (`x-bridge-restore-18` from `tofu/k8s-apps/pg19_recovery.tf`) always show
  `ENABLE_PDB` `false` and have no budget.
- Any Cluster that no stack manages does not follow the switch. Its `ENABLE_PDB`
  value and budgets stay as its owner declares them.

Upgrade side effects observed:

- Bumping `plugin-barman-cloud` changes the init-container image injected into
  every CNPG pod, which restarts single-instance primaries and rolls pods on
  multi-instance Clusters even with in-place instance-manager updates enabled.
- CephFS uses the ceph-fuse mounter, so a `ceph-csi-cephfs` nodeplugin rollout
  kills existing mounts; recreate consumer pods (dawarich) afterwards.
- The Gateway API v1.6.1 bundle installs the `safe-upgrades` admission policy,
  which rejects Gateway API CRDs older than v1.5.
- After `upgrade-k8s` (2026-10-06), pods that were already running stopped
  receiving Secret and projected-token updates: ztunnel's 12h `istio-ca` tokens
  were last written at the kubelet restart, and istiod kept serving its
  serving cert after cert-manager renewed it (expired 13:33Z). New ambient-mesh
  pods could not get config until istiod and each ztunnel were recreated on
  2026-10-07; node reboots cleared the rest. After the next `upgrade-k8s`, check
  `istioctl proxy-status` and recreate istiod/ztunnel if any ztunnel is missing.
  The cause (the in-place kubelet restart) is inferred from timestamps.
- Rescheduled pods queue behind each kubelet's one-at-a-time image pulls. On
  2026-10-07 most per-service downtime (5-17 min for immich, qbittorrent,
  firecrawl, sabnzbd, your-spotify, beryl, GPU apps) was image pulls on
  talos-smith and the Pis, not pod moves.
- Eviction exposed placement that only worked by accident: the arch-labeler's
  ARM preference placed the CNPG barman plugin on a Pi 4 (pull delay, then
  lost leader election, so the operator could not recreate litellm's primary:
  down 17:49-17:59Z) and dawarich-sidekiq on a Pi with no CephFS driver. Both
  now require the amd64 pool. karakeep's `gcr.io/zenika-hub/alpine-chrome`
  image had been deleted upstream and only ran from node cache (moved to
  Docker Hub).

### Single-node reboot

Use this procedure to reboot one node without an upgrade. All durations here are
estimates. For the host `niobe`, use
[Planned niobe reboot](operations.md#planned-niobe-reboot) and apply the capacity
and Foundry database rules below.

**Check capacity first.** A database may move only if another Ready, schedulable
non-ARM node has room for its requests and its memory use. Check this before you
cordon the node or apply the switch:

```sh
kubectl get pods -A -o wide --field-selector spec.nodeName=<node-name>
kubectl get nodes -L kubernetes.io/arch
kubectl describe node <other-node>   # Allocatable and Allocated resources
kubectl top node <other-node>
```

Also check that the database has no placement rule that excludes that node, as
`grafana-cnpg` does. If a database cannot move, state the expected outage window
and get the owner's acceptance before you continue. That database is down until
its node is Ready again, so the window is at least the whole reboot.

**Aether databases.** The maintenance switch is the same as for upgrades:

1. Set `cnpg_node_maintenance = true` in `tofu/k8s-platform/cnpg.tf`, then merge
   it. Apply `k8s-platform`, then `k8s-apps`, and confirm both (see "Applying the
   maintenance switch" above).
2. Cordon the node. Prepare two-instance Clusters and check the budgets as in
   upgrade step 3, parts a to d.
3. If the node hosts the Foundry database, move it now (see below).
4. Drain, reboot, wait for the node to be Ready, then uncordon it:

   ```sh
   kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data --timeout=10m
   talosctl -n <ip> reboot
   kubectl uncordon <node-name>
   ```

5. Restore `cnpg_node_maintenance = false`, merge it, apply `k8s-platform`, then
   `k8s-apps`, and confirm both.

A single-instance Aether database is unavailable while it moves, probably for
less than a minute. Nextcloud becomes unready during that time and is not
restarted.

**Foundry database (untested).** The switch does not cover this database. It is
the Cluster `postgres-seven30` in the `vc-seven30` virtual cluster, and
`seven30/infra` owns it (`tofu/postgres.tf`). Nobody has tested this move. It has
one instance, and Foundry, Scout, Kestra and other Seven30 services share it.
All of them lose the database during the move. The Cluster sets no
`smartShutdownTimeout`, so expect an outage of about 2 to 6 minutes.

Do this only in a window that the owner approved, after the capacity check:

1. `kubectl cordon <node-name>`
2. `kubectl delete pod -n vc-seven30 postgres-seven30-1-x-seven30-x-seven30`
3. Wait until the new pod is Ready on another node. If `kubectl wait` returns
   `NotFound`, run it again.

   ```sh
   kubectl wait -n vc-seven30 --for=condition=Ready \
     pod/postgres-seven30-1-x-seven30-x-seven30 --timeout=10m
   kubectl get pod -n vc-seven30 postgres-seven30-1-x-seven30-x-seven30 -o wide
   ```

4. Reboot the node and wait for it to be Ready.
5. `kubectl uncordon <node-name>`

Direct pod deletion does not use eviction budgets.

### Image auto-updates (`aether-k8s-roller`, retired polling Keel)

`so/aether-k8s-roller` (`tofu/home/kubernetes/k8s_roller.tf`, a 333 KB Rust
`wasm32-wasip2` component on `wasmcloud-system` `hostgroup-ops`) replaces
polling Keel. Instead of polling the GitLab registry every 5 s, it consumes
`gitlab.*.*[.…].registry.push` CloudEvents 1.0 from `aether-nats`
(`EVENTS`/`GITLAB` stream, fed by `so/gitlab-jetstream`) and Strategic-Merge-Patches
matching Deployments and CronJobs directly over the Kubernetes API (TLS verified
against `kube-root-ca.crt`, minimal ClusterRole limited to `get/list/patch` on
`apps/deployments` and `batch/cronjobs` — zero `secrets` access).

Only our own CI-built images opt in: acta, antigravity-bridge, claude-bridge,
deskplane (controller, serve, mcp), frame-gallery, grok-bridge, helios,
instacart-mcp, litellm (`moira-chatgpt-usage` sidecar only), meridian, minos,
mnemo, moira (`moira`, `moira-poller`), muse-bridge, orion, pharos,
topaz-collector, x-bridge, and the `espn`/`finviz` MCP servers. Multi-container
pods restrict rolling to specific containers via `roller.aether.sh/containers`.

Opt-in is a single annotation — `roller.aether.sh/enabled: "true"` (rolls in
place whenever the container's current tag receives a new digest; `"false"`
explicitly opts out). Legacy `keel.sh/*` annotations remain accepted as a
fallback for workloads not yet switched over. Native Deployments/CronJobs carry
the annotations inline; orion and pharos charts take them through values
(`deploymentMetadata` / `deploymentAnnotations`); mnemo/deskplane/frame-gallery/
meridian get them via `kubernetes_annotations` because their charts expose no
annotation passthrough. Orion, deskplane, frame-gallery, meridian and pharos pin
only their chart versions; their images track `:latest` (and `topaz-collector`
tracks `:main`).

`aether-k8s-roller` owns the running build, not OpenTofu. It keeps the image
string at `:latest` (no tofu image diff) and triggers rollouts by writing
`keel.sh/update-time` (pod template) and `kubernetes.io/change-cause`
(Deployment/CronJob, including the exact manifest digest for idempotency); both
are suppressed via `lifecycle.ignore_changes` on the native Deployments and fall
outside the `kubernetes_annotations` field manager on the Helm ones, so rollouts
never fight tofu. Consequence: tofu state no longer records which digest is live,
and rollback means repushing or repinning the tag rather than a tofu revert.

After each applied rollout, `aether-k8s-roller` posts a JSON notification
(`{title, body}`) to the Apprise gateway (`tags=standard`: ntfy `/alerts` push +
Matrix `#alerts`).

### WebAssembly (wasmCloud)

WebAssembly components run on the **wasmCloud runtime-operator** (Helm chart,
pinned `2.13.1`) in `wasmcloud-system`, backed by the shared `aether-nats`
cluster (`events` namespace) with 24h auto-rotated `step-ca` mTLS certs. The
operator schedules components, declared as `WorkloadDeployment` CRs
(`runtime.wasmcloud.dev/v1alpha1`), onto pools of shared **host pods**:
`hostgroup-default` (2 replicas, 1Gi; HTTP/cron aether components, pinned with
`hostSelector: {hostgroup: default}`), `hostgroup-ops` (1 replica, 512Mi;
declarative NATS → Wasm workloads with `wasmcloud-nats`,
`component-model-async`, and `/k8s-ca/ca.crt` HTTP CA trust), `hostgroup-daimyo`
(1 replica, 2Gi, `/var/molecule/workspace` volume; the molecule spike), and
pop's `hostgroup-pop` (namespace `pop`). Each component's selector-less
`Service` gets an operator-managed EndpointSlice (runtime-gateway disabled
since 2.0.3); Istio Ambient provides mTLS.

**Declarative NATS → Wasm workloads (`hostgroup-ops` + `./modules/wasm_workload`).**
`hostgroup-ops` exposes two zero-static-secret mTLS bindings on the `EVENTS`
NATS account (`wasmcloud.tf` / `events_nats.tf`):

- **Default / `events-ro`** (`spiffe://aether.shdr.ch/nats/events/wasmcloud-ops-ro`):
  read-only JetStream & core subscriptions on `EVENTS/GITLAB` (`gitlab.>`), zero
  publish rights on event subjects.
- **`events-rw`** (`spiffe://aether.shdr.ch/nats/events/wasmcloud-ops-rw`):
  consumes `GITLAB` (`gitlab.>`) and may publish derived automation events to
  `deploy.>`, `ops.>`, and `aether.>` (cannot forge `gitlab.>` or mutate
  `GITLAB`).

Event-driven Wasm workloads deploy through the reusable module
`tofu/k8s-platform/modules/wasm_workload` (see `k8s_roller.tf` as the
canonical example): pass a digest-pinned `@sha256:` OCI component image,
declarative `jetstream_subscriptions` / `core_subscriptions` / `kv_watches`,
deny-by-default `allowed_hosts`, `env`/`secret_from`, and optional minimal
`k8s_rbac_rules` or `k8s_namespaced_rbac` (which auto-provisions a dedicated
`ServiceAccount`, minimal `ClusterRole`/`Role`, token `Secret`, and
`K8S_API_URL`).

**Ownership split — artifact vs deploy.** Each component repo's CI builds and
publishes the component as an **OCI `.wasm` artifact** (`oras push` with
`application/vnd.wasm.config.v0+json` + `application/wasm` to the home GitLab
registry). Deployment is owned by **aether tofu** (`tofu/kubernetes` stack).
Because `wasmcloud-system` is platform-tier and aether-owned, project repos are
artifact factories; the deployer owns the namespace.

**Config surface (verified against the live CRD).** Component config lives under
`spec.template.spec.components[].localResources`, not a top-level env list:

- `localResources.environment.config` — literal env vars (map). Secrets/
  ConfigMaps via `environment.secretFrom` / `configFrom`.
- `localResources.allowedHosts` — outbound host allowlist for
  `wasi:http` outgoing-handler. **Without it, egress is denied** and a component
  that makes outbound calls is a silent no-op.
- `hostInterfaces` declares capability **plugins** the host wires in
  (`wasmcloud:nats@0.1.4`, `wasi:http` `incoming-handler` / `outgoing-handler`).
  `wasi:cli/environment` is **host-native — do NOT declare it** as a
  hostInterface; doing so fails the workload with `bind_plugins: no plugins found`.
  Env still arrives via `localResources.environment`.
- An HTTP-exposed component's `HTTPRoute` needs a `URLRewrite` filter rewriting
  the external hostname to the incoming-handler's registered host (the component
  name), on the gateway `http` section.

**Rollout.** Pin the image by `@sha256:` digest; bump + `yuba apply kubernetes`;
rollback = revert. Set `imagePullPolicy: Always` — the wasmCloud host caches
components, so `IfNotPresent` serves stale code even on a digest bump.

Current components: `aether-wasm-hello` (canary, gateway-exposed —
`aether_wasm_hello.tf`), `aether-comfyui-reaper` (flushes idle GPU-resident
ComfyUI model state, cron-triggered — `comfyui_reaper.tf`), and
`aether-k8s-roller` (event-driven K8s image roller on `hostgroup-ops` —
`k8s_roller.tf`). Runtime owned by
`tofu/home/kubernetes/wasmcloud.tf`.

The ComfyUI reaper ticks every minute and unloads models plus the RAM weight
cache after 300 seconds without an execution, provided `/queue` has neither
running nor pending work. Queue/history request failures skip reclamation.
The queue check and `/free` are separate requests: a prompt arriving between
them can incur an extra model reload, but ComfyUI processes the free flags
between executions rather than interrupting a running generation.
On 2026-10-24, the existing `/free` mechanism reduced ComfyUI working set from
23.92 GB to 5.12 GB and talos-neo GPU framebuffer usage from 85,766 MiB to
73,810 MiB. Of 200 inter-generation gaps in the retained history, only two
were between five and thirty minutes; cold executions had a median of
18.89 seconds versus 8.42 seconds for warm executions (different prompts,
so the median difference is not a controlled reload benchmark).
Changing `localResources.environment.config` created a new WorkloadReplicaSet
and the next cron response reported `idleWindowSeconds: 300`; no manual host
restart was needed for the configuration change.

**Version note.** The runtime was migrated `2.0.5 → 2.5.2` on 2026-07-12. It is
**not a drop-in**, because the `Host` CRD scope changed `Cluster → Namespaced`
and CRD scope is immutable. The migration therefore: (1) patched the
`runtime.wasmcloud.dev/host-finalizer` off the live `Host` CRs and deleted the
old `hosts.runtime.wasmcloud.dev` CRD; (2) applied the 2.5.2 chart CRDs
out-of-band (`kubectl apply --server-side`, since Helm never upgrades `crds/`),
recreating `Host` as `Namespaced`; (3) ran the `helm upgrade` via tofu. A naive
`helm upgrade` alone crashloops the new operator (`Host is not namespaced, but
its ByObject.Namespaces setting is not nil`) against the old cluster-scoped CRD.
Hosts re-register automatically under the new CRD (`Host` now carries
`ENVIRONMENT=<namespace>`) and the operator re-places components — brief
workload unavailability, no node reboot. Repeat this CRD-first sequence for any
future scope-changing bump.

**2.5.2 → 2.10.3** (2026-10-13) changed no CRD scope: the five CRDs gained only
optional fields and were applied server-side first as above (the `artifacts`
CRD needed `--force-conflicts` to take `.spec.versions` from the original Helm
install). Two consequences to know when writing manifests:

- The CRDs now admit **at most one unnamed `hostInterface` per
  `namespace:package`** (CEL validation). `incoming-handler` and
  `outgoing-handler` go in ONE `wasi:http` entry; two entries are rejected and
  an existing workload stops reconciling (the reaper did, until merged).
- Hosts re-pull components after a restart, and a component carrying an
  `imagePullSecret` with empty credentials fails with `Not authorized` (the
  host sends empty Basic auth). Two retired pop smoke deploys from the old
  `so/pop/functions` path still carry one and no longer start; current pop
  omits the secret.

### Access

- API: `https://10.0.3.20:6443` (Talos API VIP)
- Workload VIP: `10.0.3.19` (Cilium L2 LoadBalancer IP)
- Ingress wildcard: `*.home.shdr.ch`
- Headlamp: `https://headlamp.home.shdr.ch`
- Hubble UI: `https://hubble.home.shdr.ch`
- Goldilocks: `https://goldilocks.home.shdr.ch`
- Kestra: `https://kestra.home.shdr.ch`

### Kestra

Kestra's platform resources are owned by
`tofu/home/kubernetes/kestra.tf`. The automated Grafana alert workflow is owned
by sibling `../inquest`: its flow IaC creates or updates GitLab incident issues
and calls Holmes for a human-verified RCA. See `docs/monitoring.md` for the
interactive and automated investigation boundaries.

Kestra OSS is pinned to application and Helm chart **2.0.3**. It remains a
standalone deployment with CNPG PostgreSQL, local file storage on the
`kestra-storage` PVC, and basic API authentication. The deployment uses
`Recreate` because the storage volume is ReadWriteOnce; upgrades interrupt the
single pod. The embedded worker/controller use localhost gRPC on port 50051.

Aether flows are managed by `task tofu:kestra-flows:apply`; Inquest has its own
`task apply` and state. Both flow states use the Kestra 2.x provider. Upgrade
the platform first, then apply the compatible flow definitions through each
owner's workflow.

For a 1.x → 2.x cutover, drain or explicitly cancel active/queued executions
and back up both PostgreSQL and the storage PVC. The 2.0 schema migration
rebuilds queues and rehashes basic-auth passwords; **an image downgrade alone
is not a rollback**. Restore the pre-upgrade database and matching storage
before returning to 1.x. See the
[upstream migration guide](https://kestra.io/docs/migration-guide/v2.0.0).

### x-bridge

x-bridge is a read-only X/Twitter bridge declared in
`tofu/home/kubernetes/x_bridge.tf`; code, image and CI live in the sibling
repo `../x-bridge` (GitLab `so/x-bridge`). It drives the Deskplane session
`x-bridge` (`chrome-cdp` image) and serves the archive through an
OIDC-protected API at `https://x-bridge.home.shdr.ch`.

- **Runtime:** namespace `x-bridge` (tier `app`, backup `standard`, GitLab
  registry access), one replica with `Recreate`, UID 10001, read-only root
  filesystem, `/tmp` emptyDir. The image is `:latest` and opts into Keel.
- **Database:** single-instance CNPG cluster `x-bridge-pg` (5Gi on `ceph-rbd`,
  database `app`), with Barman backups through `cnpg_backups.tf`. The app reads
  the CNPG-generated `x-bridge-pg-app` Secret (key `uri`).
- **Auth in:** Keycloak public client `x-bridge` (device grant,
  `tofu/home/keycloak.tf`); its access tokens carry `aud: x-bridge`. Only the
  operator subject (`XB_OPERATOR_SUBJECTS`) is accepted.
- **Auth out:** a Deskplane static API token for `svc:x-bridge`, limited to
  `/api/sessions`, generated in `deskplane.tf` and copied to the
  `x-bridge-deskplane-token` Secret. Search and indexing call
  [Delphi](ai-ml.md#delphi) (collection `x-bridge`) keylessly using a projected
  Kubernetes ServiceAccount JWT (`audience: delphi`) mounted at
  `/var/run/secrets/delphi/token` (`XB_DELPHI_TOKEN_FILE`), with Postgres FTS fallback.
- **MCP:** `/mcp` behind the static bearer `random_password.x_bridge_mcp_token`
  (Secret `x-bridge-mcp-token`). The LiteLLM gateway registers it as `x_bridge`,
  scoped to the `daimyo-orion` key only. It serves its own agent skill (`skill`
  tool, `x-bridge://skill`) plus archive reads and `start_job`, `get_job`,
  `list_jobs`; resuming a paused queue is not exposed.
- **Network:** a CiliumNetworkPolicy on the app pod admits the gateway and the
  LiteLLM pods on 8080, and allows egress to kube-dns, deskplane-serve (8080),
  delphi (8080), `auth.shdr.ch:443`, the CNPG cluster (5432) and the OTel daemonset
  collector (4318).

## Nextcloud

`tofu/home/kubernetes/nextcloud.tf` owns the Nextcloud stack; SSO is in
[Trust Model](trust-model.md#nextcloud-sso-authorization). Two post-install
Jobs configure it on top of the server: `nextcloud_mcp_bootstrap` and
`nextcloud_theme_bootstrap`.

`nextcloud_mcp_bootstrap` installs the Calendar, Contacts and Tasks apps and
creates an app password named `orion-mcp (litellm nextcloud-mcp)` on Shedrach's
own Nextcloud account from `random_password.nextcloud_mcp_app_password`, for
the Orion MCP server; Orion therefore reaches everything that account can, with
nothing shared. Revoke that app password under Settings > Security > Devices &
sessions to cut Orion's access. The tool policy is described in
[Orion](orion.md#nextcloud).

The theme is the third-party stylesheet from
[lionfish2/Nextcloud-CSS-Redesign](https://github.com/lionfish2/Nextcloud-CSS-Redesign)
(MIT, commit `2125fdc17fdbe4aeec128d548ff31993a385c017`), vendored verbatim as
`tofu/home/kubernetes/nextcloud_theme/lionfish2-v2.min.css` with its
`LICENSE.lionfish2`; never edit that file. Local changes go in
`nextcloud_theme/overrides.css`, which `local.nextcloud_theme_css` concatenates
after it. The `nextcloud_theme_bootstrap` Job installs the `theming_customcss`
app (1.22.0 supports Nextcloud 34), disables the `unroundedcorners` app (the
stylesheet sets its own radius scale), sets the theming `primary_color`
`#0071E3` and `background_color` `#000000`, sets `backgroundMime=backgroundColor`
(no background image), and writes the stylesheet to the app config key
`theming_customcss/customcss` with a `cachebuster`. It does that through a
`php -r` snippet because the 182 KB stylesheet exceeds the 128 KiB single-argument
limit that `occ config:app:set` is subject to. The Job name carries a hash of
the CSS and the two colours, so an edit to either CSS file or colour reruns it
on the next `tofu apply`.

Light and dark follow the device's `prefers-color-scheme`, not Nextcloud's
appearance setting. Upstream is unmaintained and targets Nextcloud 35, while
the cluster runs 34.0.5: re-check the pages after every Nextcloud upgrade and
put fixes in `overrides.css`.

### Request latency

The server image runs Apache prefork with mod_php behind Caddy and the Envoy
gateway. `nextcloud_apache_config` in `nextcloud.tf` mounts
`/etc/apache2/conf-enabled/zz-aether-tuning.conf` with `KeepAlive Off` and a
16/16/32 start/min-spare/max-spare worker pool. With the stock settings every
idle upstream keep-alive connection pinned one worker for 5 s, and a page
load's roughly 60 parallel requests queued behind a pool that starts at 5 and
grows one spawn step per second: home-gateway Caddy logged 1.8 to 5.7 s
responses in one-second steps after a login (2026-11-17). Against the same
image in a local container, 60 parallel keep-alive requests for a static file
took p50 4.8 s stock and 29 ms with this file; a larger spare pool with
keep-alive left on still took 3.1 s. On the cluster, 60 parallel requests
through `nextcloud.home.shdr.ch` went from p90 2.5 s / max 3.5 s to p90
63-105 ms / max 91-109 ms for a static file, and from p90 3.8 s / max 4.7 s to
p90 376-698 ms / max 486-852 ms for `status.php` (2026-11-17).

`REDIS_HOST` on the server and cron Deployments, the Redis host in
`nextcloud_config.php.tftpl` and `dbhost` in the install-state config end in a
dot. Pods resolve with `ndots:5`, so a name without it walks the three search
domains before every connection. Measured in the server pod: Redis connect
and ping 4.0 ms to 1.9 ms, Postgres connect and `select 1` 13.7 ms to 10.0 ms.
The image's `redis.config.php` sets `redis.host` from `REDIS_HOST` and loads
after `nextcloud-k8s.config.php`, so where that variable is set it overrides
the template's host (the template's timeouts still apply); only the task
worker, which does not set it, takes its host from the template.

Per-request PHP time is otherwise 30 to 70 ms in the pod; CPU, memory,
OPcache, APCu, the 61 MB database and NFS were checked and are not the
bottleneck. `nextcloud.home.shdr.ch` redirects to `nextcloud.shdr.ch`
(`overwritehost`), so LAN browsers take the AWS public-gateway path, which
adds about 75 to 80 ms per round trip.
