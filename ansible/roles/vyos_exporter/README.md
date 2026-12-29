# vyos_exporter

Installs `vyos-exporter` and its `kea-helper` on the home router
(`aether-home-router`): a pinned release from the GitLab generic package
registry (version + SHA-256, never `latest`), verified on download. The role
installs both binaries, the config, the sudo rules and `vyos-exporter.service`,
keeps them under `/config/vyos-exporter` for image updates, and restarts the
service. The router's OTel collector scrapes `127.0.0.1:9612`.

Wired via `ansible/playbooks/home_router/configure_vyos_exporter.yml`
(`task configure:vyos-exporter`). `task deploy:vyos-exporter` and
`ansible/playbooks/home_router/site.yml` also run that playbook, so each of
them installs the pinned release.

## Gate

A merge does not install the exporter. A merged pin, a green pipeline or a
successful `yuba-apply` job is not evidence of router activation.

The owner must authorize the cutover and the rollback drill before anyone runs
the playbook, directly or through a task. The rollback command connects to the
router, so it is under the same gate. The deployment stays pending in
`docs/todos.md` until the cutover and the drill are authorized and verified.

## Releases

| Version             | File                        | SHA-256                                                            |
| ------------------- | --------------------------- | ------------------------------------------------------------------ |
| `v0.1.3` (pin)      | `vyos-exporter-linux-amd64` | `04da4b53621cda647040cf1dbe7918943da54bbf4d85230bcf91fa6ebce7e132` |
| `v0.1.3` (pin)      | `kea-helper-linux-amd64`    | `2a1f47b22a88fbf5ef8471a9462e1abb8659f33e3d346ba1983763e00076217f` |
| `v0.1.2` (rollback) | `vyos-exporter-linux-amd64` | `3879d8f742a8d7971839a54e07f7d43406a631c89883694e0bed145dd7819f50` |
| `v0.1.2` (rollback) | `kea-helper-linux-amd64`    | `a9133fdf95868f3fe117682a00d8a42da00c2425e689df5393de1105b00904d5` |

## Rollback

Run this from the repository root in the Nix dev shell. `ANSIBLE_CONFIG` is the
value that `Taskfile.yml` sets for tasks.

```sh
export ANSIBLE_CONFIG=./ansible/ansible.cfg
ansible-playbook ansible/playbooks/home_router/configure_vyos_exporter.yml -e vyos_exporter_version=v0.1.2 -e vyos_exporter_sha256=3879d8f742a8d7971839a54e07f7d43406a631c89883694e0bed145dd7819f50 -e vyos_exporter_kea_helper_sha256=a9133fdf95868f3fe117682a00d8a42da00c2425e689df5393de1105b00904d5
```

Use the command, not `task configure:vyos-exporter`: the task does not pass
extra arguments. The extra variables override the pin for this one run only.
If the router stays on v0.1.2, revert the pin in `defaults/main.yml` on main.
Without that revert, the next run installs v0.1.3 again. The command does not
wait for the revert to merge.

## Cutover and rollback drill

Do these steps in order, after the owner authorizes them.

1. Before any router change, download both files of v0.1.3 and v0.1.2 and check
   their SHA-256 values. Each of the four lines must report `OK`.

   ```sh
   dir=$(mktemp -d)
   base=https://gitlab.home.shdr.ch/api/v4/projects/so%2Fvyos-exporter/packages/generic/vyos-exporter
   for version in v0.1.3 v0.1.2; do
     mkdir "$dir/$version"
     for file in vyos-exporter-linux-amd64 kea-helper-linux-amd64; do
       curl -fsS -o "$dir/$version/$file" "$base/$version/$file"
     done
   done
   (cd "$dir" && sha256sum --check --strict) <<'SUMS'
   04da4b53621cda647040cf1dbe7918943da54bbf4d85230bcf91fa6ebce7e132  v0.1.3/vyos-exporter-linux-amd64
   2a1f47b22a88fbf5ef8471a9462e1abb8659f33e3d346ba1983763e00076217f  v0.1.3/kea-helper-linux-amd64
   3879d8f742a8d7971839a54e07f7d43406a631c89883694e0bed145dd7819f50  v0.1.2/vyos-exporter-linux-amd64
   a9133fdf95868f3fe117682a00d8a42da00c2425e689df5393de1105b00904d5  v0.1.2/kea-helper-linux-amd64
   SUMS
   ```

2. On the router, record the installed version:
   `/usr/local/bin/vyos-exporter --version`.
3. Install v0.1.3 with `task configure:vyos-exporter`.
4. Verify v0.1.3.
5. Run the rollback command and verify v0.1.2.
6. Install v0.1.3 again with `task configure:vyos-exporter` and verify it,
   including the lease failure check.

## Verification

An active service is not sufficient. The playbook only checks that the unit is
active. At each verification, note the UTC time when the install ended, then
check all of these:

1. On the router, `/usr/local/bin/vyos-exporter --version` shows the expected
   first line: `vyos-exporter 0.1.3 (3b8341aafad8)` or
   `vyos-exporter 0.1.2 (f34e745e9d4a)`.
2. On the router, `curl -fsS http://127.0.0.1:9612/readyz` succeeds. This alone
   does not show that DHCP data is current.
3. ClickHouse has exporter records that are newer than the install, with the
   expected version (`0.1.3` or `0.1.2`, without `v`):

   ```sql
   SELECT Attributes['version'] AS version, count() AS samples, max(TimeUnix) AS latest
   FROM otel.otel_metrics_gauge
   WHERE ServiceName = 'vyos-exporter'
     AND MetricName = 'vyos_exporter_build_info'
     AND TimeUnix > toDateTime('<install end, UTC>', 'UTC')
   GROUP BY version
   ```

### Lease failure check (last step only)

While the lease command (`show_server_leases`) fails, both of these results must
be in the same time window after the last install:

- ClickHouse has new pool samples:

  ```sql
  SELECT count() AS samples, min(TimeUnix) AS first, max(TimeUnix) AS latest
  FROM otel.otel_metrics_gauge
  WHERE ServiceName = 'vyos-exporter'
    AND MetricName = 'vyos_dhcp_pool_utilization_ratio'
    AND TimeUnix BETWEEN toDateTime('<window start, UTC>', 'UTC')
                     AND toDateTime('<window end, UTC>', 'UTC')
  ```

- The exporter log has a `command failed` line with the operation name, exit
  code and safe error class. The operation name of the lease command is
  `dhcp_leases_v4`. On the router, with times in the router's time zone:

  ```sh
  sudo journalctl --all -u vyos-exporter.service --since '<window start>' --until '<window end>' \
    | grep 'command failed' | grep dhcp_leases_v4
  ```

If the lease command does not fail in the window, this check is not done and the
deployment stays pending. Do not break the router to cause the failure.

Evidence must contain no IP address, MAC address or host name of a client. Copy
only the version output, the `readyz` result, the query results above and, from
the `command failed` line, the time, `operation`, `exit_code` and `error`.

## Container bundle

`router/exporter` still packages v0.1.2. Its `host-init` script compares its
binaries with the installed ones and stops when they differ. Thus that bundle
does not install v0.1.3, and it cannot be staged over a v0.1.3 installation
until it is updated.

## Updating the pin

Bump `vyos_exporter_version`, `vyos_exporter_sha256` and
`vyos_exporter_kea_helper_sha256` in `defaults/main.yml` from the release's
`SHA256SUMS` file. Update the releases, rollback command and drill above, then
redeploy under the gate.
