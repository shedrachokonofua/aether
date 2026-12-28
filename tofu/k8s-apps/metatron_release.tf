# Routine Metatron chart and image pins, split out of owner-approval-gated
# `metatron.tf` (same pattern as `cicada.tf`) so release bumps auto-land while
# RBAC, secrets, CNPG, CNPs, and Kyverno rules remain gated.
locals {
  metatron_release = "43f4f9df362a34532ac0b3a4bf7460bb86a701b6"
  # so/metatron main 43f4f9df (pipeline 34080, job build-image 130471). It
  # contains prowler_aws_iam_audit_sql (reads aether.cloudtrail_events and
  # otel.otel_logs) and contains 5ef00abe. Replace only with a build of
  # so/metatron main that contains 43f4f9df. On a merge conflict, keep this
  # release and digest.
  metatron_image_digest            = "sha256:fa58e028901b911d7ec81add1942b58a8757718359068f1269a182be869772b7"
  metatron_interactsh_image_digest = "sha256:b635930764c12f106a03cdbf395d32c9425903fa1b4c035dfad7d251edfdcdd6"
  metatron_kali_image_digest       = "sha256:a76d6a363554a89fa376ebf02c1a115dc5d1535d0a66e25c56d7c351a7829dc8"
}
