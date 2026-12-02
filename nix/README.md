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
| `checks.<system>` | `package`, `formatting`, `module-eval`, `boot` (nixosTest, needs KVM), `source-entries`, `gemset-drift`, `ruby-version`, `rubocop`, `brakeman`, `biome` |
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

The units are `sure-setup` (symlink farm into `stateDir/app`), `sure-web`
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
- Only a `path:` input has no revision: the package is then `sure-unstable`, and
  for local iteration prefer `git+file:/path/to/sure?ref=local-deployment`, which
  keeps `rev`/`dirtyRev`.
- The version string is derived from the revision; pass an explicit `version`
  through `lib.mkApp` (or `packages.default.override`-style call) if a release
  tag should be visible to the app.

## Packaging shape (and where it deviates from nixpkgs)

The package follows `pkgs/by-name/su/sure` — one `gemdir`-based `bundlerEnv`, an
explicit allow list for the install set, no writable directories in the store
path — with three deliberate deviations:

1. **`Gemfile`, `Gemfile.lock` and `.ruby-version` are installed.** The units run
   `bundle exec` against the installed tree, so bundler needs the lockfile it was
   built with; nixpkgs' package omits them because it has no NixOS module.
2. **The app tree is materialised, not symlinked, by the module.** Rails derives
   `Rails.root` from `config/environment.rb` and resolves symlinks, so a symlink
   farm points the root back into the read-only store and every write fails with
   `EROFS … /share/sure/tmp`. `sure-setup` therefore copies the 27 MiB tree into
   `stateDir/app` once per packaged version (marker file `.sure-version-store`).
3. **The `tailwindcss-ruby` gem stays in the bundle.** We compile with nixpkgs'
   `tailwindcss_4` (`TAILWINDCSS_INSTALL_DIR`), so the gem's ~96 MiB payload is
   unused at build time, but removing it needs a `Gemfile` change (frozen
   bundler). Same for `selenium-webdriver` (~22 MiB): restricting `groups`
   breaks `assets:precompile` with "missing gems". Both are recorded as
   candidates for the app side, not silently dropped.

Measured closure (x86_64-linux): **835.9 MiB / 482 paths**, of which our
derivation is 33 MiB (was 104.7 MiB before the allow-list install and the
dropped bootsnap seed; the app tree went 61 → 27 MiB).

`services.sure.database.createLocally` relies on nixpkgs'
`ensureDBOwnership`, which matches a database named after the role; the module
asserts `database.name == database.user` when that option is on instead of
producing an unusable database.

## Support matrix

| System | Package | Checks |
| --- | --- | --- |
| `x86_64-linux` | built and boot-tested here | all, including `boot` (KVM) |
| `aarch64-linux` | declared, evaluated | eval-only; build and `boot` need an ARM host |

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

`nix/VERSION` holds the release identity (`<upstream>+bunq.<n>`), the package
stamps `<VERSION>+g<shortsha>` into `share/sure/.sure-version` and
`passthru.version`, and `nix/tag-release.sh` creates the matching annotated tag:

```console
$ ./nix/tag-release.sh --dry-run   # v2026.11.30+bunq.1.g2aa969e
$ ./nix/tag-release.sh             # refuses an uncommitted flake/nix tree
```

## Source filter

`lib.nix` decides what enters the build source with an exclusion list
(`sourceFilter`); `nix/source-entries.nix` classifies every top-level entry as
`kept` or `excluded` (by regex) and `checks.<system>.source-entries` fails on an
entry that matches neither, so a new directory becomes a one-line decision
instead of silent store growth.
