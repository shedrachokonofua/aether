# Routine Metatron chart and image pins, split out of owner-approval-gated
# `metatron.tf` (same pattern as `cicada.tf`) so release bumps auto-land while
# RBAC, secrets, CNPG, CNPs, and Kyverno rules remain gated.
locals {
  # so/metatron main: chart:publish 149818 (pipeline 37874) published both charts.
  # Use only a published descendant of b9ab34d1 to retain the guest probe deny rule.
  metatron_release = "b9ab34d1d5820b12e21926d4900974fc1242c447"

  # Chart publication does not establish image provenance. Check each image's
  # latest successful build on main through the selected chart commit.
  # Server:     43f4f9df362a34532ac0b3a4bf7460bb86a701b6 (pipeline 34080, build-image 130471)
  # Interactsh: 33c41703ad72fb4f0ef0470a6d8fef6db319b877 (pipeline 28123, build-interactsh 107025)
  # Kali:       33c41703ad72fb4f0ef0470a6d8fef6db319b877 (pipeline 28123, build-kali 107024)
  metatron_image_digest            = "sha256:fa58e028901b911d7ec81add1942b58a8757718359068f1269a182be869772b7"
  metatron_interactsh_image_digest = "sha256:64be213ade85dea4bcf13529d1066103de7e808427c80ea02ec59fbf6f298b86"
  metatron_kali_image_digest       = "sha256:8a4135f0ce61f154749386712a13c26232dc067963c937f484fa0e690b37c46a"
}
