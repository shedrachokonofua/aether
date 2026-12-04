# Notifications stack

ntfy, Apprise API and the SES mail relay moved to NixOS on 2026-12-04. The
host is defined in `nix/hosts/niobe/notifications-stack` and
`tofu/home/notifications_stack.tf`; deploy with
`task configure:notifications-stack`.

What remains here are the Matrix playbooks and templates from when this guest
was the messaging stack.
