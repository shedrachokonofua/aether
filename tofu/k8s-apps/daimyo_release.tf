# Routine Daimyo chart, CRD, and image pins, split out of owner-approval-gated
# `daimyo.tf` (same pattern as `metatron_release.tf`) so release bumps can merge
# without owner approval while RBAC, secrets, CNPs, and image repositories stay
# gated. Checked by `scripts/ci-yuba-release-pins.bb`: bare 40-hex commit SHAs
# and `sha256:<64-hex>` digests only.
locals {
  # Pinned so/daimyo main commit SHA for chart `0.1.0-g<sha>` and CRDs.
  # b0b7efe8 (main pipeline 36930, chart:publish 144851, sha256:9ca43111...):
  # merges !239 (sandbox-prepare-v1 !221 + migrations 0171-0174 !245), intent #360
  # (additive 0170 + opt-in auditExport/storageCheck chart defaults), and !225 (Agent CRD plan).
  # Only daimyo-agents.yaml changed among the 6 CRDs; applied before helm_release.daimyo.
  daimyo_chart_release = "b0b7efe817ee2ca958202c6f22e3e890e62db937"
  daimyo_crd_release   = "b0b7efe817ee2ca958202c6f22e3e890e62db937"

  # Server digest (chart helpers treat a `sha256:`-prefixed tag as `repo@sha256:...`).
  # 62f9cf18 (so/daimyo!256, main pipeline 37121, build:daimyo-server 145820):
  # pin launch inputs once and sign downloads before every backend attempt under the
  # start lease (also includes 89b435a6: runner cut reasons and open tool calls).
  # Zero changed files vs tested MR head 8b6e1b7e (pipeline 37034 passed).
  # No migrations since b0b7efe8 (0170-0174 already applied).
  # Way back: revert this file to sha256:1df76094cb9058a721c163399ef0b62b5cefc2bf938f19ee4f4a59a16e59631f (b0b7efe8).
  daimyo_server_tag = "sha256:c4af841a15d481b675550c106ab09e1c2f54ad2307c5ea8249540bdeb5d9794e"

  # Sidecar digest.
  # b0b7efe8 (main pipeline 36930, build:daimyo-sidecar 144848): rebuilt at b0b7efe8.
  daimyo_sidecar_tag = "sha256:80e6d10971c42eb11f6673d6b11a56fb6cd4581e083e233671c7ad4330b84f39"

  # Static musl Nix 2.34.10 runtime image (68139604, main pipeline 19954 build:daimyo-nix).
  daimyo_nix_tag = "sha256:9f6c18635936cc6fb39e506162441f13adc3628145c19c950166f1f868a0c6d9"

  # Harness images (image repository paths stay in gated `daimyo.tf`).
  # claude-code: rolled to 691d97e1 in commit 9fc080e2 (after b942a3af pipeline 29180 job 110326).
  daimyo_harness_claude_code_digest = "sha256:881d3e5dc7cc03ec5c43f3e5a1eedad98506eace68355e4661c23d91a5c92ebe"

  # omp: rolled to 691d97e1 in commit 9fc080e2 (after bdfa92ea).
  daimyo_harness_omp_digest = "sha256:8d6bdb605ea3ac7392aa1f5ea2b41afdb7305987b36872728249e27e841d5c5a"

  # strands and workflow-runner: rolled to 691d97e1 in commit 9fc080e2 (after ed4aaf4c pipeline 29495).
  daimyo_harness_strands_digest         = "sha256:090792e2fedde03c9288384976bbe1d542cf3033f29ee99bf0abbcd9a88a2a61"
  daimyo_harness_workflow_runner_digest = "sha256:e52b02411ff4b9c22abce8793a1b66f754fac2babf3e5579ac9135b298130501"

  # omp-dev: rolled to 691d97e1 in commit 9fc080e2 (after bdfa92ea).
  daimyo_harness_omp_dev_digest = "sha256:bf40a695f91fc40d21bc5fcd6557d29751945b7f0dfdec27dbd1300b5c676601"

  # agy: rolled to 691d97e1 in commit 9fc080e2 (after ed4aaf4c pipeline 29495).
  daimyo_harness_agy_digest = "sha256:5dd7c542e3ebb3bcefbe25d67be50bc4bdf946920e26b60ca53810fce31c228e"

  # d7e6ec1 echo (pipeline 6422): org personal's echo, attested there.
  daimyo_echo_digest = "sha256:fcc3058613f355cefa107d20b1df31f1198fe266d121ebc342190cb47b4a4ca3"

  # 7eaeb9c echo (pipeline 6741, current Python SDK: prompt cancel, no null data part): org qa's echo, attested in qa.
  daimyo_qa_echo_digest = "sha256:95af48a0d5280015793bc4c89ed2d105c38a9598453db11cb897540dc36cd22c"

  # dev-sandbox be26e7f0 (so/dev-sandbox pipeline 19268): NixOS 25.11 personal dev sandbox image.
  daimyo_dev_sandbox_digest = "sha256:6aaed8b665004a0e6ab6f47c4cbd8f9633e0700d762cc981c9d4ccccfb8e56b8"

  # notes-agent fd7ec0f (pipeline 6857): attested for personal 2026-10-14.
  daimyo_notes_agent_digest = "sha256:2e092d62bb4ddfded12942ddf5adf090cd7ac0a73695d85485350ea885cdfd9b"
}
