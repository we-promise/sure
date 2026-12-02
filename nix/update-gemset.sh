#!/usr/bin/env bash
#
# Regenerate the Nix gem inputs from the committed Gemfile.lock.
#
#   nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command ./nix/update-gemset.sh
#
# Why this exists: `pkgs.bundlerEnv` needs a lockfile for a single platform and a
# gemset that carries the gem's platform, otherwise it fetches the plain source
# .gem and the fixed-output hash (computed from the platform .gem by bundix)
# mismatches. See nix/README.md.
#
# Outputs (one pair per platform):
#   nix/Gemfile.lock.<platform>   filtered lockfile, single PLATFORMS entry
#   nix/gemset.<platform>.nix     bundix gemset with `platform` attributes and a
#                                 `# generated-from-lockfile: sha256:…` header
#
#   ./nix/update-gemset.sh --check    verify the headers instead of regenerating
#                                    (this is what `checks.<system>.gemset-drift`
#                                    runs, so a lockfile bump without a
#                                    regeneration fails the build)
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out_dir="$repo_root/nix"
platforms=("x86_64-linux-gnu" "aarch64-linux-gnu")

lockfile_marker() {
  local lockfile=$1
  printf '# generated-from-lockfile: sha256:%s\n' "$(sha256sum "$lockfile" | cut -d' ' -f1)"
}

if [ "${1:-}" = "--check" ]; then
  status=0
  for platform in "${platforms[@]}"; do
    lockfile="$out_dir/Gemfile.lock.$platform"
    gemset="$out_dir/gemset.$platform.nix"
    want="$(sha256sum "$lockfile" | cut -d' ' -f1)"
    have="$(sed -n 's/^# generated-from-lockfile: sha256:\([0-9a-f]*\)$/\1/p' "$gemset" | head -1)"
    if [ "$want" != "$have" ]; then
      echo "gemset-drift: $gemset is not derived from $lockfile (want $want, have ${have:-<missing>})" >&2
      status=1
    fi
  done
  exit "$status"
fi

for tool in bundle bundix python3; do
  command -v "$tool" >/dev/null || {
    echo "error: '$tool' not on PATH; run this under" >&2
    echo "  nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command $0" >&2
    exit 1
  }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for platform in "${platforms[@]}"; do
  dir="$work/$platform"
  mkdir -p "$dir"
  cp "$repo_root/Gemfile" "$repo_root/Gemfile.lock" "$repo_root/.ruby-version" "$dir/"

  # Drop every platform except the target one; bundler then keeps the
  # platform-specific spec for gems that ship one.
  mapfile -t locked < <(
    sed -n '/^PLATFORMS$/,/^$/p' "$dir/Gemfile.lock" |
      sed '1d;$d' |
      tr -d ' \r' |
      grep -v '^$'
  )
  drop=()
  for p in "${locked[@]}"; do
    [ "$p" = "$platform" ] || drop+=("$p")
  done
  if [ "${#drop[@]}" -gt 0 ]; then
    (cd "$dir" && bundle lock --remove-platform "${drop[@]}" >/dev/null)
  fi

  (cd "$dir" && bundix >/dev/null)

  # bundix does not record the gem platform, so bundlerEnv would build
  # "<name>-<version>.gem" instead of "<name>-<version>-<platform>.gem".
  python3 - "$dir/Gemfile.lock" "$dir/gemset.nix" <<'PY'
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
        ver, platform = version.rsplit("-", 1)
        # x86_64-linux-gnu has three dash-separated parts; rebuild properly.
        parts = version.split("-")
        for split in range(1, len(parts)):
            candidate = "-".join(parts[split:])
            if candidate.count("-") == 2:
                platform, ver = candidate, "-".join(parts[:split])
                break
        locked[name] = platform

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

  cp "$dir/Gemfile.lock" "$out_dir/Gemfile.lock.$platform"
  # Stamp the gemset with the lockfile it was generated from: the derivation
  # cannot tell the two apart, so `checks.<system>.gemset-drift` does.
  {
    lockfile_marker "$out_dir/Gemfile.lock.$platform"
    cat "$dir/gemset.nix"
  } > "$out_dir/gemset.$platform.nix"
  echo "wrote nix/gemset.$platform.nix and nix/Gemfile.lock.$platform"
done
