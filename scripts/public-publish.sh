#!/usr/bin/env bash
# Publish the sanitized snapshot to the public repo.
#
# The public repo's main branch is a chain of snapshot commits, one per
# publish, with none of the private history. Each carries the subject lines of
# the private commits it adds and a Source-Commit trailer. This script:
#   1. reads the public main and refuses to build on it unless every commit in
#      it is a snapshot commit or is listed in scripts/public-adopted-commits
#   2. runs scripts/public-export.sh --commit, which builds the snapshot of
#      <ref>, runs the leak guards, and records it as a child of the public main
#   3. pushes that commit, fast-forward only
#
# Usage: task public:publish [-- --ref <ref>] [--remote <url>] [--replace-history]
#   --ref <ref>        commit to publish (default HEAD)
#   --remote <url>     public repo (default $PUBLIC_MIRROR_URL or the GitHub repo)
#   --replace-history  one-time cutover: publish the snapshot as a new root
#                      commit and force-replace the public main with it
#
# CI runs this on every push to main (.gitlab-ci.yml, job public-mirror).
set -euo pipefail

REMOTE="${PUBLIC_MIRROR_URL:-git@github.com:shedrachokonofua/aether.git}"
BRANCH="${PUBLIC_MIRROR_BRANCH:-main}"
SNAPSHOT_REF="refs/public-export/main"
ADOPTED_FILE="scripts/public-adopted-commits"
REF="HEAD"
REPLACE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --ref) REF="${2:?--ref needs a value}"; shift 2 ;;
    --remote) REMOTE="${2:?--remote needs a value}"; shift 2 ;;
    --replace-history) REPLACE=1; shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

# Identity for snapshot commits (CI has none configured).
if [ -n "${PUBLIC_MIRROR_GIT_NAME:-}" ]; then
  export GIT_AUTHOR_NAME="$PUBLIC_MIRROR_GIT_NAME" GIT_COMMITTER_NAME="$PUBLIC_MIRROR_GIT_NAME"
fi
if [ -n "${PUBLIC_MIRROR_GIT_EMAIL:-}" ]; then
  export GIT_AUTHOR_EMAIL="$PUBLIC_MIRROR_GIT_EMAIL" GIT_COMMITTER_EMAIL="$PUBLIC_MIRROR_GIT_EMAIL"
fi

remote_sha="$(git ls-remote "$REMOTE" "refs/heads/$BRANCH" | cut -f1)"
echo "public:   $REMOTE $BRANCH @ ${remote_sha:-<empty>}"

if [ "$REPLACE" -eq 1 ] || [ -z "$remote_sha" ]; then
  # New root commit: forget any earlier local snapshot chain.
  git update-ref -d "$SNAPSHOT_REF" 2>/dev/null || true
else
  git fetch --quiet --no-tags "$REMOTE" "+refs/heads/$BRANCH:$SNAPSHOT_REF"
  # A snapshot commit carries a Source-Commit trailer (the first ones only had
  # a "sync: <date>" subject). Anything else was pushed to the public repo by
  # someone else: an edit made on GitHub, or private history. Only the commits
  # listed in scripts/public-adopted-commits are accepted.
  adopted=""
  if [ -f "$ADOPTED_FILE" ]; then
    adopted="$(awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$ADOPTED_FILE")"
  fi
  foreign="$(git log --format='%H%x09%(trailers:key=Source-Commit,valueonly,separator=%x20)%x09%s' "$SNAPSHOT_REF" \
    | awk -F'\t' -v adopted="$adopted" '
        BEGIN { n = split(adopted, a, "\n"); for (i = 1; i <= n; i++) ok[a[i]] = 1 }
        $2 == "" && $3 !~ /^sync: / && !($1 in ok) { print substr($1, 1, 8) " " $3 }' | head -3 || true)"
  if [ -n "$foreign" ]; then
    echo "BLOCKED:  the public $BRANCH has commits this script did not publish:" >&2
    echo "$foreign" | sed 's/^/            /' >&2
    echo "          If it is an edit made on the public repo: bring the change into" >&2
    echo "          this repo, then add the commit's full hash to" >&2
    echo "          scripts/public-adopted-commits. The next snapshot overwrites" >&2
    echo "          whatever was not brought over." >&2
    echo "          If it is private history: publish once with --replace-history." >&2
    exit 1
  fi
fi

bash "$repo_root/scripts/public-export.sh" --ref "$REF" --commit

new_sha="$(git rev-parse --verify "$SNAPSHOT_REF")"
if [ "$REPLACE" -eq 1 ]; then
  git push --quiet --force-with-lease="refs/heads/$BRANCH:$remote_sha" "$REMOTE" "$SNAPSHOT_REF:refs/heads/$BRANCH"
else
  git push --quiet "$REMOTE" "$SNAPSHOT_REF:refs/heads/$BRANCH"
fi

live_sha="$(git ls-remote "$REMOTE" "refs/heads/$BRANCH" | cut -f1)"
if [ "$live_sha" != "$new_sha" ]; then
  echo "ERROR: public $BRANCH is at $live_sha, expected $new_sha" >&2
  exit 1
fi
echo "published: $REMOTE $BRANCH @ $new_sha"
