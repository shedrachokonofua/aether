# Shared facts for all NixOS hosts
# Reads configuration files and makes them available as Nix attributes
#
# Usage in flake.nix:
#   specialArgs = { inherit (import ./nix/lib/facts.nix { inherit pkgs; }) facts; };
#
# Usage in modules:
#   { facts, ... }: { networking.hostName = facts.vm.ids_stack.name; }
{ pkgs }:

let
  vmConfigFile = ../../config/vm.yml;
  authorizedKeysFile = ../../config/authorized_keys;
  talosClusterFile = ../../tofu/home/talos_cluster.tf;
  routerPlaybookFile = ../../ansible/playbooks/home_router/configure_router.yml;
  aetherRootString = builtins.toString ../..;
  
  # Convert YAML to JSON using yq (IFD - import from derivation)
  vmConfigJson = pkgs.runCommandLocal "vm-config-json" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    yq -o=json ${vmConfigFile} > $out
  '';

  splitLines = content:
    builtins.filter builtins.isString (builtins.split "\n" content);

  # Line-by-line regex extraction (pure Nix, zero IFD, avoids multi-line regex
  # backtracking). Fails loudly at eval time if the canonical source drifts.
  extractFirstMatch = fileLabel: pattern: content:
    let
      matches = builtins.filter (m: m != null)
        (map (line: builtins.match pattern line) (splitLines content));
    in
    if matches != [] then builtins.head (builtins.head matches)
    else throw "nix/lib/facts.nix: pattern `${pattern}` not found in ${fileLabel}";

  talosClusterTf = builtins.readFile talosClusterFile;
  routerPlaybook = builtins.readFile routerPlaybookFile;

  extractTfLocal = name:
    extractFirstMatch "tofu/home/talos_cluster.tf"
      "[ \t]*${name}[ \t]*=[ \t]*\"([0-9.]+)\".*"
      talosClusterTf;

  extractRouterSubnet = networkName:
    extractFirstMatch "ansible/playbooks/home_router/configure_router.yml"
      ".*shared-network-name[ \t]+${networkName}[ \t]+subnet[ \t]+([0-9./]+)[ \t]+subnet-id.*"
      routerPlaybook;
  
  # Parse authorized_keys file, filtering comments and empty lines
  parseAuthorizedKeys = content:
    builtins.filter (line: line != "" && builtins.match "#.*" line == null)
      (splitLines content);

  # Parse VM config once for reuse
  vm = builtins.fromJSON (builtins.readFile vmConfigJson);

in {
  facts = {
    # VM configuration from config/vm.yml
    inherit vm;
    
    # Terraform outputs (already JSON)
    tf_outputs = 
      let path = "${aetherRootString}/secrets/tf-outputs.json";
      in if builtins.pathExists path
         then builtins.fromJSON (builtins.readFile path)
         else {};
    
    # SSH authorized keys (parsed from config/authorized_keys)
    ssh_authorized_keys = parseAuthorizedKeys (builtins.readFile authorizedKeysFile);

    # Talos / Cilium cluster VIPs from their canonical declaration in
    # tofu/home/talos_cluster.tf (same source as scripts/address-inventory.py).
    k8s = {
      api_vip = extractTfLocal "talos_api_vip";
      workload_vip = extractTfLocal "talos_workload_vip";
      vcluster_vip = extractTfLocal "talos_vcluster_vip";
    };

    # VLAN subnets from their canonical declaration in
    # ansible/playbooks/home_router/configure_router.yml
    # (same source as scripts/address-inventory.py).
    network = {
      vlans = {
        infra = extractRouterSubnet "INFRA";
        services = extractRouterSubnet "SERVICES";
        personal = extractRouterSubnet "PERSONAL";
        media = extractRouterSubnet "MEDIA";
        iot = extractRouterSubnet "IOT";
        guest = extractRouterSubnet "GUEST";
      };
    };
    
    # Infrastructure constants
    infra = {
      step_ca_url = "https://ca.shdr.ch";
      step_ca_internal_url = "https://${vm.step_ca.ip}:${toString vm.step_ca.ports.https}";
      openbao_url = "https://bao.home.shdr.ch";
      openbao_internal_url = "https://${vm.openbao.ip}:${toString vm.openbao.ports.https}";
      keycloak_url = "https://auth.shdr.ch";
      keycloak_realm = "aether";
    };
  };
}
