# Routine Daimyo chart, CRD, and image pins, split out of owner-approval-gated
# `daimyo.tf` (same pattern as `metatron_release.tf`) so release bumps can merge
# without owner approval while RBAC, secrets, CNPs, and image repositories stay
# gated. Checked by `scripts/ci-yuba-release-pins.bb`: bare 40-hex commit SHAs
# and `sha256:<64-hex>` digests only.
locals {
  # Pinned so/daimyo main commit SHA for chart `0.1.0-g<sha>` and CRDs.
  # 70a23bc9 (main pipeline 36034, chart:publish 139460): restricted Git writes on molecule (!219),
  # model gateway grant (!126, not configured here) and the agents/workflows CRD fields for both.
  daimyo_chart_release = "70a23bc9a606a7226bc228ab2aa7a196bdddedc7"
  daimyo_crd_release   = "70a23bc9a606a7226bc228ab2aa7a196bdddedc7"

  # Server digest (chart helpers treat a `sha256:`-prefixed tag as `repo@sha256:...`).
  # 70a23bc9 (main pipeline 36034, server job 139455): restricted Git writes (!219), slot-loss (!202),
  # approval withdrawal, bounded transfers (!220), command deadline (!214). Non-additive migration 0169.
  daimyo_server_tag = "sha256:93a4e18e34273fa1e121b5033005da4b0092d11b247729ccde57e75f4fcabfbe"

  # Sidecar digest.
  # 70a23bc9 (main pipeline 36034, build:daimyo-sidecar job 139457): model gateway route, journal
  # upload retry, slot identity check in daimyo-exec.
  daimyo_sidecar_tag = "sha256:78069c21a57639b683ffdad4d8b4ed484d463c806d7f3c491f93bab9888e4f63"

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
