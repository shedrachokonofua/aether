# Metatron Personal WireGuard + Rosenpass Post-Quantum PSK Rotation NixOS Module
#
# Configures a Linux/NixOS workstation (e.g., personal laptop) to tunnel into
# `link` (UDP 51820 -> VyOS PERSONAL_WG zone; zero Bell WAN open ports) with
# Rosenpass rotating ephemeral Classic McEliece + ML-KEM PSKs every ~2 minutes.
#
# Uses nixpkgs' native `services.rosenpass` module (rosenpass 0.2.2+).
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.aether.personal-wg-rosenpass;
in
{
  options.aether.personal-wg-rosenpass = {
    enable = mkEnableOption "Personal WireGuard tunnel into VyOS PERSONAL_WG with Rosenpass PQ PSK rotation";

    interfaceName = mkOption {
      type = types.str;
      default = "wg-personal";
      description = "Local WireGuard interface name.";
    };

    clientAddress = mkOption {
      type = types.str;
      default = "10.250.0.11/32";
      description = "Assigned PERSONAL_WG IPv4 address for this workstation.";
    };

    wireguardPrivateKeyFile = mkOption {
      type = types.path;
      default = "/etc/wireguard/personal.key";
      description = "Path to local WireGuard private key file (mode 0600).";
    };

    initialPresharedKeyFile = mkOption {
      type = types.nullOr types.path;
      default = "/etc/wireguard/personal.psk";
      description = "Initial static 256-bit WireGuard PSK (rotated every 2 min by Rosenpass once up).";
    };

    linkEndpoint = mkOption {
      type = types.str;
      example = "203.0.113.10:51820";
      description = "Public WireGuard endpoint of AWS gateway `link` (UDP 51820).";
    };

    linkWireguardPublicKey = mkOption {
      type = types.str;
      description = "WireGuard public key of `link` (`wg-site`).";
    };

    rosenpassEndpoint = mkOption {
      type = types.str;
      default = "10.1.0.10:9999";
      description = ''
        Rosenpass key-exchange endpoint on `link` (reachable over WireGuard
        once the tunnel establishes, protecting Rosenpass UDP 9999 from public scans).
      '';
    };

    rosenpassLocalPublicKeyFile = mkOption {
      type = types.path;
      default = "/etc/rosenpass/keys/laptop.pk";
      description = "Local Rosenpass Classic McEliece + ML-KEM public key path (`rosenpass gen-keys`).";
    };

    rosenpassLocalSecretKeyFile = mkOption {
      type = types.path;
      default = "/etc/rosenpass/keys/laptop.sk";
      description = "Local Rosenpass secret key path (mode 0600).";
    };

    rosenpassLinkPublicKeyFile = mkOption {
      type = types.path;
      default = "/etc/rosenpass/keys/link.pk";
      description = "Remote Rosenpass public key path for `link`.";
    };

    dnsServers = mkOption {
      type = types.listOf types.str;
      default = [ "10.53.0.1" ];
      description = "DNS resolvers pushed when PERSONAL_WG is active (Home Technitium anycast).";
    };

    allowedIPs = mkOption {
      type = types.listOf types.str;
      default = [ "0.0.0.0/0" ];
      description = "Routes sent through PERSONAL_WG (full tunnel by default for Zeek/Suricata visibility).";
    };
  };

  config = mkIf cfg.enable {
    networking.wg-quick.interfaces.${cfg.interfaceName} = {
      address = [ cfg.clientAddress ];
      mtu = 1300;
      dns = cfg.dnsServers;
      privateKeyFile = cfg.wireguardPrivateKeyFile;
      peers = [
        {
          publicKey = cfg.linkWireguardPublicKey;
          presharedKeyFile = cfg.initialPresharedKeyFile;
          endpoint = cfg.linkEndpoint;
          allowedIPs = cfg.allowedIPs;
          persistentKeepalive = 25;
        }
      ];
    };

    # Formally verified Rust Rosenpass daemon rotating Classic McEliece + ML-KEM
    # PSKs onto the live WireGuard peer every ~2 minutes (post-quantum forward secrecy).
    services.rosenpass = {
      enable = true;
      defaultDevice = cfg.interfaceName;
      settings = {
        public_key = cfg.rosenpassLocalPublicKeyFile;
        secret_key = cfg.rosenpassLocalSecretKeyFile;
        verbosity = "Quiet";
        peers = [
          {
            public_key = cfg.rosenpassLinkPublicKeyFile;
            endpoint = cfg.rosenpassEndpoint;
            device = cfg.interfaceName;
            peer = cfg.linkWireguardPublicKey;
          }
        ];
      };
    };

    systemd.services.rosenpass = {
      after = [ "wg-quick-${cfg.interfaceName}.service" ];
      wants = [ "wg-quick-${cfg.interfaceName}.service" ];
    };
  };
}
