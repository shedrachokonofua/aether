resource "aws_lightsail_key_pair" "public_gateway_key_pair" {
  name = "aether-public-gateway-key-pair"
}

resource "local_file" "public_gateway_private_key" {
  content         = aws_lightsail_key_pair.public_gateway_key_pair.private_key
  filename        = "../secrets/public_gateway_private_key.pem"
  file_permission = "0600"
}

resource "aws_lightsail_instance" "public_gateway" {
  name              = "aether-public-gateway"
  availability_zone = "us-east-1b"
  blueprint_id      = "amazon_linux_2023"
  bundle_id         = "micro_3_0"
  key_pair_name     = aws_lightsail_key_pair.public_gateway_key_pair.id
}

# No public SSH. link is managed over the routed WireGuard fabric
# (ssh ec2-user@10.1.0.10 from the Personal VLAN; the hub's input chain admits
# 10.0.4.0/24). Break-glass when WireGuard is down: open 22 in the Lightsail
# firewall, which sits outside the instance, then SSH to the static IP with
# secrets/public_gateway_private_key.pem (AETHER_LINK_HOST=<static IP> for
# Ansible):
#   aws lightsail open-instance-public-ports --instance-name aether-public-gateway \
#     --port-info fromPort=22,toPort=22,protocol=tcp,cidrs=<your IPv4>/32
# The next tofu apply closes it again.
resource "aws_lightsail_instance_public_ports" "public_gateway_public_ports" {
  instance_name = aws_lightsail_instance.public_gateway.id

  port_info {
    protocol   = "tcp"
    from_port  = 443
    to_port    = 443
    cidrs      = ["0.0.0.0/0"]
    ipv6_cidrs = ["::/0"]
  }

  # WireGuard hub for the home VyOS and GCP spokes. WireGuard silently drops
  # unauthenticated packets; peer keys and routed-prefix firewalls provide the
  # authorization boundary behind this single UDP listener.
  port_info {
    protocol  = "udp"
    from_port = 51820
    to_port   = 51820
    cidrs     = ["0.0.0.0/0"]
  }
}

resource "aws_lightsail_static_ip" "public_gateway_static_ip" {
  name = "aether-public-gateway-static-ip"
}

resource "aws_lightsail_static_ip_attachment" "public_gateway_static_ip_attachment" {
  static_ip_name = aws_lightsail_static_ip.public_gateway_static_ip.id
  instance_name  = aws_lightsail_instance.public_gateway.id
}

output "public_gateway_ip" {
  value = aws_lightsail_static_ip.public_gateway_static_ip.ip_address
}

output "public_gateway_public_key" {
  value = aws_lightsail_key_pair.public_gateway_key_pair.public_key
}

output "public_gateway_private_key" {
  value     = aws_lightsail_key_pair.public_gateway_key_pair.private_key
  sensitive = true
}

output "public_gateway_private_key_path" {
  value = local_file.public_gateway_private_key.filename
}
