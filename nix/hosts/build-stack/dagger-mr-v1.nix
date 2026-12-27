# The pilot has a separate cgroup inside aether-build.slice. Rootless
# dockerd uses cgroupfs here, so docker run flags cannot enforce that cap.
# Keep the runner independent of pilot startup and engine restarts.
{ lib, pkgs, podman, minFreeSpace }:
let
  name = "dagger-engine-mr-v1";
  state = "/var/lib/dagger-mr-v1";
  runtime = "/run/dagger-mr-v1";
  # RootlessKit copies up /run. Mount the containing directory from /var/lib
  # so a replacement socket reaches even a long-lived runner daemon.
  socketDir = "${state}/socket";
  socket = "${socketDir}/engine.sock";
  # Match so/ci-templates templates-v2/_pilot.yml at a717989a.
  image = "registry.dagger.io/engine@sha256:9892f95b29a0945b185b68e9af63e810a239a7404deb85c49f6f9a59ac670482";
  engineJson = pkgs.writeText "dagger-mr-v1.json" (builtins.toJSON {
    security.insecureRootCapabilities = false;
    gc = {
      enabled = true;
      maxUsedSpace = "48GB";
      reservedSpace = "22GB";
      inherit minFreeSpace;
    };
  });
  # A private store keeps rootless Podman independent of the host tooling.
  podmanCmd = lib.concatStringsSep " " [
    "${podman}/bin/podman"
    "--root ${state}/graph --runroot ${runtime}/store"
    "--tmpdir ${runtime}/tmp --cgroup-manager=cgroupfs"
  ];
in
{
  inherit socketDir;
  service = {
    description = "Dagger 1 pilot for unprotected MR checks";
    after = [ "network-online.target" "build-stack-ca-bundle.service" ];
    wants = [ "network-online.target" "build-stack-ca-bundle.service" ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      HOME = "${state}/home";
      XDG_RUNTIME_DIR = runtime;
      PATH = lib.mkForce "/run/wrappers/bin:/run/current-system/sw/bin";
    };
    serviceConfig = {
      User = "build-mr";
      Group = "build-mr";
      Slice = "aether-build.slice";
      Delegate = true;
      CPUQuota = "400%";
      CPUWeight = 10;
      IOWeight = 10;
      MemoryHigh = "5G";
      MemoryMax = "7G";
      MemorySwapMax = "512M";
      StateDirectory = "dagger-mr-v1";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "dagger-mr-v1";
      RuntimeDirectoryMode = "0700";
      WorkingDirectory = state;
      Restart = "always";
      RestartSec = 15;
      TimeoutStartSec = 240;
      TimeoutStopSec = 60;
      ExecStartPre = pkgs.writeShellScript "prepare-dagger-mr-v1" ''
        set -eu
        ${pkgs.coreutils}/bin/mkdir -p -m 0700 ${state}/home ${state}/state ${socketDir}
        if [ -S ${socket} ]; then ${pkgs.coreutils}/bin/unlink ${socket}; fi
      '';
      # Privileges are confined to build-mr's user namespace. No host
      # daemon, signing material or protected engine storage is mounted.
      ExecStart = lib.concatStringsSep " " [
        "${podmanCmd} run --replace --rm --pull=missing --name ${name}"
        "--privileged --cgroups=split --cgroupns=private"
        "-e GOMAXPROCS=4 -e GOMEMLIMIT=1800MiB -e DO_NOT_TRACK=1 -e DAGGER_NO_NAG=1"
        "-v ${state}/state:/var/lib/dagger"
        "-v ${socketDir}:/run/pilot"
        "-v ${engineJson}:/etc/dagger/engine.json:ro"
        "-v /etc/ssl/certs/step-ca-root.crt:/etc/dagger/certs/step-ca-root.crt:ro"
        image
        "--addr unix:///run/pilot/engine.sock"
      ];
      ExecStartPost = pkgs.writeShellScript "wait-for-dagger-mr-v1" ''
        set -eu
        for _ in {1..400}; do
          if [ -S ${socket} ]; then
            ${pkgs.coreutils}/bin/chmod 0600 ${socket}
            exit 0
          fi
          ${pkgs.coreutils}/bin/sleep 0.5
        done
        echo "Dagger MR pilot did not open ${socket}" >&2
        exit 1
      '';
      ExecStop = "${podmanCmd} stop --ignore --time 30 ${name}";
    };
  };
}
