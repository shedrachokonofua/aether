# Home router

Keep the router in preview until the owner authorizes the last rollout wave.
Only Cicada drives a production release. A successful guest test does not
authorize an apply, direct SSH access or a live cutover.

## Candidate

Run from the repository root using the Nix development shell.

```sh
nix develop --command ./router/test
nix develop --command ./router/test-probe
nix shell --inputs-from . nixpkgs#go --command bash -c 'cd router/exporter && go test -race ./... && go vet ./...'
nix develop --command ./router/render --parity "$SANITIZED_SNAPSHOT"
```

`render` emits one candidate for Yuba from the configuration templates,
`config/vm.yml` and the collector version in `config/otel-collector-image.txt`.
The renderer invokes no playbooks and reads no secret files. The migration
test independently checks every active declaration in the former main,
four firewall, collector and snapshot playbooks. The optional personal
WireGuard branch is selected only by the existing inventory flag.

The router builds a full VyOS ConfigTree and prunes undeclared branches.
`config.require` lists existing nodes that must be present. These include
the image admin, PPPoE credentials, WireGuard identity, externally
provisioned site endpoints and the image's management addresses.
`preserve` covers device-specific hardware, platform defaults and
Metatron's dynamic containment addresses. No retained secret values cross
the SSH connection. Those fields are outside the scope of credential
rotation in this deployment. A missing required field aborts the plan.

The parity check takes a local, sanitized export of the latest good
`network.router_config_snapshots` record used by `scripts/router-drift.py`.
It checks both directions and reports counts by section. Exit 0 means
exact coverage, 1 means a difference and 2 means invalid input. An
unmasked encrypted password makes a snapshot invalid. Never commit a
snapshot or print a raw configuration into job logs.

The initial 889-line snapshot has 837 exact matches and 51 retained lines.
The old collector image tag differs from the declared tag. The 25 exporter
lines are planned additions. Re-run on a fresh sanitized snapshot before
release. Review any extra deletions. Reconcile the image tag and stage the
exact image locally before enabling the stack.

## Commit and verification

The stack pins both the server key and the existing user CA. Yuba uses
only a matching user certificate. A fresh connection must work after
activation. The image's CA-trust ExecStartPre hook is required. Yuba
replays it and restarts sshd on login or SSH changes. Use reboot rollback
for such changes because a soft reload can regenerate sshd again.

Yuba holds the router lock from the second comparison through readback.
A pending commit, unsaved change, missing image or changed preview stops
the operation. On success the order is commit-confirm 5, a fresh SSH CA
login, container image and health checks, the runner probe, confirm, save,
then running and saved readback. The runner checks the gateway, reachability
across VLANs, internal and external DNS answers and a TLS 204 response.
The management runner has a separate default route via Gigahub, so Internet
reachability alone cannot attest VyOS forwarding. Failed checks leave the
native timer armed. A lost connection is an unknown outcome until readback.

Keep the existing redacting snapshot producer and hourly task. The
collector still mounts its separate drift channel and the exporter spool.
Do not disarm the manual gate until a real release demonstrates fresh,
redacted snapshots and observation delivery through ClickHouse.

## Exporter image prerequisite

The existing v0.1.2 release ships static Linux binaries. A scratch image
contains the verified exporter and a small local command adapter. It runs
as UID/GID 65532 without added capabilities, host PID access, host config
or a Podman socket. Only state and observations are writable host mounts.
The readiness command checks the loopback endpoint and a real host read.
VyOS encodes the check as a shell command. The image provides a handler for
the exact `-c ready` invocation and contains no shell interpreter.

The separate source service uses the old unprivileged exporter account
and its original sudoers rules. Its private Unix socket accepts a
one-byte operation ID. Each known ID maps to fixed read-only arguments.
No variable host command is accepted. The exporter hashes its config input
for a revision-change signal. It now sees a digest file, so expect one
revision label change during migration. It never receives raw config.boot.

The approved release pipeline must prepare the following prerequisites
before allowing Yuba to apply the native configuration.

1. Obtain the pinned v0.1.2 Generic Package artifacts from an authorized
   release source. Run `router/exporter/package <release-dir> <new-output-dir>`
   with Go on the PATH (`nix shell --inputs-from . nixpkgs#go`; the
   development shell has none). Packaging checks both published SHA-256 values
   and produces the exact image context, restricted reader and unit files.
   It has no deployment action.
2. Build the context using the supplied Containerfile on amd64, with no
   network or pulls. Import the resulting `localhost/vyos-exporter:v0.1.2-1`
   into the router image's local Podman storage. Verify its digest against
   the release record. Never reassign this tag to a different build.
3. Stage the verified package, owned by root, at
   `/config/vyos-exporter/container`. Keep the legacy release, sudoers,
   service, config and binaries available for rollback. The existing
   `/config/vyos-exporter/install-systemd.sh` boot hook should delegate
   to the bundle's `host-init` in place of the old unconditional restart.
   The hook verifies the staged files, checks the legacy release, installs
   the restricted account, group, service, path guard and two drop-ins.
   Reserve UID/GID 65532 for the container. On image replacement verify
   that the mount directories exist before loading VyOS config.
4. The native unit stops the old listener and takes ownership of its spool.
   The legacy service condition defers to the generated Quadlet. The path
   guard watches for Quadlet removal so rollback can return the listener
   and spool to the old service. Check that exactly one owner serves
   `127.0.0.1:9612/readyz`, the per-collector error counts, and accepted
   records downstream. Do not retire the old release before rollback proof.

The Packer and Proxmox lifecycle playbooks stay on their existing manual
path. None of the bootstrap files here authorizes a production change.
