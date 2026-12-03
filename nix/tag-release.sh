#!/usr/bin/env bash
#
# Create the annotated release tag for the current commit.
#
#   ./nix/tag-release.sh --dry-run    # print the tag that would be created
#   ./nix/tag-release.sh              # create it (local only; push separately)
#
# The tag is derived from two sources so the two cannot drift:
#   nix/VERSION        the release identity, e.g. "2026.11.30+bunq.1"
#   git rev-parse      the commit the working tree is on
# giving  v<VERSION>.g<shortsha>  ->  v2026.11.30+bunq.1.g59a2337
#
# Provenance-first: `v2026.11.30` (no suffix) would mean upstream, so every fork
# release carries `+bunq.<n>` and the commit. The tag message records the base
# commit, the Gemfile.lock hash and the gemset marker, which is what an incident
# needs when the deployed version is in question.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

dry_run=false
[ "${1:-}" = "--dry-run" ] && dry_run=true

if [ ! -f nix/VERSION ]; then
  echo "tag-release: nix/VERSION is missing" >&2
  exit 1
fi

version=$(tr -d '[:space:]' < nix/VERSION)
case "$version" in
  *+bunq.* | *.bunq.*) ;;
  *)
    echo "tag-release: nix/VERSION must be a fork release (<upstream>+bunq.<n> or .bunq.<n>), got '$version'" >&2
    exit 1
    ;;
esac

sha=$(git rev-parse --short HEAD)
tag="v${version}.g${sha}"

# A release must describe committed Nix state: an uncommitted flake/nix tree would
# make the tag lie about what deployers get.
if [ -n "$(git status --porcelain -- flake.nix nix/)" ]; then
  echo "tag-release: flake.nix / nix/ have uncommitted changes; commit them first" >&2
  git status --porcelain -- flake.nix nix/ >&2
  exit 1
fi

if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  echo "tag-release: tag $tag already exists" >&2
  exit 1
fi

lock_sha=$(sha256sum Gemfile.lock 2>/dev/null | cut -d' ' -f1 || echo "<missing>")
gemset_marker=$(head -1 nix/gemset.nix | sed 's/^# //')

message=$(cat <<EOF
sure $version (fork release)

base commit:   $(git rev-parse HEAD)
tag:           $tag
Gemfile.lock:  sha256:$lock_sha
gemset:        $gemset_marker
EOF
)

if $dry_run; then
  echo "dry-run: would create $tag"
  echo "$message"
  exit 0
fi

git tag -a "$tag" -m "$message"

# The tag must name the commit it points at: VERSION and the tree agree only if
# the derived name survives a round-trip through git.
resolved=$(git rev-parse --short "$tag^{commit}")
if [ "$resolved" != "$sha" ]; then
  echo "tag-release: $tag resolves to $resolved, expected $sha" >&2
  git tag -d "$tag" >/dev/null
  exit 1
fi

echo "created $tag (resolves to $resolved)"
echo "push with: git push fork $tag"
