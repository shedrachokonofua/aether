# The Nuclei templates used by both scanners on this host: the daemon and the
# Kestra-started one (nix/hosts/estate-scanner). Fix a template here, once.
{ pkgs }:
rec {
  revision = "v10.4.5";
  src = pkgs.applyPatches {
    name = "nuclei-templates-${revision}";
    src = pkgs.fetchFromGitHub {
      owner = "projectdiscovery";
      repo = "nuclei-templates";
      rev = revision;
      hash = "sha256-6czf84bHyvHIT9rA2HUYqQe7lgODl4uRMP/8QepV3AU=";
    };
    patches = [
      # Technitium answers unknown API paths with 200 and "invalid-token", which this
      # template reports as an exposed config. Only that reply on that host is ignored.
      ./patches/nuclei-technitium-invalid-token.patch
    ];
  };
}
