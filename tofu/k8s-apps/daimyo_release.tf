# Routine Daimyo chart, CRD, and image pins, split out of owner-approval-gated
# `daimyo.tf` (same pattern as `metatron_release.tf`) so release bumps can merge
# without owner approval while RBAC, secrets, CNPs, and image repositories stay
# gated. Checked by `scripts/ci-yuba-release-pins.bb`: bare 40-hex commit SHAs
# and `sha256:<64-hex>` digests only.
locals {
  # Pinned so/daimyo main commit SHA for chart `0.1.0-g<sha>` and CRDs.
  # 1cc148b0 (main pipeline 38103, chart:publish 150957, sha256:d9896a27...):
  # lease-group wait metrics by operation, per-operation harness.systemPrompt
  # suffix (daimyo-agents.yaml), OIDC issuer discovery singleflight coalescing,
  # stop retrying closed-session 409 job snapshots (zero SQL migrations vs d4e1d7e5),
  # plus workflow admission deadline logs (624).
  # Changed CRDs vs d4e1d7e5: daimyo-agents.yaml.
  # Way back (chart/CRDs): revert to d4e1d7e51b9af8b0c6823988642e07af619ccdca.
  # (DB has migrations 0175-0181; never revert earlier than d4e1d7e5.)
  daimyo_chart_release = "1cc148b0a60da592e4ef3ed377e94a88354ef996"
  daimyo_crd_release   = "1cc148b0a60da592e4ef3ed377e94a88354ef996"

  # Server digest (chart helpers treat a `sha256:`-prefixed tag as `repo@sha256:...`).
  # 1cc148b0 (main pipeline 38103, build:daimyo-server 150952).
  # Way back: revert to sha256:ec06e2cbcd842f7aa6e3c63f27e5f90d82fc581d8a701cd8e164e1fe5f86ebc4 (d4e1d7e5).
  daimyo_server_tag = "sha256:9905b31c4ea70b8fbb55036a51d8ff293367c100f0aa4cebcdb519d102b127a8"

  # Sidecar digest.
  # 1cc148b0 (main pipeline 38103, build:daimyo-sidecar 150954).
  # Way back: revert to sha256:029e2e1647de552bade1cfdb165d749ea792dce1dbdcc97e50d7ffdaa21d76f5 (d4e1d7e5).
  daimyo_sidecar_tag = "sha256:e544d164977f7246c3e37acfc35bd472695a8cab34d4d70c2a1576efd93f9ed0"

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
