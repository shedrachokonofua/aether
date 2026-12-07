# Offsite Oracle Cloud (ca-toronto-1) estate resources.
#
# Parity with tofu/google/: tls key + local_file into secrets/, provider-prefixed
# outputs consumed via tf_outputs in the ansible inventory.
#
# Auth is keyless: the root provider uses OCI session-token (`auth = "SecurityToken"`,
# profile oci-aether). `task login` mints it via Keycloak->UPST token-exchange
# (federation.tf); `oci session authenticate` is only the one-time bootstrap for the
# first-ever apply. No static API signing key is committed.
#
# Boxes:
#   aether-adguard-secondary  VM.Standard.E2.1.Micro (x86, Always-Free)  -> offsite AdGuard
#   aether-oci-a1             VM.Standard.A1.Flex 1 OCPU / 4 GB (ARM, Always-Free) -> offsite DNS/workhorse (rama)
#   metatron-morpheus         VM.Standard.A1.Flex 1 OCPU / 4 GB (ARM, Always-Free + zramSwap) -> stateless outside-in vantage (morpheus.tf)
#                             Combined total: 2 OCPU / 8 GB — strictly inside Oracle's 2/12
#                             policy cap (4 GB spare) and the 4/24 ratecard on PAYG subscription
#                             77150195 (B93297 = 3,000 OCPU-hr, B93298 = 18,000 GB-hr, B88327 = 10 TB).
#
# Network exposure: the security list admits only UDP/51820, the home router's direct
# WireGuard tunnel (2026-12-07); SSH runs over WireGuard since 2026-12-07, and rama dials
# out to link for the hub tunnel. :53 and
# service ports are filtered at the host firewall on the wg interface, NOT here — an OCI
# security list only sees the outer VCN packet, never the tunneled inner traffic.

terraform {
  required_providers {
    oci   = { source = "oracle/oci" }
    tls   = { source = "hashicorp/tls" }
    local = { source = "hashicorp/local" }
  }
}

variable "tenancy_ocid" {
  type        = string
  description = "OCI tenancy OCID (compartment parent). Not secret."
}

variable "compartment_name" {
  type    = string
  default = "aether"
}

variable "vcn_cidr" {
  type        = string
  default     = "10.20.0.0/24"
  description = "OCI-internal VCN CIDR; kept distinct from all estate/WG prefixes."
}

resource "oci_identity_compartment" "aether" {
  compartment_id = var.tenancy_ocid
  name           = var.compartment_name
  description    = "Aether offsite estate resources"
  enable_delete  = true
}

data "oci_identity_availability_domains" "ads" {
  compartment_id = var.tenancy_ocid
}

locals {
  ad = data.oci_identity_availability_domains.ads.availability_domains[0].name
}

# --- Network -----------------------------------------------------------------
resource "oci_core_vcn" "aether" {
  compartment_id = oci_identity_compartment.aether.id
  cidr_blocks    = [var.vcn_cidr]
  display_name   = "aether-vcn"
  dns_label      = "aether"
}

resource "oci_core_internet_gateway" "igw" {
  compartment_id = oci_identity_compartment.aether.id
  vcn_id         = oci_core_vcn.aether.id
  display_name   = "aether-igw"
}

resource "oci_core_route_table" "public" {
  compartment_id = oci_identity_compartment.aether.id
  vcn_id         = oci_core_vcn.aether.id
  display_name   = "aether-public-rt"
  route_rules {
    destination       = "0.0.0.0/0"
    network_entity_id = oci_core_internet_gateway.igw.id
  }
}

resource "oci_core_security_list" "public" {
  compartment_id = oci_identity_compartment.aether.id
  vcn_id         = oci_core_vcn.aether.id
  display_name   = "aether-public-sl"

  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }

  # The home router dials rama's direct WireGuard tunnel (wg-home,
  # ansible/playbooks/oci_dns_stack/site.yml). Home's address changes, so any
  # source: WireGuard answers nothing without a valid key.
  ingress_security_rules {
    source      = "0.0.0.0/0"
    protocol    = "17"
    stateless   = false
    description = "Home router WireGuard (direct tunnel)"
    udp_options {
      min = 51820
      max = 51820
    }
  }

  # No other ingress. rama dials out to link for WireGuard (stateful egress
  # lets the replies in) and is managed over it: ssh ubuntu@10.3.0.10 from the
  # Personal VLAN. Break-glass when WireGuard is down: add a TCP/22 ingress
  # rule for your /32 to this list in the OCI console or CLI, SSH to the
  # public IP with secrets/oci_a1_private_key.pem (AETHER_RAMA_HOST=<public IP>
  # for Ansible); the next tofu apply removes it.
}

resource "oci_core_subnet" "public" {
  compartment_id    = oci_identity_compartment.aether.id
  vcn_id            = oci_core_vcn.aether.id
  cidr_block        = var.vcn_cidr
  display_name      = "aether-public-subnet"
  route_table_id    = oci_core_route_table.public.id
  security_list_ids = [oci_core_security_list.public.id]
  dns_label         = "public"
}

# --- Images (latest Canonical Ubuntu 24.04 per shape/arch; avoids stale OCIDs) ---
data "oci_core_images" "ubuntu_arm" {
  compartment_id           = var.tenancy_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = "VM.Standard.A1.Flex"
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

# --- SSH keys (mirror tofu/google/uptime-monitor.tf) -------------------------
resource "tls_private_key" "a1" {
  algorithm = "ED25519"
}

resource "local_file" "a1_private_key" {
  content         = tls_private_key.a1.private_key_openssh
  filename        = "${path.module}/../../secrets/oci_a1_private_key.pem"
  file_permission = "0600"
}

# --- Instances ---------------------------------------------------------------
resource "oci_core_instance" "a1" {
  compartment_id      = oci_identity_compartment.aether.id
  availability_domain = local.ad
  display_name        = "aether-oci-a1"
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    # Split cleanly inside the 2 OCPU / 12 GB cap: rama 1/4 + morpheus 1/4 = 2/8 total
    # (4 GB spare under Oracle's 2/12 cap and well inside the 4/24 ratecard on sub 77150195).
    ocpus         = 1
    memory_in_gbs = 4
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.public.id
    assign_public_ip = true
    hostname_label   = "oci-a1"
  }

  source_details {
    source_type = "image"
    source_id   = data.oci_core_images.ubuntu_arm.images[0].id
  }

  metadata = {
    ssh_authorized_keys = tls_private_key.a1.public_key_openssh
  }

  lifecycle {
    # The data source selects the newest image for fresh instances. Changing an
    # existing instance's source replaces its boot volume, so OS upgrades must
    # remain an explicit operation rather than ordinary plan drift.
    ignore_changes = [source_details[0].source_id]
  }
}

# --- Outputs (re-exported at root via outputs.tf, consumed by inventory) -----
output "a1_ip" {
  value       = oci_core_instance.a1.public_ip
  description = "Public IP of the offsite A1 workhorse"
}

output "a1_public_key" {
  value = tls_private_key.a1.public_key_openssh
}

output "a1_private_key" {
  value     = tls_private_key.a1.private_key_openssh
  sensitive = true
}
