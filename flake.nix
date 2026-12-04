{
  description = "Aether - Private cloud infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    # The NixOS release the guests run. Kept apart from `nixpkgs`, which also
    # feeds the dev shell (tofu, ansible, ...): hosts move release by release,
    # host by host, without moving the operator tooling with them.
    nixos.url = "github:NixOS/nixpkgs/nixos-26.11";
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
  };

  outputs = { self, nixpkgs, nixos, nixpkgsUnstable, flake-utils, nixos-generators, disko, quadlet-nix, sops-nix }:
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

      # Hosts on the `nixos` input keep the collector from the `nixpkgs` pin:
      # otelcol-contrib 0.155.0 in nixos-26.11 (dd3cfca, 2026-12-03) does not
      # compile (github.com/cockroachdb/swiss) and is not in the binary cache.
      # Drop this when the release's own collector builds.
      otelFromPinOverlay = final: prev: {
        opentelemetry-collector-contrib =
          (import nixpkgs { inherit system; overlays = [ otelFixOverlay ]; }).opentelemetry-collector-contrib;
      };

      # The OpenBao server runs exactly the release it runs today (2.4.4),
      # which only the `nixpkgs` (25.11) pin packages; see the openbao host.
      openbaoFromPinOverlay = final: prev: {
        openbao = nixpkgs.legacyPackages.${system}.openbao;
      };

      # SSH CA key module - reads from environment variable at build time
      # Build with: SSH_CA_PUBKEY="ecdsa-sha2..." nix build .#vm-base-image --impure
      sshCaModule = { lib, ... }: {
        aether.base.sshCaPubKey = builtins.getEnv "SSH_CA_PUBKEY";
      };

      # System-agnostic outputs (NixOS configurations)
      # Build with: SSH_CA_PUBKEY="$(ssh root@step-ca cat /etc/step-ca/certs/ssh_user_ca_key.pub)" nixos-rebuild ... --impure
      nixosConfigurations = {
        adguard = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFixOverlay ]; }
            ./nix/hosts/oracle/adguard.nix
            sshCaModule
          ];
        };
        adguard-secondary = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/trinity/adguard-secondary.nix
            sshCaModule
          ];
        };
        bastion = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFixOverlay ]; }
            ./nix/hosts/oracle/bastion.nix
            sshCaModule
          ];
        };
        nix-builder = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/neo/nix-builder.nix
            sshCaModule
          ];
        };
        ids-stack = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFixOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/oracle/ids-stack
            sshCaModule
          ];
        };
        estate-scanner = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            {
              nixpkgs.overlays = [
                otelFixOverlay
                # nixos-25.11 still ships Nuclei 3.5.1, which deadlocks on large
                # template catalogs (httputil.ResponseChain semaphore leak; fixed
                # in 3.6.2+). Pull 3.11.0 from unstable for the scanner guest only.
                (final: prev: {
                  nuclei = nixpkgsUnstable.legacyPackages.${system}.nuclei;
                })
              ];
            }
            ./nix/hosts/neo/estate-scanner
            sshCaModule
          ];
        };
        notifications-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/niobe/notifications-stack
            sshCaModule
          ];
        };
        network-file-server = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/smith/network-file-server
            sshCaModule
          ];
        };
        # nixos-26.11 packages step-ca 0.30.2 and step-cli 0.31.0, exactly what
        # the Fedora guest runs; the host asserts both versions.
        step-ca = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            ./nix/hosts/oracle/step-ca
            sshCaModule
          ];
        };
        iot-management-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/niobe/iot-management-stack
            sshCaModule
          ];
        };
        # OpenBao on oracle, on the 26.11 module. nixos-26.11 packages 2.7.3
        # (unstable 2.5.5); the Fedora guest runs 2.4.4, which is what the
        # `nixpkgs` (25.11) pin packages, so the server takes exactly that
        # build and the host asserts the version. `openbao-rehearsal` is the
        # same configuration advertising the build address and cut off from
        # the live node's cluster port, for proving a copy of the Raft data.
        openbao = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay openbaoFromPinOverlay ]; }
            ./nix/hosts/oracle/openbao
            sshCaModule
          ];
        };
        openbao-rehearsal = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay openbaoFromPinOverlay ]; }
            ./nix/hosts/oracle/openbao
            { aether.openbao.rehearsal = true; }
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
                # The Fedora guest runs Keycloak 26.6.4 and its database has
                # been migrated to that schema. nixos-26.11 ships 26.8.2 (an
                # upgrade, not part of this move) and nixos-25.11 26.4.7 (a
                # downgrade); the nixpkgsUnstable pin has exactly 26.6.4 (same
                # upstream zip). The host asserts the version, so a flake
                # update that moves the pin fails the build instead.
                (final: prev: {
                  keycloak = nixpkgsUnstable.legacyPackages.${system}.keycloak;
                })
              ];
            }
            ./nix/hosts/oracle/keycloak
            sshCaModule
          ];
        };
        # dnsmasq: the Fedora guest runs 2.91 (container 4km3/dnsmasq, checked
        # 2026-12-04); nixos-26.11 has 2.93, the `nixpkgs` (25.11) pin 2.91.
        home-gateway-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            {
              nixpkgs.overlays = [
                otelFromPinOverlay
                (final: prev: { dnsmasq = nixpkgs.legacyPackages.${system}.dnsmasq; })
              ];
            }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/trinity/home-gateway-stack
            sshCaModule
          ];
        };
        monitoring-stack = nixos.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            { nixpkgs.overlays = [ otelFromPinOverlay ]; }
            quadlet-nix.nixosModules.quadlet
            ./nix/hosts/niobe/monitoring-stack
            sshCaModule
          ];
        };
        seaweedfs = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = sharedSpecialArgs;
          modules = [
            {
              nixpkgs.overlays = [
                otelFixOverlay
                # nixos-25.11 ships SeaweedFS 3.97, which has no STS endpoint:
                # AssumeRoleWithWebIdentity landed in 4.05 (commit ae9a943).
                # Without it every namespace must hold a static S3 key, when
                # the cluster already publishes an OIDC issuer that could mint
                # short-lived credentials instead. Pull 4.38 from unstable for
                # the object store only.
                (final: prev: {
                  seaweedfs = nixpkgsUnstable.legacyPackages.${system}.seaweedfs;
                })
              ];
            }
            ./nix/hosts/smith/seaweedfs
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
            
            # Task runner
            go-task
            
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
          ] ++ pkgs.lib.optionals pkgs.stdenv.isDarwin [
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
          '' + pkgs.lib.optionalString pkgs.stdenv.isDarwin ''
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
            ./nix/images/vm-base.nix
            sshCaModule
          ];
        };
        
        lxc-base-image = nixos-generators.nixosGenerate {
          inherit system;
          format = "proxmox-lxc";
          modules = [
            ./nix/images/lxc-base.nix
            sshCaModule
          ];
        };
      };
    };
}
