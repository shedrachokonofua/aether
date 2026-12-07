resource "tls_private_key" "uptime_monitor_ssh_key" {
  algorithm = "ED25519"
}

resource "local_file" "uptime_monitor_private_key" {
  content         = tls_private_key.uptime_monitor_ssh_key.private_key_openssh
  filename        = "${path.module}/../../secrets/uptime_monitor_private_key.pem"
  file_permission = "0600"
}

resource "google_compute_instance" "uptime_monitor" {
  name                      = "aether-uptime-monitor"
  machine_type              = "e2-micro"
  zone                      = "us-central1-a" # Free Tier zone
  tags                      = ["uptime-monitor"]
  allow_stopping_for_update = true      # Allows stopping the VM to apply service account scopes
  desired_status            = "RUNNING" # Forces OpenTofu to keep the VM running/started

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      type  = "pd-standard" # Free Tier HDD
      size  = 15            # Under 30 GB Free Tier limit
    }
  }

  network_interface {
    network = "default"

    # Assigns an ephemeral public IP (free while VM is active)
    access_config {}
  }

  metadata = {
    ssh-keys        = "debian:${tls_private_key.uptime_monitor_ssh_key.public_key_openssh}"
    enable-osconfig = "true" # Required for VM Manager
  }

  # The VM runs as the project's default compute service account, which the
  # OS Config agent needs to exist but not to hold any role. That account is
  # stripped of its rights below, so the broad scope here grants nothing.
  service_account {
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }
}

# Google grants every project's default compute service account the Editor
# role. vigilant runs as that account and serves a public status page, so
# anything that could run code there (or make it fetch the metadata server)
# would get a token able to change almost everything in the project. Nothing
# on the VM calls a Google API that needs a role: the OS Config agent
# authenticates with the instance identity alone. Remove the grant.
resource "google_project_default_service_accounts" "deprivilege" {
  project        = google_compute_instance.uptime_monitor.project
  action         = "DEPRIVILEGE"
  restore_policy = "REVERT"
}

# Ingress for vigilant. The instance sits on the project's default network,
# whose stock rules admit SSH, RDP and ICMP from anywhere and everything from
# 10.128.0.0/9. These two rules outrank them (default rules are 65534) for the
# `uptime-monitor` tag only: SSH stays open (Ansible reaches the host on its
# public address), everything else inbound is dropped. Nothing else needs to
# come in but WireGuard from home (rule below): vigilant dials out to link and
# to Cloudflare for the status-page tunnel, and replies to those are tracked
# connections.
resource "google_compute_firewall" "uptime_monitor_ssh" {
  name          = "aether-uptime-monitor-allow-ssh"
  network       = "default"
  direction     = "INGRESS"
  priority      = 900
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["uptime-monitor"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# The home router dials vigilant's direct WireGuard tunnel (wg-home, UDP
# 51820; ansible/playbooks/uptime_monitor_stack/site.yml). Home's address
# changes, so any source: WireGuard answers nothing without a valid key.
resource "google_compute_firewall" "uptime_monitor_wireguard" {
  name          = "aether-uptime-monitor-allow-wireguard"
  network       = "default"
  direction     = "INGRESS"
  priority      = 900
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["uptime-monitor"]

  allow {
    protocol = "udp"
    ports    = ["51820"]
  }
}

resource "google_compute_firewall" "uptime_monitor_deny_ingress" {
  name          = "aether-uptime-monitor-deny-ingress"
  network       = "default"
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["uptime-monitor"]

  deny {
    protocol = "all"
  }
}

output "uptime_monitor_ip" {
  value       = google_compute_instance.uptime_monitor.network_interface[0].access_config[0].nat_ip
  description = "Public IP of the uptime monitor VM"
}

output "uptime_monitor_public_key" {
  value = tls_private_key.uptime_monitor_ssh_key.public_key_openssh
}

output "uptime_monitor_private_key" {
  value     = tls_private_key.uptime_monitor_ssh_key.private_key_openssh
  sensitive = true
}
