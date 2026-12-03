# Nix

A standalone Nix entry point for Sure: a dev shell, a packaged application, a
NixOS module, an option reference and OCI images. Nothing here depends on a
specific deployment framework — the module only needs an `environmentFile` (plus,
optionally, typed settings) to run web, worker and migrations.

```console
$ nix develop                  # dev shell: packaged gems on GEM_PATH
$ bin/setup                    # database + seeds, as documented in README.md
$ bin/dev

$ nix build .#                 # -> $out/share/sure, precompiled assets included
$ nix run .# --                # rails console, as before
$ nix run .# -- web            # puma, same code path the systemd unit uses
$ nix run .# -- worker         # sidekiq
$ nix flake check              # build + rubocop + brakeman + biome, no database
```

## Outputs

| Output | Purpose |
| --- | --- |
| `packages.<system>.default` / `.app` | the application (`share/sure` + `bin/sure-{web,worker,migrate}`, `.sure-version`) |
| `packages.<system>.image` / `.image-worker` | OCI images built from the same derivation (escape hatch for container deployments) |
| `packages.<system>.docs` / `.docs-commonmark` | `services.sure` option reference: `share/doc/nixos/options.json` / Markdown |
| `overlays.default` | adds `pkgs.sure`, so `services.sure.package = pkgs.sure` is the same build |
| `lib.mkApp` | build with a caller's nixpkgs/commit/version — `sure.lib.mkApp { pkgs; version = "2026.12.1"; }` |
| `nixosModules.default` | `services.sure.*` |
| `checks.<system>` | `package` (build only), `package-runs` (executes `bin/sure --version` and the role binaries), `formatting`, `module-eval`, `boot` (nixosTest, needs KVM), `source-entries`, `gemset-drift`, `ruby-version`, `rubocop`, `brakeman`, `biome` |
| `devShells`, `formatter` | dev shell and `nixfmt` |

## NixOS module

```nix
{
  inputs.sure.url = "github:Finkregh/sure/local-deployment"; # or a tag
  # inputs.sure.inputs.nixpkgs.follows = "nixpkgs";         # optional, recommended

  # optional: services.sure.package = pkgs.sure;             # needs overlays.default
  services.sure = {
    enable = true;

    # Secrets: file paths only, never inline values. They are installed with
    # systemd `LoadCredential`, so they may stay root-owned (any file-based
    # secret manager) — no chown step.
    secrets = {
      secretKeyBaseFile = "/run/secrets/sure/secret_key_base";
      activeRecordEncryptionPrimaryKeyFile = "/run/secrets/sure/encryption_primary_key";
      activeRecordEncryptionDeterministicKeyFile = "/run/secrets/sure/encryption_deterministic_key";
      activeRecordEncryptionKeyDerivationSaltFile = "/run/secrets/sure/encryption_key_derivation_salt";
    };

    # Non-typed settings (SMTP, provider API keys, OIDC client secret, …).
    # One path or a list, read in order.
    environmentFile = [ "/run/secrets/sure/env" ];

    database = {
      mode = "socket";               # peer auth over /run/postgresql
      name = "sure_production";
      user = "sure";                 # must match `user` in socket mode
    };
    redis = { host = "127.0.0.1"; username = "sure"; passwordFile = "/run/secrets/sure/redis_password"; };

    extraEnvironment.APP_DOMAIN = "sure.example.org";
    port = 3010;                     # default 3000, bound to 127.0.0.1
    web.healthCheck.enable = true;   # polls /up as ExecStartPost
  };
}
```

Provisioning the database role/database is the consumer's job (peer auth over
the socket uses the service user's name), so the module never creates it. Same
for a ZFS/other filesystem for `stateDir`/`storageDir`: `StateDirectory` only
creates the default `/var/lib/sure`; a customised `stateDir` must exist and be
writable by `user`.

Options worth knowing:

| Option | Default | Notes |
| --- | --- | --- |
| `package` | built from *your* nixpkgs | set `pkgs.sure` via the overlay to share one build |
| `user` / `group` | `sure` | `createUser = false` to manage them yourself |
| `stateDir` / `storageDir` | `/var/lib/sure`, `${stateDir}/storage` | writable app root / Active Storage |
| `environmentFile` | `null` | `str` or `listOf str`; read by every unit |
| `restartTriggers` | `[ ]` | applied to all units that read the environment |
| `units` | computed, read-only | order/restart against these instead of literals |
| `web.extraServiceConfig`, `worker.extraServiceConfig`, `migrations.extraServiceConfig`, `setup.extraServiceConfig` | `{ }` | escape hatch per unit |
| `migrations.autoRun` | `false` | `true` orders web/worker after `sure-migrate` |
| `hardening.extraReadWritePaths` | `[ ]` | extra `ReadWritePaths` under `ProtectSystem=strict` |

The units are `sure-setup` (materialises the app tree into `stateDir/app`), `sure-web`
(puma), `sure-worker` (Sidekiq) and `sure-migrate` (`rails db:prepare` plus the
`.sure-runtime` backup stamp).

## Pinning: branch, tag or rev

A flake input can point at a branch, a tag or a rev; all three carry `self.rev`,
so `BUILD_COMMIT_SHA`, `.sure-version` and the backup stamp work identically.

```nix
inputs.sure.url = "github:Finkregh/sure/local-deployment";        # branch: moves
inputs.sure.url = "github:Finkregh/sure/v2026.12.1";              # tag: explicit release
inputs.sure.url = "git+ssh://git@github.com/Finkregh/sure?ref=refs/tags/v2026.12.1";
```

- A branch input makes `nix flake update sure` jump to the branch head (a bump
  can therefore land without a release decision).
- A tag input pins the tagged commit; bumping means tagging again and running
  `nix flake update sure` (after force-moving a tag, add `--refresh`).
- Only a `path:` input has no revision, so the build cannot append `.g<sha>`; the
  stamp then falls back to `nix/VERSION` alone. For local iteration prefer
  `git+file:/path/to/sure?ref=local-deployment`, which keeps `rev`/`dirtyRev`.
- `nix/VERSION` is the release identity; the build appends the commit, so a tag
  can be derived from both (`./nix/tag-release.sh`).

## Packaging shape (and where it deviates from nixpkgs)

The package follows `pkgs/by-name/su/sure`: one `gemdir`-based `bundlerEnv`, an
explicit allow list for the install set (`app bin config config.ru db lib public
vendor` + `Rakefile`, `config.ru`, `.sure-version`), and no writable directories
in the store path. Two additions, both outside the application tree:

- `$out/share/bundle/{Gemfile,Gemfile.lock,.ruby-version}` — the units run
  `bundle exec`, so bundler needs the lockfile it was built with. Keeping it
  out of `share/sure` leaves the app tree exactly upstream's allow list;
  `sure-setup` copies it into the writable app root.
- Two gems keep their place in the bundle but lose payload the deployment never
  executes, via `postInstall` in a gemset override (spec + `lib/` stay, so
  bundler still resolves them and no `Gemfile` edit is needed):
  `tailwindcss-ruby` → `exe/` (+35 MiB bun CLI; assets compile with nixpkgs'
  `tailwindcss_4` via `TAILWINDCSS_INSTALL_DIR`) and `selenium-webdriver` →
  `bin/` (+11 MiB of cross-platform `selenium-manager` drivers, reachable only
  from integration tests). The removals are anchored on gem names, so a version
  bump cannot silently turn them into a no-op.

One deliberate deviation from nixpkgs' *deployment* assumption: **the module
materialises the app tree instead of symlinking it.** Rails derives `Rails.root`
from `config/environment.rb` and resolves symlinks, so a symlinked tree points
the root back into the read-only store and every write fails with
`EROFS … /share/sure/tmp` (found by `checks.boot`). `sure-setup` copies the
27 MiB tree into `stateDir/app` once per packaged version (marker
`.sure-version-store`) and only symlinks `tmp`, `log` and `storage`.

Measured closure (x86_64-linux): **719.5 MiB / 482 paths**, of which our
derivation is 33 MiB (was 104.7 before the allow-list install and the dropped
bootsnap seed; the app tree went 61 → 27 MiB). `bundlerEnv { groups = ["default"
"production"]; }` was tried and breaks `assets:precompile` with "missing gems",
so groups are left untouched and the payload strips above do the work instead.

`services.sure.database.createLocally` relies on nixpkgs'
`ensureDBOwnership`, which matches a database named after the role; the module
asserts `database.name == database.user` when that option is on instead of
producing an unusable database.

## Support matrix

| System | Status | Checks |
| --- | --- | --- |
| `x86_64-linux` | **supported**: built and boot-tested here | all, including `boot` (KVM) |
| `aarch64-linux` | **kept as-is, unmaintained** — explicitly not a goal: nobody consumes it, so nothing is built, boot-tested or regenerated for it. Whoever needs it runs `GEMSET_PLATFORM=aarch64-linux-gnu ./nix/update-gemset.sh` and owns the result | eval-only |

`nix flake check` builds the current system's checks; `nix flake check
--all-systems --no-build` is the eval sweep. The `boot` check starts a VM and
therefore needs a usable `/dev/kvm`; consumers whose CI lacks nested
virtualisation must not re-export it into their own `checks`.

## Gem inputs

`nix/gemset.nix` is generated from the repository's multi-platform
`Gemfile.lock`:

```console
$ nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command ./nix/update-gemset.sh
$ ./nix/update-gemset.sh --check      # what checks.<system>.gemset-drift runs
$ GEMSET_PLATFORM=aarch64-linux-gnu ./nix/update-gemset.sh   # other build platform
```

One file, one platform: a gemset has a single entry per gem, and a platform gem
(`ffi-1.17.2-x86_64-linux-gnu.gem`) hashes differently from its source `.gem`,
so the committed gemset targets `GEMSET_PLATFORM` (default `x86_64-linux-gnu`).
The file carries a `# generated-from-lockfile: sha256:… platform:…` header that
`gemset-drift` compares with the current lockfile.

`bundlerEnv` needs a lockfile filtered to one platform: the multi-platform copy
in the repo root would re-resolve, and bundix hashes the platform-specific `.gem`
(`<name>-<version>.gem` otherwise). Each gemset carries a
`# generated-from-lockfile: sha256:…` header naming the lockfile it was derived
from, so a lockfile bump without a regeneration fails `gemset-drift` instead of
silently producing a wrong bundle. `ruby-version` compares the lockfile's
`RUBY VERSION` against the packaged Ruby (minor version), which is the first
thing a nixpkgs bump breaks.

The `tailwindcss-ruby` platform gem ships a bun-compiled CLI whose payload the
default strip destroys, so asset compilation uses nixpkgs' `tailwindcss_4`
instead; both it and `ruby` are `mkApp` arguments, so a consumer can override the
packaging without patching this flake.

## Version and release tags

`nix/VERSION` holds the release identity (`<upstream>.bunq.<n>`), the package
reports `<VERSION>.g<shortsha>` as `passthru.version` and in
`share/sure/.sure-version`, and `nix/tag-release.sh` creates the matching
annotated tag:

```console
$ ./nix/tag-release.sh --dry-run   # v2026.11.30.bunq.1.g2aa969e
$ ./nix/tag-release.sh             # refuses an uncommitted flake/nix tree
```

`share/sure/.sure-version` holds the **full** identity
(`2026.11.30.bunq.1.g<shortsha>`), parseable by the application: `lib/calver.rb`
wraps `Gem::Version`, and a RubyGems version accepts no `+`. That is why the
release identity uses dots — `Gem::Version.new("2026.11.30.bunq.1.g16c0916")` is
valid, while the `+` spelling raises `ArgumentError (Malformed version number
string …)` on every page that renders `Sure.version` (the dashboard, via
`pages/dashboard/_cashflow_preview`). `passthru.version` reports the same string,
`BUILD_COMMIT_SHA` carries the full commit, and the backup stamp
(`.sure-runtime`) records `SURE_VERSION` and `SURE_COMMIT` separately.

`$out/bin/sure` sets `BUNDLE_GEMFILE` to `share/bundle/Gemfile` — the bundler
inputs are not in `share/sure`, so pointing at the app tree fails with
`Bundler::GemfileNotFound`. `checks.<system>.package-runs` executes
`bin/sure --version` to keep that honest, and `sure-setup` copies the same three
files into the writable app root for the units.

## Source filter

`lib.nix` decides what enters the build source with an exclusion list
(`sourceFilter`); `nix/source-entries.nix` classifies every top-level entry as
`kept` or `excluded` (by regex) and `checks.<system>.source-entries` fails on an
entry that matches neither, so a new directory becomes a one-line decision
instead of silent store growth.
