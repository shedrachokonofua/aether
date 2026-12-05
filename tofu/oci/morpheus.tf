# =============================================================================
# Metatron — `morpheus` Stateless Outside-In Vantage (OCI ca-toronto-1)
# =============================================================================
# Stateless NixOS (aarch64-linux) vantage running beside `rama` (`aether-oci-a1`).
# Combined OCI A1 footprint: `rama` (1 OCPU / 4 GB) + `morpheus` (1 OCPU / 4 GB + zram)
# = 2 OCPU / 8 GB total ($0 under both Oracle's 2/12 cap and 4/24 ratecard).
#
# Cost boundary ($0 CAD):
#   API-verified 2026-12-04 on PAYG subscription 77150195:
#     - B93297: $0 up to 3,000 OCPU-hr/mo (4 OCPUs 24/7)
#     - B93298: $0 up to 18,000 GB-hr/mo   (24 GB 24/7)
#     - B88327: $0 up to 10 TB/mo egress
#     - Always-Free Object Storage: 20 GB Standard + Infrequent Access combined
#   `rama` (1 OCPU / 4 GB) + `morpheus` (1 OCPU / 4 GB + zram) = 2 OCPU / 8 GB total,
#   staying $0 CAD under BOTH Oracle's 2/12 cap (4 GB spare) and the 4/24 contract.
#
# Trust boundary:
#   - Isolated VCN (`10.20.1.0/24` + Oracle `/56` IPv6 GUA) — zero L2/L3 path to
#     `rama`'s VCN (`10.20.0.0/24`) or home WireGuard.
#   - Dedicated 0-inbound security list: ZERO TCP/UDP/ICMP ingress rules (IPv4 or IPv6).
#   - Zero SSH keys, zero WireGuard keys, zero home credentials on the host.
#   - Authenticates to OCI Object Storage strictly via Instance Principal
#     (Identity Domain Dynamic Resource Group pinned to this instance's OCID):
#       * `metatron-morpheus-in`  -> read-only  (signed scan/upgrade manifests)
#       * `metatron-morpheus-out` -> OBJECT_CREATE write-only (no read, no delete, no overwrite)

variable "morpheus_ocpus" {
  type        = number
  default     = 1
  description = "OCPUs for morpheus A1 Flex (1 default alongside rama's 1 OCPU = 2 OCPU total; upgradeable up to 3 within 4/24 contract)."

  validation {
    condition     = var.morpheus_ocpus >= 1 && var.morpheus_ocpus <= 3
    error_message = "morpheus_ocpus must be between 1 and 3 so rama (1) + morpheus stays within the 4 OCPU contract (1 keeps total at 2 OCPU)."
  }
}

variable "morpheus_memory_in_gbs" {
  type        = number
  default     = 4
  description = "RAM in GB for morpheus A1 Flex (4 default w/ zramSwap alongside rama's 4 GB = 8 GB total; upgradeable up to 20 within 4/24 contract)."

  validation {
    condition     = var.morpheus_memory_in_gbs >= 4 && var.morpheus_memory_in_gbs <= 20
    error_message = "morpheus_memory_in_gbs must be between 4 and 20 (4 keeps rama 4 GB + morpheus 4 GB = 8 GB total)."
  }
}

variable "morpheus_boot_volume_size_in_gbs" {
  type        = number
  default     = 50
  description = "Boot volume size in GB (50 GB OCI minimum; keeps total tenancy block storage well under the 200 GB free allowance)."

  validation {
    condition     = var.morpheus_boot_volume_size_in_gbs >= 50 && var.morpheus_boot_volume_size_in_gbs <= 100
    error_message = "morpheus_boot_volume_size_in_gbs must be between 50 and 100 GB."
  }
}

variable "morpheus_vcn_cidr" {
  type        = string
  default     = "10.20.1.0/24"
  description = "Dedicated isolated VCN CIDR for morpheus (distinct from rama's 10.20.0.0/24 and all estate/WG prefixes)."
}

variable "morpheus_image_id" {
  type        = string
  default     = ""
  description = "Optional custom NixOS aarch64 OCI image OCID built from nix/hosts/morpheus/. When empty, falls back to the latest Ubuntu 24.04 ARM image for initial image/console bootstrap."
}

variable "morpheus_in_bucket_name" {
  type        = string
  default     = "metatron-morpheus-in"
  description = "OCI Object Storage bucket holding signed manifests consumed read-only by morpheus."
}

variable "morpheus_out_bucket_name" {
  type        = string
  default     = "metatron-morpheus-out"
  description = "OCI Object Storage bucket receiving write-only (OBJECT_CREATE) sweep results from morpheus."
}

variable "morpheus_out_retention_days" {
  type        = number
  default     = 14
  description = "Auto-expire swept artifacts from metatron-morpheus-out after N days (Metatron Core ingests into ClickHouse/SeaweedFS promptly; keeps OCI bucket well under 20 GB Always-Free)."
}

# --- Isolated Network (0-inbound, dual-stack IPv4 + IPv6 egress-only) --------

resource "oci_core_vcn" "morpheus" {
  compartment_id = oci_identity_compartment.aether.id
  cidr_blocks    = [var.morpheus_vcn_cidr]
  is_ipv6enabled = true
  display_name   = "metatron-morpheus-vcn"
  dns_label      = "morpheus"
}

resource "oci_core_internet_gateway" "morpheus_igw" {
  compartment_id = oci_identity_compartment.aether.id
  vcn_id         = oci_core_vcn.morpheus.id
  display_name   = "metatron-morpheus-igw"
  enabled        = true
}

resource "oci_core_route_table" "morpheus" {
  compartment_id = oci_identity_compartment.aether.id
  vcn_id         = oci_core_vcn.morpheus.id
  display_name   = "metatron-morpheus-rt"

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.morpheus_igw.id
  }

  route_rules {
    destination       = "::/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.morpheus_igw.id
  }
}

# Dedicated 0-inbound security list: egress-only for both IPv4 and IPv6.
# Deliberately contains ZERO ingress_security_rules blocks (no SSH, no TCP,
# no UDP, no ICMP). Return traffic for outbound connections is permitted by
# OCI's stateful egress tracking only.
resource "oci_core_security_list" "morpheus_egress_only" {
  compartment_id = oci_identity_compartment.aether.id
  vcn_id         = oci_core_vcn.morpheus.id
  display_name   = "metatron-morpheus-egress-only-sl"

  egress_security_rules {
    destination      = "0.0.0.0/0"
    destination_type = "CIDR_BLOCK"
    protocol         = "all"
    stateless        = false
    description      = "IPv4 egress-only for outside-in probes and OCI API"
  }

  egress_security_rules {
    destination      = "::/0"
    destination_type = "CIDR_BLOCK"
    protocol         = "all"
    stateless        = false
    description      = "IPv6 egress-only for dual-stack outside-in probes"
  }
}

resource "oci_core_subnet" "morpheus" {
  compartment_id    = oci_identity_compartment.aether.id
  vcn_id            = oci_core_vcn.morpheus.id
  cidr_block        = var.morpheus_vcn_cidr
  ipv6cidr_block    = cidrsubnet(oci_core_vcn.morpheus.ipv6cidr_blocks[0], 8, 0)
  display_name      = "metatron-morpheus-subnet"
  dns_label         = "vantage"
  route_table_id    = oci_core_route_table.morpheus.id
  security_list_ids = [oci_core_security_list.morpheus_egress_only.id]
}

# --- Stateless Compute Instance (A1 Flex ARM64, zero SSH keys) ---------------

resource "oci_core_instance" "morpheus" {
  compartment_id      = oci_identity_compartment.aether.id
  availability_domain = local.ad
  display_name        = "metatron-morpheus"
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    ocpus         = var.morpheus_ocpus
    memory_in_gbs = var.morpheus_memory_in_gbs
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.morpheus.id
    display_name     = "morpheus-vnic"
    assign_public_ip = true
    assign_ipv6ip    = true
    hostname_label   = "morpheus"
  }

  source_details {
    source_type             = "image"
    source_id               = var.morpheus_image_id != "" ? var.morpheus_image_id : data.oci_core_images.ubuntu_arm.images[0].id
    boot_volume_size_in_gbs = var.morpheus_boot_volume_size_in_gbs
  }

  # Zero SSH authorized keys and zero home secrets in instance metadata.
  # Non-secret OCI bucket coordinates are exposed via IMDS custom metadata so
  # the stateless NixOS image stays decoupled from tenancy-specific names.
  metadata = {
    metatron_in_bucket  = oci_objectstorage_bucket.morpheus_in.name
    metatron_out_bucket = oci_objectstorage_bucket.morpheus_out.name
    metatron_namespace  = data.oci_objectstorage_namespace.aether.namespace
  }

  # Enforce IMDSv2 only (disable legacy v1 metadata endpoint).
  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  lifecycle {
    # Image bumps happen via signed nightly self-upgrade or explicit replace,
    # never unintended boot-volume replacement from upstream image drift.
    ignore_changes = [source_details[0].source_id]
  }
}

# --- Object Storage Buckets (separate In / Out trust boundary) ---------------

data "oci_objectstorage_namespace" "aether" {
  compartment_id = oci_identity_compartment.aether.id
}

# Signed scan & upgrade manifests written by Metatron Core (home) and read-only
# for morpheus. Versioning protects audit trail of manifest revisions.
resource "oci_objectstorage_bucket" "morpheus_in" {
  compartment_id = oci_identity_compartment.aether.id
  namespace      = data.oci_objectstorage_namespace.aether.namespace
  name           = var.morpheus_in_bucket_name
  access_type    = "NoPublicAccess"
  storage_tier   = "Standard"
  versioning     = "Enabled"
}

# Sweep and invariant results uploaded write-only (OBJECT_CREATE) by morpheus.
# Versioning + write-only IAM guarantees morpheus can neither read prior runs
# nor tamper with / delete previously uploaded evidence.
resource "oci_objectstorage_bucket" "morpheus_out" {
  compartment_id = oci_identity_compartment.aether.id
  namespace      = data.oci_objectstorage_namespace.aether.namespace
  name           = var.morpheus_out_bucket_name
  access_type    = "NoPublicAccess"
  storage_tier   = "Standard"
  versioning     = "Enabled"
}

resource "oci_objectstorage_object_lifecycle_policy" "morpheus_out_retention" {
  depends_on = [oci_identity_policy.morpheus_buckets]
  namespace  = data.oci_objectstorage_namespace.aether.namespace
  bucket     = oci_objectstorage_bucket.morpheus_out.name

  rules {
    action      = "DELETE"
    is_enabled  = true
    name        = "expire-ingested-sweep-artifacts"
    target      = "objects"
    time_amount = tostring(var.morpheus_out_retention_days)
    time_unit   = "DAYS"
  }

  rules {
    action      = "DELETE"
    is_enabled  = true
    name        = "expire-previous-object-versions"
    target      = "previous-object-versions"
    time_amount = tostring(var.morpheus_out_retention_days)
    time_unit   = "DAYS"
  }
}

# --- Instance Principal Dynamic Group + Least-Privilege IAM Policy -----------
# This tenancy uses OCI Identity Domains (`Default`, see federation.tf).
# Pin the Dynamic Resource Group strictly to the single morpheus instance OCID.

resource "oci_identity_domains_dynamic_resource_group" "morpheus" {
  idcs_endpoint = local.oci_domain_url
  schemas       = ["urn:ietf:params:scim:schemas:oracle:idcs:DynamicResourceGroup"]
  display_name  = "metatron-morpheus"
  description   = "Stateless Metatron OCI outside-in vantage (pinned strictly to morpheus instance OCID)"
  matching_rule = "ALL {instance.id = '${oci_core_instance.morpheus.id}'}"

  lifecycle {
    ignore_changes = [schemas]
  }
}

# Least-privilege bucket boundary:
#   - In bucket  : read objects + inspect bucket ONLY (zero write/delete)
#   - Out bucket : OBJECT_CREATE ONLY (zero read, zero inspect, zero overwrite, zero delete)
#   - Zero tenancy-wide grants, zero home credentials.
resource "oci_identity_policy" "morpheus_buckets" {
  compartment_id = oci_identity_compartment.aether.id
  name           = "metatron-morpheus-buckets"
  description    = "Least-privilege Object Storage access for morpheus: read-only In bucket, OBJECT_CREATE write-only Out bucket"

  statements = [
    "Allow dynamic-group 'Default'/'${oci_identity_domains_dynamic_resource_group.morpheus.display_name}' to inspect buckets in compartment id ${oci_identity_compartment.aether.id} where target.bucket.name='${oci_objectstorage_bucket.morpheus_in.name}'",
    "Allow dynamic-group 'Default'/'${oci_identity_domains_dynamic_resource_group.morpheus.display_name}' to read objects in compartment id ${oci_identity_compartment.aether.id} where target.bucket.name='${oci_objectstorage_bucket.morpheus_in.name}'",
    "Allow dynamic-group 'Default'/'${oci_identity_domains_dynamic_resource_group.morpheus.display_name}' to manage objects in compartment id ${oci_identity_compartment.aether.id} where all {target.bucket.name='${oci_objectstorage_bucket.morpheus_out.name}', request.permission='OBJECT_CREATE'}",
    "Allow service objectstorage-ca-toronto-1 to manage object-family in compartment id ${oci_identity_compartment.aether.id} where target.bucket.name='${oci_objectstorage_bucket.morpheus_out.name}'",
  ]
}

# --- Outputs (re-exported at root tofu/outputs.tf) ---------------------------

output "morpheus_public_ip" {
  value       = oci_core_instance.morpheus.public_ip
  description = "Public IPv4 address of the stateless morpheus OCI vantage"
}

output "morpheus_instance_id" {
  value       = oci_core_instance.morpheus.id
  description = "OCID of the morpheus OCI instance (pinned in the dynamic resource group)"
}

output "morpheus_in_bucket" {
  value       = oci_objectstorage_bucket.morpheus_in.name
  description = "OCI Object Storage bucket for signed manifests (read-only by morpheus)"
}

output "morpheus_out_bucket" {
  value       = oci_objectstorage_bucket.morpheus_out.name
  description = "OCI Object Storage bucket for sweep outputs (OBJECT_CREATE write-only by morpheus)"
}

output "morpheus_object_storage_namespace" {
  value       = data.oci_objectstorage_namespace.aether.namespace
  description = "OCI Object Storage namespace hosting the morpheus In/Out buckets"
}
