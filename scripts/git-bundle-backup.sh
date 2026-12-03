#!/usr/bin/env bash
# Upload a full-history git bundle of this repo to the offsite S3 bucket.
#
# A bundle is one file that `git clone` reads directly, so recovering the repo
# (IaC, SOPS files, history) needs only AWS access and git:
#
#   aws s3 cp s3://aether-home-offsite-backup/git-bundles/aether.bundle .
#   git clone aether.bundle aether
#
# The key is fixed; bucket versioning keeps every earlier upload. The object
# sits outside the restic/ prefixes, so it stays in STANDARD storage and is
# readable immediately (the restic data is in Deep Archive).
#
# Usage: task backup:git-bundle [-- --dry-run]
set -euo pipefail

BUCKET="${AETHER_BUNDLE_BUCKET:-aether-home-offsite-backup}"
PREFIX="${AETHER_BUNDLE_PREFIX:-git-bundles}"
NAME="${AETHER_BUNDLE_NAME:-aether}"
REGION="${AWS_REGION:-us-east-1}"
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bundle="$tmp/$NAME.bundle"

# HEAD plus branches and tags. Without HEAD in the bundle, `git clone` of it
# checks nothing out. Remote-tracking refs and stashes are local state, not
# something a restore should bring back.
git bundle create "$bundle" HEAD --branches --tags >/dev/null 2>&1
git bundle verify "$bundle" >/dev/null 2>&1

commit="$(git rev-parse HEAD)"
branch="$(git rev-parse --abbrev-ref HEAD)"
sha256="$(sha256sum "$bundle" | cut -d' ' -f1)"
size="$(wc -c < "$bundle" | tr -d ' ')"
key="$PREFIX/$NAME.bundle"

echo "bundle:  $NAME.bundle ($size bytes, sha256 $sha256)"
echo "source:  $branch @ $commit"
echo "target:  s3://$BUCKET/$key"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "dry run: bundle built and verified, nothing uploaded"
  exit 0
fi

# --checksum-algorithm makes S3 verify the bytes it stored against the bytes sent.
aws s3 cp "$bundle" "s3://$BUCKET/$key" \
  --region "$REGION" \
  --only-show-errors \
  --checksum-algorithm SHA256 \
  --metadata "commit=$commit,branch=$branch,sha256=$sha256"

remote_size="$(aws s3api head-object --region "$REGION" --bucket "$BUCKET" --key "$key" \
  --query ContentLength --output text)"
if [ "$remote_size" != "$size" ]; then
  echo "ERROR: uploaded object is $remote_size bytes, expected $size" >&2
  exit 1
fi

version="$(aws s3api head-object --region "$REGION" --bucket "$BUCKET" --key "$key" \
  --query VersionId --output text)"
echo "uploaded: version $version"
echo "restore:  aws s3 cp s3://$BUCKET/$key . && git clone $NAME.bundle $NAME"
