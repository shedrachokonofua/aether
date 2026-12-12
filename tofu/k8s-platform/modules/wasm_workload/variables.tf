variable "name" {
  description = "WorkloadDeployment (and optional RBAC) name."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,62}$", var.name))
    error_message = "name must be a valid DNS label (lowercase alphanumeric + hyphens, <= 63 chars)."
  }
}

variable "namespace" {
  description = "Namespace for the WorkloadDeployment (must match the target hostgroup's namespace)."
  type        = string
  default     = "wasmcloud-system"
}

variable "hostgroup" {
  description = "wasmCloud hostgroup label selector (hostgroup-ops carries EVENTS NATS mTLS + K8s CA)."
  type        = string
  default     = "ops"
}

variable "image" {
  description = "Digest-pinned OCI reference for the wasm32-wasip2 component (...@sha256:...)."
  type        = string

  validation {
    condition     = can(regex("@sha256:[0-9a-f]{64}$", var.image))
    error_message = "image must be pinned by immutable @sha256:<64-hex> digest."
  }
}

variable "image_pull_secret" {
  description = "imagePullSecret name in var.namespace (empty string omits imagePullSecret)."
  type        = string
  default     = "gitlab-registry"
}

variable "replicas" {
  description = "Number of component replicas scheduled across the target hostgroup."
  type        = number
  default     = 1

  validation {
    condition     = var.replicas >= 0 && floor(var.replicas) == var.replicas
    error_message = "replicas must be a non-negative integer."
  }
}

variable "deploy_policy" {
  description = "wasmCloud WorkloadDeployment rollout strategy."
  type        = string
  default     = "RollingUpdate"
}

variable "nats_binding" {
  description = "Optional named wasmcloud-nats plugin binding (e.g. 'events-rw'). Empty uses the hostgroup default read-only EVENTS binding."
  type        = string
  default     = ""
}

variable "jetstream_subscriptions" {
  description = "Declarative NATS JetStream push consumers bound to wasmcloud:nats/jetstream-handler@0.1.4. `group` (deliver_group + durable prefix) defaults to var.name."
  type = list(object({
    stream         = string
    subject        = string
    deliver_policy = optional(string, "new")
    group          = optional(string)
  }))
  default = []

  validation {
    condition = alltrue([
      for s in var.jetstream_subscriptions :
      !can(regex(">.+", s.subject))
    ])
    error_message = "In NATS subjects, '>' is only valid as the final token (use '*' for single-token wildcards)."
  }
}

variable "core_subscriptions" {
  description = "Optional core NATS subjects bound to wasmcloud:nats/core-handler@0.1.4."
  type        = list(string)
  default     = []
}

variable "kv_watches" {
  description = "Optional NATS KV watches bound to wasmcloud:nats/kv-handler@0.1.4."
  type        = list(string)
  default     = []
}

variable "nats_interfaces" {
  description = "Optional explicit list of wasmcloud:nats@0.1.4 interfaces; auto-derived from subscriptions/watches when null."
  type        = list(string)
  default     = null
}

variable "nats_publish" {
  description = "Include wasmcloud:nats/core (and jetstream) client interfaces for publishing events even without subscriptions."
  type        = bool
  default     = false
}

variable "ack_mode" {
  description = "JetStream ack mode ('auto' acks on Ok(()), naks on Err; 'explicit' requires component-driven ack)."
  type        = string
  default     = "auto"

  validation {
    condition     = contains(["auto", "explicit"], var.ack_mode)
    error_message = "ack_mode must be 'auto' or 'explicit'."
  }
}

variable "max_in_flight" {
  description = "Maximum concurrent unacked JetStream deliveries per replica."
  type        = number
  default     = 8
}

variable "nats_extra_config" {
  description = "Additional wasmcloud-nats hostInterface config keys (e.g. per-workload subject-allow narrowing)."
  type        = map(string)
  default     = {}
}

variable "allowed_hosts" {
  description = "Deny-by-default outbound HTTP host allowlist (kubernetes.default.svc is added automatically when K8s RBAC is enabled)."
  type        = list(string)
  default     = []
}

variable "http_outgoing" {
  description = "Attach wasi:http/outgoing-handler; defaults to true whenever allowed_hosts is non-empty."
  type        = bool
  default     = null
}

variable "http_incoming" {
  description = "Attach wasi:http/incoming-handler for HTTP triggers on the hostgroup."
  type        = bool
  default     = false
}

variable "env" {
  description = "Plaintext environment variables injected into the component."
  type        = map(string)
  default     = {}
}

variable "secret_from" {
  description = "Existing Kubernetes Secret names in var.namespace injected into component env."
  type        = list(string)
  default     = []
}

variable "config_from" {
  description = "Existing Kubernetes ConfigMap names in var.namespace injected into component env."
  type        = list(string)
  default     = []
}

variable "k8s_rbac_rules" {
  description = "Optional cluster-scoped RBAC rules. When non-empty, provisions a dedicated minimal ServiceAccount, ClusterRole, ClusterRoleBinding, and token Secret."
  type = list(object({
    api_groups     = list(string)
    resources      = list(string)
    verbs          = list(string)
    resource_names = optional(list(string), [])
  }))
  default = []
}

variable "k8s_namespaced_rbac" {
  description = "Optional namespace-scoped RBAC rules (keyed by target namespace). Provisions a dedicated ServiceAccount + per-namespace Role/RoleBinding + token Secret."
  type = map(list(object({
    api_groups     = list(string)
    resources      = list(string)
    verbs          = list(string)
    resource_names = optional(list(string), [])
  })))
  default = {}
}

variable "extra_labels" {
  description = "Additional Kubernetes labels merged onto all provisioned resources."
  type        = map(string)
  default     = {}
}
