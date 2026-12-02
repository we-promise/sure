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
| `checks.<system>` | `package`, `formatting`, `module-eval`, `gem-inputs-fresh`, `gemset-drift`, `ruby-version`, `rubocop`, `brakeman`, `biome` |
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
    # systemd `LoadCredential`, so they may stay root-owned (sops-nix, clan vars,
    # agenix, …) — no chown step.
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

## Gem inputs

`nix/Gemfile.lock.<platform>` (single `PLATFORMS` entry) and
`nix/gemset.<platform>.nix` (bundix gemset with `platform` attributes) are
generated, one pair per supported system:

```console
$ nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command ./nix/update-gemset.sh
$ ./nix/update-gemset.sh --check      # what checks.<system>.gemset-drift runs
```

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
