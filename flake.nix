{
  description = "Aether - Private cloud infrastructure";

  inputs = {
    # Operator tooling: the dev shell, CI's tools (scripts/ci-nix-run.sh), the
    # base images and the inputs below that follow it. On 26.11 since
    # 2026-12-08.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # The NixOS release the guests run. Kept apart from `nixpkgs`, which also
    # feeds the dev shell (tofu, ansible, ...): hosts move release by release,
    # host by host, without moving the operator tooling with them.
    nixos.url = "github:NixOS/nixpkgs/nixos-26.11";
    # The last 25.11 lock (2026-01-03), pinned by revision so it never moves,
    # for what cannot leave 25.11 yet: the OTel collector on every guest
    # (otelFromPinOverlay). Drop it once nixos-26.11's otelcol-contrib builds.
    nixpkgs2511.url = "github:NixOS/nixpkgs/30a3c519afcf3f99e2c6df3b359aec5692054d92";
    nixpkgsUnstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    nixos-generators = {
      url = "github:nix-community/nixos-generators";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    quadlet-nix.url = "github:SEIAROTg/quadlet-nix";
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    yuba.url = "github:shedrachokonofua/yuba";
  };

  outputs = { self, nixpkgs, nixos, nixpkgs2511, nixpkgsUnstable, flake-utils, nixos-generators, disko, quadlet-nix, sops-nix, yuba }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      
      # Shared facts for all NixOS hosts (vm config, tf outputs, etc.)
      facts = (import ./nix/lib/facts.nix { inherit pkgs; }).facts;
      
      # Shared specialArgs for all NixOS configurations
      sharedSpecialArgs = { inherit facts; };
      
      # Overlay to fix opentelemetry-collector-contrib in >= 24.11
      # See: https://github.com/NixOS/nixpkgs/issues/368321
      otelFixOverlay = final: prev: {
        opentelemetry-collector-contrib =
          let
            pkg = prev.opentelemetry-collector-contrib;
          in
          if final.lib.versionOlder pkg.version "0.112" || final.lib.versionAtLeast pkg.version "0.114"
          then pkg
          else
            let
              commit = "17ddfd8ca1090321149a6d857110fd8eee856569";
              opentelemetry-collector-builder = final.callPackage
                (final.fetchurl {
                  url = "https://github.com/NixOS/nixpkgs/raw/${commit}/pkgs/tools/misc/opentelemetry-collector/builder.nix";
                  hash = "sha256-A46CZH8wQLDix3nYTWPx8ZJJoKbu0Nu36eTW5361TvU=";
                })
                { };
              opentelemetry-collector-releases = final.callPackage
                (final.fetchurl {
                  url = "https://github.com/NixOS/nixpkgs/raw/${commit}/pkgs/tools/misc/opentelemetry-collector/releases.nix";
                  hash = "sha256-JBWakNxHDPI3vSdhBoZ+WQn5adahV1iigOOTm0fjrkQ=";
                })
                { inherit opentelemetry-collector-builder; };
            in
            opentelemetry-collector-releases.otelcol-contrib;
      };

      # Hosts on the `nixos` input, and the base images, keep the collector
      # from the 25.11 pin:
      # otelcol-contrib 0.155.0 in nixos-26.11 (dd3cfca, 2026-12-03) does not
      # compile (github.com/cockroachdb/swiss) and is not in the binary cache.
      # Drop this when the release's own collector builds.
      otelFromPinOverlay = final: prev: {
        opentelemetry-collector-contrib =
          (import nixpkgs2511 { inherit system; overlays = [ otelFixOverlay ]; }).opentelemetry-collector-contrib;
      };

      # SSH CA key module - reads from environment variable at build time
      # Build with: SSH_CA_PUBKEY="ecdsa-sha2..." nix build .#vm-base-image --impure
      sshCaModule = { lib, ... }: {
        aether.base.sshCaPubKey = builtins.getEnv "SSH_CA_PUBKEY";
      };

      # System-agnostic outputs (NixOS configurations)
      # Build with: SSH_CA_PUBKEY="$(ssh root@step-ca cat /etc/step-ca/certs/ssh_user_ca_key.pub)" nixos-rebuild ... --impure
      nixosConfigurations = {
        adguard = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/adguard
            sshCaModule
          ];
        };
        adguard-secondary = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/adguard-secondary
            sshCaModule
          ];
        };
        bastion = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/bastion
            sshCaModule
          ];
        };
        nix-builder = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/nix-builder
            sshCaModule
          ];
        };
        ids-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            {
              nixpkgs.overlays = [
                otelFromPinOverlay
                # Suricata 8.0.8 (2026-10-29, ~30 security fixes incl. TCP
                # stream evasions); nixpkgs still packages 8.0.7. Same recipe,
                # newer release tarball; it carries its Rust crates, so only
                # the source changes. Tarball signature checked on 2026-12-05
                # against the OISF release key B36FDAF2...2BA9C98CCDF1E93A,
                # the key that also signed nixpkgs' 8.0.7. Drop this once
                # nixpkgs has >= 8.0.8.
                (final: prev: {
                  suricata = prev.suricata.overrideAttrs (old: rec {
                    version = "8.0.8";
                    src = prev.fetchurl {
                      url = "https://www.openinfosecfoundation.org/download/suricata-${version}.tar.gz";
                      hash = "sha256-u1a7rrTagbTJDmEUj5O3ieqSRBIgc4i8nLoKesaiSo8=";
                    };
                  });
                })
              ];
            }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/ids-stack
            sshCaModule
          ];
        };
        estate-scanner = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            # nixos-26.11 ships Nuclei 3.11.1 (the unstable override for the
            # 3.5.1 deadlock is no longer needed).
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/estate-scanner
            sshCaModule
          ];
        };
        notifications-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/notifications-stack
            sshCaModule
          ];
        };
        network-file-server = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/network-file-server
            sshCaModule
          ];
        };
        # nixos-26.11 packages step-ca 0.30.2 and step-cli 0.31.0; the host
        # asserts both versions.
        step-ca = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/step-ca
            sshCaModule
          ];
        };
        iot-management-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/iot-management-stack
            sshCaModule
          ];
        };
        # OpenBao on oracle, on the 26.11 module. nixos-26.11 packages 2.7.3
        # (unstable 2.5.5); the Fedora guest runs 2.4.4, which is what the
        # `nixpkgs` (25.11) pin packages, so the server takes exactly that
        # build and the host asserts the version.
        openbao = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/openbao
            sshCaModule
          ];
        };
        keycloak = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            {
              nixpkgs.overlays = [
                otelFromPinOverlay
              ];
            }
            ./nix/hosts/keycloak
            sshCaModule
          ];
        };
        home-gateway-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/home-gateway-stack
            sshCaModule
          ];
        };
        monitoring-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/monitoring-stack
            sshCaModule
          ];
        };
        seaweedfs = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            # nixos-26.11 ships SeaweedFS 4.55, which has the STS endpoint
            # (AssumeRoleWithWebIdentity, 4.05+) the unstable override was for.
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/seaweedfs
            sshCaModule
          ];
        };
        # Metatron stateless OCI outside-in vantage (aarch64-linux, NixOS 26.11).
        # Deliberately excludes sshCaModule and base.nix: zero SSH, zero home
        # credentials, zero WireGuard, 0 inbound ports.
        morpheus = nixpkgsUnstable.lib.nixosSystem {
          system = "aarch64-linux";
          modules = [
            {
              nixpkgs.overlays = [
                (final: prev: {
                  oci-cli = prev.oci-cli.overridePythonAttrs (old: {
                    pythonRelaxDeps = (old.pythonRelaxDeps or [ ]) ++ [ "setuptools" ];
                  });
                })
              ];
            }
            ./nix/hosts/morpheus
          ];
        };

        # Flat Nix host layout (D2, D9) on NixOS 26.11.
        management-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs // {
            yubaPkg = yuba.packages.${system}.default;
            opentofuUnstable = nixpkgsUnstable.legacyPackages.${system}.opentofu;
          };
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            yuba.nixosModules.runner
            ./nix/hosts/management-stack
            sshCaModule
          ];
        };
        metatron-vantage = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/metatron-vantage
            sshCaModule
          ];
        };
      };
    in
    # Per-system outputs (dev shells + packages)
    flake-utils.lib.eachDefaultSystem (sys:
      let
        pkgs = nixpkgs.legacyPackages.${sys};
        pkgsUnstable = nixpkgsUnstable.legacyPackages.${sys};
      in
      {
        # Dev shell - replaces Docker toolbox
        devShells.default = pkgs.mkShell {
          name = "aether";
          
          packages = with pkgs; [
            # Infrastructure as Code
            pkgsUnstable.opentofu
            ansible
            python3Packages.ansible-pylibssh  # For network_cli connections (VyOS)
            python3Packages.boto3              # For amazon.aws CloudFormation tasks
            python3Packages.botocore           # boto3 dependency, ditto
            
            # Secrets management
            sops
            age
            
            # Cloud CLIs
            pkgsUnstable.awscli2
            google-cloud-sdk
            oci-cli           # Oracle Cloud CLI (session-token / UPST auth; no static keys)
            rclone            # S3 CLI for AWS + Ceph RGW (MIT license)
            
            # Certificate management
            step-cli
            
            # Utilities
            jq
            yq-go
            curl
            wireguard-tools
            babashka
            unzip
            openssh
            git
            android-tools  # ADB management for the Lenovo Smart Frame
            
            # Code quality
            pre-commit
            gitleaks
            
            # Task runner & IaC wrapper
            go-task
            yuba.packages.${sys}.default
            
            # OpenBao CLI (Vault fork)
            openbao
            
            # Kubernetes / Talos
            pkgsUnstable.talosctl    # Talos cluster management (talosctl >= 1.13 for upgrade-k8s 1.36)
            pkgsUnstable.kubectl     # Kubernetes CLI (within one minor of the API server)
            pkgsUnstable.cilium-cli  # Cilium CNI management
            pkgsUnstable.istioctl    # Istio service mesh CLI (match the installed Istio minor)
            kubernetes-helm # Helm charts
            
            # GitLab
            glab            # GitLab CLI

            # Containers
            docker
          ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
            colima          # Provides a Linux VM + docker daemon on macOS
          ];

          shellHook = ''
            echo "🚀 Aether dev shell loaded"
            echo ""

            __aether_drop_seven30_kubeconfig() {
              local seven30_kubeconfig="$HOME/.seven30/k8s/config"
              if [ "''${KUBECONFIG:-}" = "$seven30_kubeconfig" ]; then
                unset KUBECONFIG
              fi
              if [ "''${KUBE_CONFIG_PATH:-}" = "$seven30_kubeconfig" ]; then
                unset KUBE_CONFIG_PATH
              fi
            }

            __aether_drop_seven30_kubeconfig

            # In the dev shell, `oci` = the lazy-renewing wrapper (auto UPST re-mint
            # before each call). Alias only, so scripts/subprocesses invoking `oci`
            # non-interactively still get the real CLI - no recursion.
            __aether_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
            alias oci="$__aether_root/scripts/aether-oci"

            # Export yuba ledger/runner coordinates from local config so bare
            # `yuba status|plan|apply` works directly without a wrapper task.
            if [ -s "$__aether_root/config/tofu-state.config" ]; then
              export YUBA_LEDGER_BUCKET="''${YUBA_LEDGER_BUCKET:-$(awk -F'"' '/^bucket/ {print $2}' "$__aether_root/config/tofu-state.config")}"
              export YUBA_LEDGER_KMS_KEY="''${YUBA_LEDGER_KMS_KEY:-$(awk -F'"' '/^kms_key_id/ {print $2}' "$__aether_root/config/tofu-state.config")}"
            fi
            if [ -s "$__aether_root/config/vm.yml" ]; then
              export YUBA_RUNNER_MANAGEMENT_STACK_HOST="''${YUBA_RUNNER_MANAGEMENT_STACK_HOST:-$(yq '.management_stack.ip.gigahub' "$__aether_root/config/vm.yml")}"
            fi
          '' + pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
            if ! colima status >/dev/null 2>&1; then
              echo "🐳 Starting colima (docker daemon for macOS)..."
              colima start --cpu 4 --memory 4
            fi
            export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"
          '';
        };
      }
    ) // { 
      inherit nixosConfigurations; 
      
      # Base images for VMs and LXCs
      # Build with: SSH_CA_PUBKEY="$(ssh root@step-ca cat /etc/step-ca/certs/ssh_user_ca_key.pub)" nix build .#vm-base-image --impure
      packages.${system} = {
        # qcow2 image for Terraform + cloud-init workflow
        vm-base-image = nixos-generators.nixosGenerate {
          inherit system;
          format = "qcow";
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/images/vm-base.nix
            sshCaModule
          ];
        };
        
        lxc-base-image = nixos-generators.nixosGenerate {
          inherit system;
          format = "proxmox-lxc";
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/images/lxc-base.nix
            sshCaModule
          ];
        };

        # Native x86_64 builder producing a bootable aarch64-linux UEFI GPT qcow2
        # image for OCI VM.Standard.A1.Flex (zero double-QEMU emulation).
        morpheus-image =
          let
            morpheusCfg = nixosConfigurations.morpheus.config;
            toplevel = morpheusCfg.system.build.toplevel;
            closure = pkgs.closureInfo { rootPaths = [ toplevel ]; };
            efiBoot = "${morpheusCfg.systemd.package}/lib/systemd/boot/efi/systemd-bootaa64.efi";
            kernelParams = builtins.concatStringsSep " " morpheusCfg.boot.kernelParams;
          in
          pkgs.runCommand "morpheus-oci-qcow2" {
            nativeBuildInputs = with pkgs; [
              coreutils
              dosfstools
              e2fsprogs
              mtools
              nix
              parted
              qemu
            ];
          } ''
            set -euo pipefail
            mkdir -p root/nix/store root/nix/var/nix/profiles root/nix/var/nix/db root/etc root/boot root/sbin
            while IFS= read -r p; do
              cp -a "$p" root/nix/store/
            done < ${closure}/store-paths

            NIX_STATE_DIR="$PWD/root/nix/var/nix" \
              nix-store --load-db < ${closure}/registration

            ln -s ${toplevel} root/nix/var/nix/profiles/system-1-link
            ln -s system-1-link root/nix/var/nix/profiles/system
            ln -s ${toplevel}/init root/sbin/init
            touch root/etc/NIXOS

            # Build 512 MiB FAT32 EFI System Partition (labeled ESP).
            truncate -s 512M esp.img
            mkfs.vfat -F 32 -n ESP esp.img
            mmd -i esp.img ::/EFI ::/EFI/BOOT ::/EFI/systemd ::/EFI/nixos ::/loader ::/loader/entries
            mcopy -i esp.img ${efiBoot} ::/EFI/BOOT/BOOTAA64.EFI
            mcopy -i esp.img ${efiBoot} ::/EFI/systemd/systemd-bootaa64.efi
            cp -L ${toplevel}/kernel ./kernel
            cp -L ${toplevel}/initrd ./initrd
            mcopy -i esp.img ./kernel ::/EFI/nixos/kernel
            mcopy -i esp.img ./initrd ::/EFI/nixos/initrd
            cat > loader.conf <<'EOF'
            default nixos-generation-1.conf
            timeout 2
            console-mode keep
            EOF
            cat > entry.conf <<EOF
            title NixOS (morpheus)
            linux /EFI/nixos/kernel
            initrd /EFI/nixos/initrd
            options init=${toplevel}/init ${kernelParams}
            EOF
            mcopy -i esp.img loader.conf ::/loader/loader.conf
            mcopy -i esp.img entry.conf ::/loader/entries/nixos-generation-1.conf

            # Build ext4 root partition (labeled nixos) sized dynamically + 512 MiB headroom.
            root_mb=$(du -sm root | awk '{print $1}')
            ext4_mb=$((root_mb + 512))
            truncate -s "''${ext4_mb}M" root.img
            mkfs.ext4 -L nixos -d root -E lazy_itable_init=0,lazy_journal_init=0 root.img

            # Assemble GPT raw disk (1 MiB align + 512 MiB ESP + root + 2 MiB backup GPT).
            total_mb=$((1 + 512 + ext4_mb + 2))
            truncate -s "''${total_mb}M" disk.raw
            parted -s disk.raw mklabel gpt
            parted -s disk.raw mkpart ESP fat32 1MiB 513MiB
            parted -s disk.raw set 1 esp on
            parted -s disk.raw mkpart nixos ext4 513MiB "$((513 + ext4_mb))MiB"
            dd if=esp.img of=disk.raw bs=1M seek=1 conv=notrunc status=none
            dd if=root.img of=disk.raw bs=1M seek=513 conv=notrunc status=none

            mkdir -p "$out"
            qemu-img convert -f raw -O qcow2 -c disk.raw "$out/morpheus-aarch64.qcow2"
            qemu-img check "$out/morpheus-aarch64.qcow2"
          '';
      };
    };
}
