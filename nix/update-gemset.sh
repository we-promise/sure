#!/usr/bin/env bash
#
# Regenerate nix/gemset.nix (one file) from the repository's Gemfile.lock.
#
#   nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command ./nix/update-gemset.sh
#   ./nix/update-gemset.sh --check      # verify the marker, no network needed
#   GEMSET_PLATFORM=aarch64-linux-gnu ./nix/update-gemset.sh
#
# Why a platform is named explicitly: a bundix gemset has one entry per gem, and a
# platform gem (`ffi-1.17.2-x86_64-linux-gnu.gem`) has a different hash than its
# source `.gem`. bundler resolves the platform gem when the lockfile lists that
# platform, so the committed gemset must carry that platform variant — i.e. one
# gemset is valid for one build platform. Regenerate per platform when building
# for another one; the committed file targets GEMSET_PLATFORM (default
# x86_64-linux-gnu).
#
# The generated file carries a `# generated-from-lockfile: sha256:… platform:…`
# header. `checks.<system>.gemset-drift` (and `--check`) compares it with the
# current Gemfile.lock, so a lockfile bump without a regeneration fails instead
# of silently building a stale bundle.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out="$repo_root/nix/gemset.nix"
lockfile="$repo_root/Gemfile.lock"
platform="${GEMSET_PLATFORM:-x86_64-linux-gnu}"

sha_of() { sha256sum "$1" | cut -d' ' -f1; }

marker_sha() {
  sed -n 's/^# generated-from-lockfile: sha256:\([0-9a-f]*\).*$/\1/p' "$out" | head -1
}

if [ "${1:-}" = "--check" ]; then
  want="$(sha_of "$lockfile")"
  have="$(marker_sha)"
  if [ "$want" != "$have" ]; then
    echo "gemset-drift: nix/gemset.nix is not derived from the current Gemfile.lock" >&2
    echo "  Gemfile.lock sha256: $want" >&2
    echo "  gemset marker:       ${have:-<missing>}" >&2
    exit 1
  fi
  exit 0
fi

for tool in bundix bundle python3; do
  command -v "$tool" >/dev/null || {
    echo "error: '$tool' not on PATH; run this under" >&2
    echo "  nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command $0" >&2
    exit 1
  }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp "$repo_root/Gemfile" "$lockfile" "$repo_root/.ruby-version" "$work/"
cd "$work"

# Drop every platform except the target one: bundler then keeps the
# platform-specific spec for gems that ship one.
mapfile -t locked < <(
  sed -n '/^PLATFORMS$/,/^$/p' Gemfile.lock | sed '1d;$d' | tr -d ' \r' | grep -v '^$'
)
drop=()
for p in "${locked[@]}"; do
  [ "$p" = "$platform" ] || drop+=("$p")
done
if [ "${#drop[@]}" -gt 0 ]; then
  bundle lock --remove-platform "${drop[@]}" >/dev/null
fi

bundix >/dev/null

# bundix does not record the gem platform, so bundlerEnv would build
# "<name>-<version>.gem" instead of "<name>-<version>-<platform>.gem".
python3 - Gemfile.lock gemset.nix <<'PY'
import re
import sys

lockfile, gemset = sys.argv[1], sys.argv[2]
locked = {}
for line in open(lockfile, encoding="utf-8"):
    m = re.match(r"^    ([A-Za-z0-9_.-]+) \(([^)]+)\)$", line.rstrip("\n"))
    if not m:
        continue
    name, version = m.groups()
    if re.search(r"-[a-z0-9_]+-[a-z0-9_]+$", version):
        parts = version.split("-")
        for split in range(1, len(parts)):
            candidate = "-".join(parts[split:])
            if candidate.count("-") == 2:
                locked[name] = candidate
                break

if not locked:
    sys.exit(0)

src = open(gemset, encoding="utf-8").read()
for name, platform in sorted(locked.items()):
    pattern = re.compile(
        r"(\n  " + re.escape(name) + r" = \{\n(?:.*?\n)*?    platforms = \[\];\n)"
    )
    match = pattern.search(src)
    if not match:
        raise SystemExit(f"gemset has no entry for platform gem {name}")
    insert = f'    platform = "{platform}";\n'
    if insert in match.group(1):
        continue
    src = src[: match.end()] + insert + src[match.end():]

open(gemset, "w", encoding="utf-8").write(src)
print("platform attributes added:", ", ".join(sorted(locked)))
PY

{
  printf '# generated-from-lockfile: sha256:%s platform:%s\n' "$(sha_of "$repo_root/Gemfile.lock")" "$platform"
  cat gemset.nix
} > "$out"

echo "wrote nix/gemset.nix ($(grep -c ' = {' "$out") gems, platform $platform)"
