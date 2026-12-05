# Metatron 3-Tier Continuous Purple-Team Suite

Structured **Warm → Detonate → Revert** adversary-emulation and control-validation specifications combining **Atomic Red Team** (network, DNS, Kubernetes, honeypot) and **Stratus Red Team** extensions for Aether's control planes (**OCI**, **Cloudflare**, **Keycloak**, **OpenBao**).

## 3-Tier ClickHouse Grading Model

Every simulation emits a correlation marker (`run_id` / `canary_marker`) and is graded asynchronously in ClickHouse (`metatron.purple_team_runs`):

| Tier | Question Answered | Primary ClickHouse Sources |
| --- | --- | --- |
| **L1 — Telemetry Health** | Did the expected sensor event arrive in ClickHouse within the ingestion SLA? | `zeek.*`, `suricata.*`, `aether.router_fw_events`, `aether.k8s_flows`, `otel.otel_logs` (Vigil `cloud-audit`, Kyverno, OpenBao, Keycloak, Santa) |
| **L2 — Detection Efficacy** | Did the Grafana / Vigil / Metatron T-Cell alert fire, and what was the MTTD (seconds)? | `otel.otel_logs` (Grafana alert state transitions), `suricata.alert`, `zeek.notice`, `metatron.triage_ledger` |
| **L3 — Prevention** | Did CrowdSec, Cloudflare WAF, Cilium, Kyverno, VyOS, or OpenBao actively block the unexempt canary? | HTTP 403 / TCP drop / Kyverno `Deny` / OpenBao `permission denied` receipts + `aether.router_fw_events` |

## Closed-Loop Remediation (Cicada Detection-as-Code)

When any simulation scores `L1 = PASS` and `L2 = FAIL` (a **silent detection gap**), Metatron opens a Cicada task to draft and backtest a new ClickHouse SQL Grafana alert rule (`tofu/home/kubernetes/grafana/alerting/rules/`) against 30–90 days of historical telemetry before proposing an MR.

## Safety Invariants

- Every module MUST implement an idempotent **`revert`** phase executed inside a guaranteed cleanup handler even on detonation error.
- Modules NEVER exfiltrate real credentials, mutate production user sessions, disable defenses, or drop persistent backdoors.
- All active tests run exclusively against authorized Aether infrastructure and tagged canary resources (`metatron-purple-canary`).

## Directory Layout

```text
purple-team/
├── README.md
├── schema.yaml                           # Canonical spec schema
├── grading/
│   └── clickhouse_l1_l2_l3.sql           # Reusable L1/L2/L3 ClickHouse SQL grading queries
├── atomic/
│   ├── T1046-network-service-discovery.yaml
│   ├── T1071.004-dns-high-entropy-beacon.yaml
│   ├── T1611-k8s-badpod-kata-admission.yaml
│   └── T1078-sshesame-honeypot-canary.yaml
└── stratus/
    ├── oci-iam-policy-canary.yaml
    ├── cloudflare-waf-unexempt-canary.yaml
    ├── keycloak-realm-client-canary.yaml
    └── openbao-unauthorized-secret-canary.yaml
```
