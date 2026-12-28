# =============================================================================
# Tetragon TracingPolicies — runtime security baseline (OBSERVE-ONLY)
# =============================================================================
# All policies use matchActions: Post only — nothing is killed or blocked. They
# emit process_kprobe events to the existing stdout->Loki/Prometheus pipeline.
#
# Scope note: Tetragon's eBPF runs in the HOST kernel, so it cannot see inside
# Kata-isolated pods (guest VM, separate kernel). Today only the `infra`
# namespace runs Kata; the untrusted tiers scoped below (Coder, GitLab CI,
# vcluster, colony sandboxes) are runc and fully visible.
#
# Phase 2 (not yet enabled): external egress + interpreter-exec policies (noisy
# for AI-agent workloads) and selective enforcement (Sigkill/Override) on the
# runc tier — Override additionally requires CONFIG_BPF_KPROBE_OVERRIDE, which
# must be verified on the Talos kernel first.
#
# Schema verified against Tetragon v1.7/v1.8 via `kubectl apply --dry-run=server`.

locals {
  # Untrusted, runc-based (Tetragon-visible) namespaces for tighter scoping.
  tetragon_untrusted_namespaces = [
    "coder",
    "gitlab-runner",
    "vc-seven30",
    "colony-sandboxes",
    "colony-sandboxes-dev",
  ]

  # Metatron vNext Layer-2 eBPF IAST pentest oracles (observe-only).
  # Scoped to runc app workload namespaces (non-host pidns, excluding container
  # runtime /usr/bin/runc and system/observability/CI namespaces) so blind RCE,
  # LFI, and SSRF probes emit kernel-verified events to otel.otel_logs without
  # killing pods or flooding ClickHouse/Loki.
  tetragon_enable_pentest_iast = true

  tetragon_pentest_iast_excluded_namespaces = [
    "kube-system",
    "cilium-secrets",
    "tetragon",
    "observability",
    "kubescape",
    "gitlab-runner",
  ]

  # The container runtime itself joins namespaces and changes credentials while
  # starting or exec'ing into every container. With podSelector scoping those
  # runc steps are attributed to the target pod, so over 2026-09-17..24 all
  # ~557k setns/commit_creds events in the untrusted policies were
  # /usr/bin/runc (CI job starts and exec probes), which kept "Tetragon
  # Untrusted Activity" firing permanently. Excluded on those two hooks only.
  tetragon_container_runtime_binaries = ["/usr/bin/runc"]
}

# F. Kernel module load from any pod (non-host pidns) — near-zero false positives.
resource "kubectl_manifest" "tetragon_kernel_module_load" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-kernel-module-load" }
    spec = {
      kprobes = [
        {
          call      = "security_kernel_module_request"
          syscall   = false
          return    = true
          message   = "Automatic kernel module load requested by a pod"
          tags      = ["security.kernel-module"]
          args      = [{ index = 0, type = "string" }]
          returnArg = { index = 0, type = "int" }
          selectors = [{
            matchArgs       = [{ index = 0, operator = "NotPrefix", values = ["net-pf-"] }]
            matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
            matchActions    = [{ action = "Post" }]
          }]
        },
        {
          call      = "security_kernel_read_file"
          syscall   = false
          return    = true
          message   = "Explicit kernel module load (finit_module) by a pod"
          tags      = ["security.kernel-module"]
          args      = [{ index = 0, type = "file" }, { index = 1, type = "int" }]
          returnArg = { index = 0, type = "int" }
          selectors = [{
            matchArgs       = [{ index = 1, operator = "Equal", values = ["2"] }]
            matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
            matchActions    = [{ action = "Post" }]
          }]
        },
      ]
    }
  })
}

# D. Unprivileged user-namespace creation (container-escape primitive) — clean signal.
resource "kubectl_manifest" "tetragon_unprivileged_userns" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-unprivileged-userns-create" }
    spec = {
      kprobes = [{
        call    = "create_user_ns"
        syscall = false
        message = "Unprivileged user namespace created"
        tags    = ["security.container-escape"]
        args    = [{ index = 0, type = "nop" }]
        selectors = [{
          matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
          matchCapabilities = [{
            type                  = "Effective"
            operator              = "NotIn"
            isNamespaceCapability = false
            values                = ["CAP_SYS_ADMIN"]
          }]
          matchActions = [{ action = "Post" }]
        }]
      }]
    }
  })
}

# B. Connection attempts to a container-runtime socket from non-hostPID pods,
# cluster-wide. security_socket_connect runs before the protocol connect, so an
# event is an attempt. It can be an attempt that failed. The 30s rate limit and
# export loss can lower the observed count.
#
# Matching compares the exact pathname that the caller passes: each runtime path
# below, bare or under /host or /hostfs (common names for a host-root mount).
# It does not resolve mounts or symlinks, so a match does not prove that the
# destination is the host socket. Not covered: relative or non-canonical
# spellings, other mount prefixes, abstract sockets, and already-connected
# descriptors passed into the pod. A caller can leave the terminating NUL out of
# the address length. Exact matching then relies on the byte after the path
# being zero in kernel memory, which is not verified for the Talos kernel.
resource "kubectl_manifest" "tetragon_host_runtime_socket" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-host-runtime-socket-access" }
    spec = {
      kprobes = [{
        call    = "security_socket_connect"
        syscall = false
        message = "Pod attempted to connect to a container-runtime socket path"
        tags    = ["security.container-escape"]
        args    = [{ index = 1, type = "sockaddr_un" }]
        selectors = [{
          # Both filters must match (AND).
          matchArgs = [
            {
              index    = 1
              operator = "Family"
              values   = ["AF_UNIX"]
            },
            {
              index    = 1
              operator = "Equal"
              values = [for pair in setproduct(["", "/host", "/hostfs"], [
                "/run/containerd/containerd.sock",
                "/var/run/containerd/containerd.sock",
                "/run/docker.sock",
                "/var/run/docker.sock",
                "/run/crio/crio.sock",
                "/var/run/crio/crio.sock",
              ]) : join("", pair)]
            },
          ]
          matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
          matchActions    = [{ action = "Post", rateLimit = "30s" }]
        }]
      }]
    }
  })
}

# A. Sensitive-file / SA-token access — scoped to untrusted runc namespaces, rate-limited.
resource "kubectl_manifest" "tetragon_sensitive_file_access" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-sensitive-file-access" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "In"
          values   = local.tetragon_untrusted_namespaces
        }]
      }
      kprobes = [{
        call      = "security_file_permission"
        syscall   = false
        return    = true
        message   = "Sensitive file access in untrusted workload"
        tags      = ["security.sensitive-files"]
        args      = [{ index = 0, type = "file" }, { index = 1, type = "int" }]
        returnArg = { index = 0, type = "int" }
        selectors = [{
          matchArgs = [{
            index    = 0
            operator = "Prefix"
            values = [
              "/etc/shadow",
              "/etc/sudoers",
              "/etc/ssh/",
              "/root/.ssh/",
              "/root/.kube/config",
            ]
          }]
          matchActions = [{ action = "Post", rateLimit = "1m" }]
        }]
      }]
    }
  })
}

# C. Privilege escalation (setuid root + sensitive capability gain) — scoped untrusted.
resource "kubectl_manifest" "tetragon_privilege_escalation" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-privilege-escalation" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "In"
          values   = local.tetragon_untrusted_namespaces
        }]
      }
      kprobes = [
        {
          call    = "sys_setuid"
          syscall = true
          message = "setuid(0) - escalation to root"
          tags    = ["security.privilege-escalation"]
          args    = [{ index = 0, type = "int" }]
          selectors = [{
            matchArgs    = [{ index = 0, operator = "Equal", values = ["0"] }]
            matchActions = [{ action = "Post", rateLimit = "1m" }]
          }]
        },
        {
          call    = "commit_creds"
          syscall = false
          message = "Process gained sensitive effective capability"
          tags    = ["security.privilege-escalation"]
          args    = [{ index = 0, type = "cred" }]
          selectors = [{
            matchBinaries = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchCapabilityChanges = [{
              type                  = "Effective"
              operator              = "In"
              isNamespaceCapability = false
              # CAP_DAC_OVERRIDE omitted: not recognized by Tetragon v1.7's capability parser.
              values = ["CAP_SYS_ADMIN", "CAP_SETUID", "CAP_SYS_PTRACE"]
            }]
            matchActions = [{ action = "Post", rateLimit = "1m" }]
          }]
        },
      ]
    }
  })
}

# E. Mount / pivot_root / setns — namespace & mount manipulation, scoped untrusted.
resource "kubectl_manifest" "tetragon_mount_namespace_ops" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-mount-namespace-ops" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "In"
          values   = local.tetragon_untrusted_namespaces
        }]
      }
      kprobes = [
        {
          call      = "sys_mount"
          syscall   = true
          message   = "mount() in untrusted workload"
          tags      = ["security.namespace-ops"]
          args      = [{ index = 0, type = "string" }, { index = 1, type = "string" }]
          selectors = [{ matchActions = [{ action = "Post", rateLimit = "30s" }] }]
        },
        {
          call      = "sys_pivot_root"
          syscall   = true
          message   = "pivot_root() in untrusted workload"
          tags      = ["security.namespace-ops"]
          args      = [{ index = 0, type = "string" }, { index = 1, type = "string" }]
          selectors = [{ matchActions = [{ action = "Post" }] }]
        },
        {
          call    = "sys_setns"
          syscall = true
          message = "setns() - joining a namespace"
          tags    = ["security.namespace-ops"]
          args    = [{ index = 0, type = "int" }, { index = 1, type = "int" }]
          selectors = [{
            matchBinaries = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchActions  = [{ action = "Post" }]
          }]
        },
      ]
    }
  })
}

# =============================================================================
# Metatron vNext — Layer-2 eBPF IAST Pentest Proof Oracles (OBSERVE-ONLY)
# =============================================================================
# All three policies use matchActions: Post only with per-process rate limiting
# and exclude /usr/bin/runc, host pidns, and system/observability/CI namespaces.
# Note: Tetragon observes runc pods on the host kernel (Kata guest kernels are
# isolated VMs). Events flow through tetragon export-stdout -> otel.otel_logs.

# G. Blind RCE / CMDi oracle — unexpected shell, recon, or network binaries
# spawned inside app workload pods.
resource "kubectl_manifest" "tetragon_pentest_execve_oracle" {
  count      = local.tetragon_enable_pentest_iast ? 1 : 0
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-pentest-execve-oracle" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "NotIn"
          values   = local.tetragon_pentest_iast_excluded_namespaces
        }]
      }
      kprobes = [{
        call      = "security_bprm_check"
        syscall   = false
        return    = true
        message   = "Unexpected shell, recon, or network binary executed in app workload pod"
        tags      = ["metatron.iast", "metatron.iast.execve"]
        args      = [{ index = 0, type = "linux_binprm" }]
        returnArg = { index = 0, type = "int" }
        selectors = [{
          matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
          matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
          matchArgs = [{
            index    = 0
            operator = "Equal"
            values = [
              "/bin/sh",
              "/bin/bash",
              "/usr/bin/sh",
              "/usr/bin/bash",
              "/usr/bin/curl",
              "/usr/bin/wget",
              "/usr/bin/nc",
              "/bin/nc",
              "/usr/bin/id",
              "/usr/bin/python3",
            ]
          }]
          matchActions = [{ action = "Post", rateLimit = "30s", rateLimitScope = "process" }]
        }]
      }]
    }
  })
}

# H. Blind LFI / path-traversal oracle — sensitive or canary file reads in app
# workload pods (MAY_READ = 0x04). Includes Prefix on the serviceaccount dir to
# cover Kubernetes projected-volume symlink resolution (token -> ..data/token ->
# ..<timestamp>/token) and Postfix on /environ for /proc/self/environ -> /proc/<pid>/environ.
resource "kubectl_manifest" "tetragon_pentest_file_oracle" {
  count      = local.tetragon_enable_pentest_iast ? 1 : 0
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-pentest-file-oracle" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "NotIn"
          values   = local.tetragon_pentest_iast_excluded_namespaces
        }]
      }
      kprobes = [{
        call      = "security_file_permission"
        syscall   = false
        return    = true
        message   = "Sensitive or canary file read in app workload pod"
        tags      = ["metatron.iast", "metatron.iast.file"]
        args      = [{ index = 0, type = "file" }, { index = 1, type = "int" }]
        returnArg = { index = 0, type = "int" }
        selectors = [
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
            matchArgs = [
              {
                index    = 0
                operator = "Prefix"
                values = [
                  "/etc/passwd",
                  "/proc/self/environ",
                  "/var/run/secrets/kubernetes.io/serviceaccount/",
                  "/run/secrets/kubernetes.io/serviceaccount/",
                  "/tmp/.metatron-canary",
                ]
              },
              {
                index    = 1
                operator = "Equal"
                values   = ["4"]
              },
            ]
            matchActions = [{ action = "Post", rateLimit = "30s", rateLimitScope = "process" }]
          },
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
            matchArgs = [
              {
                index    = 0
                operator = "Postfix"
                values   = ["/environ"]
              },
              {
                index    = 1
                operator = "Equal"
                values   = ["4"]
              },
            ]
            matchActions = [{ action = "Post", rateLimit = "30s", rateLimitScope = "process" }]
          },
        ]
      }]
    }
  })
}

# I. Kernel SSRF & DNS-rebinding TOCTOU oracle — TCP connections from app pods
# to link-local metadata (169.254.169.254) or sensitive cluster control ports
# (8200 OpenBao, 6443 K8s API, 8123/9000 ClickHouse). Hooks tcp_connect(sk),
# where sk_daddr/sk_dport are already populated for both IPv4 and IPv6.
resource "kubectl_manifest" "tetragon_pentest_ssrf_connect_oracle" {
  count      = local.tetragon_enable_pentest_iast ? 1 : 0
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-pentest-ssrf-connect-oracle" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "NotIn"
          values   = local.tetragon_pentest_iast_excluded_namespaces
        }]
      }
      kprobes = [{
        call    = "tcp_connect"
        syscall = false
        return  = false
        message = "Kernel TCP connect to metadata service or sensitive cluster control port"
        tags    = ["metatron.iast", "metatron.iast.ssrf"]
        args    = [{ index = 0, type = "sock" }]
        selectors = [
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
            matchArgs = [{
              index    = 0
              operator = "DAddr"
              values   = ["169.254.169.254"]
            }]
            matchActions = [{ action = "Post", rateLimit = "30s", rateLimitScope = "process" }]
          },
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "NotIn", values = ["host_ns"] }]
            matchArgs = [{
              index    = 0
              operator = "DPort"
              values   = ["8200", "6443", "8123", "9000"]
            }]
            matchActions = [{ action = "Post", rateLimit = "30s", rateLimitScope = "process" }]
          },
        ]
      }]
    }
  })
}

# Owner-approved 24-hour count-only trial (intent 259) for hostPID pods in the
# storage and GPU namespaces. NoPost: no records or alerts, only selector hit
# counters. A follow-up change removes these three policies.
resource "kubectl_manifest" "tetragon_hostpid_trial_execve" {
  count      = local.tetragon_enable_pentest_iast ? 1 : 0
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-hostpid-trial-execve" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "In"
          values   = ["ceph-csi-cephfs", "system", "gpu-system"]
        }]
      }
      kprobes = [{
        call      = "security_bprm_check"
        syscall   = false
        return    = true
        message   = "Unexpected shell, recon, or network binary executed in app workload pod"
        tags      = ["metatron.iast", "metatron.iast.execve"]
        args      = [{ index = 0, type = "linux_binprm" }]
        returnArg = { index = 0, type = "int" }
        selectors = [{
          matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
          matchNamespaces = [{ namespace = "Pid", operator = "In", values = ["host_ns"] }]
          matchArgs = [{
            index    = 0
            operator = "Equal"
            values = [
              "/bin/sh",
              "/bin/bash",
              "/usr/bin/sh",
              "/usr/bin/bash",
              "/usr/bin/curl",
              "/usr/bin/wget",
              "/usr/bin/nc",
              "/bin/nc",
              "/usr/bin/id",
              "/usr/bin/python3",
            ]
          }]
          matchActions = [{ action = "NoPost" }]
        }]
      }]
    }
  })
}

resource "kubectl_manifest" "tetragon_hostpid_trial_file" {
  count      = local.tetragon_enable_pentest_iast ? 1 : 0
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-hostpid-trial-file" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "In"
          values   = ["ceph-csi-cephfs", "system", "gpu-system"]
        }]
      }
      kprobes = [{
        call      = "security_file_permission"
        syscall   = false
        return    = true
        message   = "Sensitive or canary file read in app workload pod"
        tags      = ["metatron.iast", "metatron.iast.file"]
        args      = [{ index = 0, type = "file" }, { index = 1, type = "int" }]
        returnArg = { index = 0, type = "int" }
        selectors = [
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "In", values = ["host_ns"] }]
            matchArgs = [
              {
                index    = 0
                operator = "Prefix"
                values = [
                  "/etc/passwd",
                  "/proc/self/environ",
                  "/var/run/secrets/kubernetes.io/serviceaccount/",
                  "/run/secrets/kubernetes.io/serviceaccount/",
                  "/tmp/.metatron-canary",
                ]
              },
              {
                index    = 1
                operator = "Equal"
                values   = ["4"]
              },
            ]
            matchActions = [{ action = "NoPost" }]
          },
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "In", values = ["host_ns"] }]
            matchArgs = [
              {
                index    = 0
                operator = "Postfix"
                values   = ["/environ"]
              },
              {
                index    = 1
                operator = "Equal"
                values   = ["4"]
              },
            ]
            matchActions = [{ action = "NoPost" }]
          },
        ]
      }]
    }
  })
}

resource "kubectl_manifest" "tetragon_hostpid_trial_connect" {
  count      = local.tetragon_enable_pentest_iast ? 1 : 0
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-hostpid-trial-connect" }
    spec = {
      podSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "In"
          values   = ["ceph-csi-cephfs", "system", "gpu-system"]
        }]
      }
      kprobes = [{
        call    = "tcp_connect"
        syscall = false
        return  = false
        message = "Kernel TCP connect to metadata service or sensitive cluster control port"
        tags    = ["metatron.iast", "metatron.iast.ssrf"]
        args    = [{ index = 0, type = "sock" }]
        selectors = [
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "In", values = ["host_ns"] }]
            matchArgs = [{
              index    = 0
              operator = "DAddr"
              values   = ["169.254.169.254"]
            }]
            matchActions = [{ action = "NoPost" }]
          },
          {
            matchBinaries   = [{ operator = "NotIn", values = local.tetragon_container_runtime_binaries }]
            matchNamespaces = [{ namespace = "Pid", operator = "In", values = ["host_ns"] }]
            matchArgs = [{
              index    = 0
              operator = "DPort"
              values   = ["8200", "6443", "8123", "9000"]
            }]
            matchActions = [{ action = "NoPost" }]
          },
        ]
      }]
    }
  })
}

# =============================================================================
# 24-hour node-only NoPost trial (temporary)
# =============================================================================
# Counts node program starts that two rules would match if enforced. Unlike the
# policies above, NoPost exports no events and nothing is blocked. The only
# signal is tetragon_tracingpolicy_selector_actions_total, per selector index, so
# selector order is part of the measurement. An empty hostSelector limits both
# policies to host processes. Remove both resources when the window ends.

resource "kubectl_manifest" "tetragon_node_trial_writable_exec" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-node-trial-writable-exec" }
    spec = {
      hostSelector = {}
      kprobes = [{
        call    = "security_bprm_check"
        syscall = false
        return  = false
        args    = [{ index = 0, type = "linux_binprm" }]
        selectors = [
          for dir in ["/tmp/", "/var/tmp/", "/dev/shm/"] : {
            matchArgs    = [{ index = 0, operator = "Prefix", values = [dir] }]
            matchActions = [{ action = "NoPost" }]
          }
        ]
      }]
    }
  })
}

# Equal, not Prefix: Prefix /usr/bin/sh also matches /usr/bin/sha256sum.
resource "kubectl_manifest" "tetragon_node_trial_listed_exec" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata   = { name = "tetragon-node-trial-listed-exec" }
    spec = {
      hostSelector = {}
      kprobes = [{
        call    = "security_bprm_check"
        syscall = false
        return  = false
        args    = [{ index = 0, type = "linux_binprm" }]
        selectors = [
          # Selector 0: shells.
          {
            matchArgs = [{
              index    = 0
              operator = "Equal"
              values   = ["/bin/sh", "/bin/bash", "/usr/bin/sh", "/usr/bin/bash"]
            }]
            matchActions = [{ action = "NoPost" }]
          },
          # Selector 1: listed tools.
          {
            matchArgs = [{
              index    = 0
              operator = "Equal"
              values   = ["/usr/bin/curl", "/usr/bin/wget", "/usr/bin/nc", "/bin/nc", "/usr/bin/id", "/usr/bin/python3"]
            }]
            matchActions = [{ action = "NoPost" }]
          },
        ]
      }]
    }
  })
}
