#!/bin/sh
# CI helper: run a command with tools taken from the nixpkgs revision pinned
# in flake.lock, without building the whole dev shell.
#
# Uses the LAN Nix cache (nix-cache.home.shdr.ch) with fallback to
# cache.nixos.org, and reuses /var/cache/ci-xdg (falling back to /cache/xdg
# until build-stack mounts the shared host dir) so nixpkgs flake tarballs are
# not re-unpacked on every job.
#
# Usage: sh scripts/ci-nix-run.sh <package>... -- <command> [args...]
set -eu

if [ -z "${XDG_CACHE_HOME:-}" ]; then
  if [ -d /var/cache/ci-xdg ] && [ -w /var/cache/ci-xdg ]; then
    export XDG_CACHE_HOME=/var/cache/ci-xdg
  elif [ -d /cache ] && [ -w /cache ]; then
    export XDG_CACHE_HOME=/cache/xdg
    mkdir -p "$XDG_CACHE_HOME"
  fi
fi

extra_nix_cfg="extra-substituters = https://nix-cache.home.shdr.ch
extra-trusted-public-keys = nix-cache.home.shdr.ch:BA5cmYbaozhF1DkvUP1pD1dTiV8B/xMv2HSj/ve5XmI=
fallback = true
connect-timeout = 5"
case "${NIX_CONFIG:-}" in
  *nix-cache.home.shdr.ch*) ;;
  "") NIX_CONFIG="experimental-features = nix-command flakes
$extra_nix_cfg" ;;
  *) NIX_CONFIG="$NIX_CONFIG
$extra_nix_cfg" ;;
esac
export NIX_CONFIG

rev="$(nix eval --raw --impure --expr 'let l = builtins.fromJSON (builtins.readFile ./flake.lock); in l.nodes.${l.nodes.root.inputs.nixpkgs}.locked.rev')"
pkgs=""
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
  pkgs="$pkgs github:NixOS/nixpkgs/$rev#$1"
  shift
done
[ "${1:-}" = "--" ] && shift
# shellcheck disable=SC2086
exec nix shell $pkgs --command "$@"
