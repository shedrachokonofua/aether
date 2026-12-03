#!/bin/sh
# CI helper: run a command with tools taken from the nixpkgs revision pinned
# in flake.lock, without building the whole dev shell.
#
# Usage: sh scripts/ci-nix-run.sh <package>... -- <command> [args...]
set -eu
rev="$(nix eval --raw --impure --expr 'let l = builtins.fromJSON (builtins.readFile ./flake.lock); in l.nodes.${l.nodes.root.inputs.nixpkgs}.locked.rev')"
pkgs=""
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
  pkgs="$pkgs github:NixOS/nixpkgs/$rev#$1"
  shift
done
[ "${1:-}" = "--" ] && shift
# shellcheck disable=SC2086
exec nix shell $pkgs --command "$@"
