# Routine Metatron chart and image pins, split out of owner-approval-gated
# `metatron.tf` (same pattern as `cicada.tf`) so release bumps auto-land while
# RBAC, secrets, CNPG, CNPs, and Kyverno rules remain gated.
locals {
  metatron_release = "e2980bd352196ef2db1bfdc1f342edc839d9c718"
  # so/metatron main 923a3ddc, contains intents 118, 125 and 151. Replace only with a
  # build of so/metatron main that contains this commit. On a merge conflict, keep
  # this digest.
  metatron_image_digest            = "sha256:769ba9c7e8fdf46c67bf9b3fea03dfe50d5e3e447e55fa8421491c04fd293b7a"
  metatron_interactsh_image_digest = "sha256:b635930764c12f106a03cdbf395d32c9425903fa1b4c035dfad7d251edfdcdd6"
  metatron_kali_image_digest       = "sha256:a76d6a363554a89fa376ebf02c1a115dc5d1535d0a66e25c56d7c351a7829dc8"
}
