# =============================================================================
# Downloaded Images (managed by Terraform)
# =============================================================================

resource "proxmox_virtual_environment_download_file" "oracle_fedora_image" {
  content_type        = "iso"
  datastore_id        = "local"
  node_name           = "oracle"
  url                 = "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
  file_name           = "fedora-41.qcow2.img"
  overwrite_unmanaged = true
}

resource "proxmox_virtual_environment_download_file" "niobe_fedora_image" {
  content_type        = "iso"
  datastore_id        = "local"
  node_name           = "niobe"
  url                 = "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
  file_name           = "fedora-41.qcow2.img"
  overwrite_unmanaged = true
}

resource "proxmox_virtual_environment_download_file" "neo_fedora_image" {
  content_type        = "iso"
  datastore_id        = "local"
  node_name           = "neo"
  url                 = "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
  file_name           = "fedora-41.qcow2.img"
  overwrite_unmanaged = true
}

resource "proxmox_virtual_environment_download_file" "fedora_image" {
  content_type        = "iso"
  datastore_id        = "cephfs"
  node_name           = "smith"
  url                 = "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
  file_name           = "fedora-41.qcow2.img"
  overwrite_unmanaged = true
}

# Commented out - file already exists, URL is stale (404)
# resource "proxmox_virtual_environment_download_file" "debian_lxc_template" {
#   content_type = "vztmpl"
#   datastore_id = "cephfs"
#   node_name    = "smith"
#   url          = "http://download.proxmox.com/images/system/debian-12-standard_12.7-1_amd64.tar.zst"
#   file_name    = "debian-12.tar.zst"
# }

resource "proxmox_virtual_environment_download_file" "fedora_lxc_template" {
  content_type        = "vztmpl"
  datastore_id        = "cephfs"
  node_name           = "smith"
  url                 = "http://download.proxmox.com/images/system/fedora-41-default_20241118_amd64.tar.xz"
  file_name           = "fedora-41.tar.xz"
  overwrite_unmanaged = true
}

# =============================================================================
# NixOS Images (built & uploaded via Taskfile, not downloaded)
# =============================================================================
# Build: task nix:build-vm-image && task nix:upload-vm-image
#        task nix:build-lxc-image && task nix:upload-lxc-image

locals {
  nixos_vm_image  = "cephfs:iso/nixos-base-vm.qcow2.img"
  nixos_lxc_image = "cephfs:vztmpl/nixos-base-lxc.tar.xz"
}

# =============================================================================
# Talos Linux Images
# =============================================================================
# Nocloud image from Talos Image Factory with QEMU guest agent extension
# Schematic ID includes: siderolabs/qemu-guest-agent

locals {
  # Talos 1.14 stopped publishing ghcr.io/siderolabs/installer; installers
  # come from the Image Factory as metal-installer (talos_cluster.tf).
  talos_version      = "v1.15.0"
  talos_rpi_version  = "v1.15.0"
  talos_rpi5_version = "v1.15.0"
  # Boot media for first install / reinstall only (VMs boot from virtio0).
  # Kept separate so bumping the installed version doesn't swap the cdrom of
  # running VMs; nodes upgrade in place via `talosctl upgrade`.
  talos_iso_version = "v1.13.2"

  # Standard schematic: qemu-guest-agent + kata-containers + gVisor +
  # binfmt-misc + lldpd (stargz-snapshotter dropped in v1.15.0 because it
  # switches containerd's snapshotter from overlayfs to stargz on boot and
  # breaks existing cached images when discard_unpacked_layers = true).
  # Sandbox runtimes are for amd64 only; Pi nodes excluded due to GICv2 / ARM
  # validation gaps.
  talos_schematic = "b564f20fa813b0c249d3e47b591e940cf66bc2ef829255e886f5ce9f08c19297"

  # Raspberry Pi schematic: no VM-specific extensions. No kata (GICv2).
  talos_rpi_schematic = "ee21ef4a5ef808a9b7484cc0dda0f25075021691c8c09a276591eedb638ea1f9"

  # Raspberry Pi 5 schematic: official sbc-raspberrypi rpi_5 overlay + lldpd.
  # No kata yet (would work on Pi5 GICv3 in principle, deferred until validated).
  talos_rpi5_schematic = "9794d61ab8bb4b574d6e13bf9f6b4230eb628e0d98f145678f0864ec39320673"

  # GPU schematics — two variants, selected per node via the gpu_input flag so
  # the input extension rolls out one node at a time:
  #   base  = NVIDIA container toolkit LTS + open kernel modules LTS (+ kata,
  #           gvisor, binfmt-misc, lldpd, qemu-guest-agent; no stargz).
  #   input = base + siderolabs/uinput, for nodes running the Sunshine game-server
  #           (gpu_input: true). uinput provides /dev/uinput for virtual
  #           keyboard/mouse/gamepad injection; Talos omits the input subsystem
  #           from the base image.
  talos_nvidia_base_schematic = "2b0135539560e060ce5209661087e167603d95f6c39601ff744a6e7f216a4847"
  # input = base + siderolabs/uinput.
  talos_nvidia_schematic = "b0c323938866daf948ea855556c6aad9eac2374fdf241951aedd2ae3ef388506"
  # input + kernel console on ttyS0 (customization.extraKernelArgs:
  # console=ttyS0,115200n8 console=tty0). Nodes booted from a UKI take kernel
  # args only from the image, so serial_console nodes need their own schematic.
  # Selected by serial_console: true (talos-neo, panic capture).
  talos_nvidia_serial_schematic = "547f3099e18a2d7cef5a3d330108330203b1a04f105a688f6847562a81c9c6f6"
}

# Talos ISOs (nocloud platform) on each Talos host's own `local` storage, one
# per node and flavour. Not CephFS: after the 2026-10-03 power outage CephFS had
# no MDS when pve-guests ran, every Talos VM with a CephFS cdrom failed to start,
# and that failure stopped autostart for the remaining guests on the host.
# Talos boots from virtio0; the cdrom only serves first install / reinstall.
locals {
  talos_iso_targets = {
    for k, v in local.talos_vm_nodes :
    "${v.node}/${try(v.gpu, false) ? "nvidia" : "base"}" => {
      node   = v.node
      nvidia = try(v.gpu, false)
    }...
  }
}

resource "proxmox_virtual_environment_download_file" "talos_iso" {
  for_each = { for k, v in local.talos_iso_targets : k => v[0] }

  content_type        = "iso"
  datastore_id        = "local"
  node_name           = each.value.node
  url                 = "https://factory.talos.dev/image/${each.value.nvidia ? local.talos_nvidia_schematic : local.talos_schematic}/${local.talos_iso_version}/nocloud-amd64.iso"
  file_name           = "talos-${local.talos_iso_version}${each.value.nvidia ? "-nvidia" : ""}-nocloud.iso"
  overwrite_unmanaged = true
}
