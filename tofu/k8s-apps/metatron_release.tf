# Routine Metatron chart and image pins, split out of owner-approval-gated
# `metatron.tf` (same pattern as `cicada.tf`) so release bumps auto-land while
# RBAC, secrets, CNPG, CNPs, and Kyverno rules remain gated.
locals {
  metatron_release = "5ef00abe4dbd3a3ae3c6517f616dbb6ccb69e3e4"
  # so/metatron main 5ef00abe. It reads IPv4 and IPv6 Zeek addresses and contains
  # 923a3ddc (intents 118, 125 and 151). Replace only with a build of so/metatron
  # main that contains 5ef00abe. On a merge conflict, keep this release and digest.
  metatron_image_digest            = "sha256:dc7e23bee20bc0e029094115106232563f35e309e90472040461e9bf711deedc"
  metatron_interactsh_image_digest = "sha256:b635930764c12f106a03cdbf395d32c9425903fa1b4c035dfad7d251edfdcdd6"
  metatron_kali_image_digest       = "sha256:a76d6a363554a89fa376ebf02c1a115dc5d1535d0a66e25c56d7c351a7829dc8"
}
