# Nix

A standalone Nix entry point for Sure: a dev shell, a packaged application and a
NixOS module. Nothing here depends on a specific deployment framework — the
module only needs an `environmentFile` (plus, optionally, typed settings) to run
web, worker and migrations.

## Quick start

```console
$ nix develop                  # or: direnv allow
$ bin/setup                    # database + seeds, as documented in README.md
$ bin/dev

$ nix build .#                 # -> $out/share/sure, precompiled assets included
$ nix flake check              # build + rubocop + brakeman + biome, no database
```

`nix develop` puts the packaged gem set on `GEM_PATH`, so `bundle check` and
`bin/rails` work without running `bundle install` first. `GEM_HOME` stays
writable (`.direnv/gems`), so `bundle install` after a `Gemfile` change is fine.

## NixOS module

```nix
{
  inputs.sure.url = "github:we-promise/sure"; # or your fork
  # ...

  services.sure = {
    enable = true;
    # Secrets: file paths only, never inline values.
    environmentFile = "/run/secrets/sure/env";        # APP_DOMAIN, SMTP, provider keys, …
    secrets = {
      secretKeyBaseFile = "/run/secrets/sure/secret_key_base";
      activeRecordEncryptionPrimaryKeyFile = "/run/secrets/sure/encryption_primary_key";
      activeRecordEncryptionDeterministicKeyFile = "/run/secrets/sure/encryption_deterministic_key";
      activeRecordEncryptionKeyDerivationSaltFile = "/run/secrets/sure/encryption_key_derivation_salt";
    };
    database = {
      mode = "socket";                                 # peer auth over /run/postgresql
      name = "sure_production";
      user = "sure";
    };
    redis = { host = "127.0.0.1"; passwordFile = "/run/secrets/sure/redis_password"; };
    extraEnvironment = { APP_DOMAIN = "sure.example.org"; };
  };
}
```

`nix/example.nix` is the smallest complete configuration the module is evaluated
against (`nixosConfigurations.example`), and `nixosConfigurations.example` is
checked by `nix flake check`.

### Units

| Unit | Purpose |
| --- | --- |
| `sure-setup` | oneshot: builds the writable app root in `stateDir` (symlinks to the store, real `storage/`, `tmp/`, `log/`, seeded bootsnap cache) |
| `sure-migrate` | oneshot (`RemainAfterExit`): `rails db:prepare`, then writes `storage/.sure-runtime` for the backup sidecar |
| `sure-web` | puma, bound to `bindAddress:port` |
| `sure-worker` | Sidekiq with `config/sidekiq.yml` |

Because the application tree in the store is read-only, the services run from
`${stateDir}/app`: every top-level entry is a symlink to the store copy, except
`storage/`, `tmp/` and `log/`, which are real directories owned by the service
user. `sure-web`/`sure-worker` require `sure-setup`; `sure-migrate` is ordered
before them when `migrations.autoRun = true` (default `false`, so a
schema-changing deploy stays an explicit `systemctl start sure-migrate`).

### Option surface

Everything is env-file first: `environmentFile` is enough for a downstream
consumer that already renders environment files, and the typed options below only
resolve *into* the same environment.

| Option | Default | Notes |
| --- | --- | --- |
| `enable` | `false` | |
| `package` | flake default | must expose `$out/share/sure` + `passthru.{ruby,gemPath}` |
| `createUser`, `user`, `group` | `true`, `sure`, `sure` | |
| `stateDir` | `/var/lib/sure` | created by tmpfiles, owned by the service user; holds `app/`, `tmp/`, `log/` |
| `storageDir` | `${stateDir}/storage` | Active Storage uploads; may live on another volume |
| `port`, `bindAddress`, `openFirewall` | `3000`, `127.0.0.1`, `false` | |
| `environmentFile` | `null` | extra env vars, read at start |
| `extraEnvironment` | `{}` | non-secret env vars |
| `secrets.*File` | `null` | `secretKeyBase`, the three `activeRecordEncryption*`, `railsMasterKey` |
| `database.mode` | `"socket"` | `socket` (via `DB_HOST`) or `url` |
| `database.socketDir`, `.name`, `.user`, `.passwordFile` | `/run/postgresql`, `sure_production`, `user`, `null` | |
| `database.url`, `.urlFile` | `null` | `url` mode; prefer `urlFile` |
| `redis.url` \| `.host/.port/.db/.username/.passwordFile` | `null` \| `127.0.0.1:6379/0` | `REDIS_URL` for Sidekiq and the cache |
| `web.workers`, `web.threads`, `web.extraServiceConfig` | `1`, `3`, `{}` | `WEB_CONCURRENCY`, `RAILS_MAX_THREADS` |
| `worker.enable`, `.concurrency`, `.queues`, `.extraServiceConfig` | `true`, `null`, `null`, `{}` | `null` defers to `config/sidekiq.yml` |
| `migrations.enable`, `.autoRun` | `true`, `false` | |
| `extraPackages`, `hardening.enable` | `[]`, `true` | |

### Secrets

`secrets.*File` values are paths; the unit scripts read them at start (a systemd
`LoadCredential` of the same name wins if present) and export the value. The Nix
store never sees a secret value. Rotating the encryption keys makes previously
encrypted records unreadable — treat them like the database itself.

### Behind a reverse proxy

Production defaults force SSL. Terminate TLS in the proxy and set:

```nix
services.sure.extraEnvironment = {
  APP_DOMAIN = "sure.example.org";
  RAILS_ASSUME_SSL = "true";
  # ALLOWED_HOSTS = "sure.example.org";  # empty = any Host accepted
};
```

Leave `bindAddress` on loopback and let the proxy own the public listener.

### Redis / Valkey

Sidekiq calls `INFO` on connect, so an ACL'd user needs at least `+info`
(otherwise the worker dies before its first job). Keep `redis.url` unset to let
the module assemble `REDIS_URL` from the host/port/db/password options.

## Regenerating the gem inputs

`nix/Gemfile.lock.<platform>` and `nix/gemset.<platform>.nix` are generated, not
hand-written:

```console
$ nix shell nixpkgs#ruby_3_4 nixpkgs#bundix nixpkgs#python3 --command ./nix/update-gemset.sh
```

Re-run it whenever `Gemfile.lock` changes; `checks.<system>.gem-inputs-fresh`
fails when a lockfile copy drifted.

Two transformations are required and applied by that script:

1. **Single-platform lockfile.** `bundlerEnv` builds the gem URL as
   `<name>-<version>.gem` unless the gem knows its platform, while bundix hashes
   the *platform* `.gem`. With the repo's eight platforms in `Gemfile.lock`,
   bundix records the wrong variant (observed: an `aarch64` hash for `ffi`) and
   the fixed-output derivation fails with a hash mismatch. The script copies the
   lockfile, runs `bundle lock --remove-platform`, and leaves the repo file alone.
2. **`platform` attribute.** bundix 2.5.2 emits `platforms = []` but no
   `platform`, so `nixpkgs`' `buildRubyGem` cannot tell that e.g. `nokogiri`
   should come from `nokogiri-1.19.7-x86_64-linux-gnu.gem`. The script injects
   `platform = "<platform>";` for every spec whose locked version carries one
   (`ffi`, `google-protobuf`, `nokogiri`, `tailwindcss-ruby` here).

## Supported systems and known divergences

- `x86_64-linux` and `aarch64-linux` (gnu) are the only supported systems; the
  gem inputs exist per platform.
- nixpkgs is pinned to `nixos-unstable`. `nixos-26.05` ships Ruby 3.4.12 while
  `.ruby-version`/`Gemfile.lock` require 3.4.13, so stable is not supported.
- Tailwind CSS is compiled with `pkgs.tailwindcss_4` (4.3.x) instead of the
  `tailwindcss-ruby` gem's bundled CLI: that binary is a bun-compiled executable
  whose payload does not survive the default strip, and patching it is not worth
  the fragility. `Gemfile.lock` still pins the gem, so the rake tasks exist.
- `LD_PRELOAD`s jemalloc like the container image does; set `DISABLE_JEMALLOC=1`
  in `extraEnvironment` to opt out.
- `stateDir`/`storageDir` are created by `systemd.tmpfiles.rules` (systemd
  ignores an absolute `StateDirectory=`), so any path works, not just
  `/var/lib/<name>`.
- With `migrations.autoRun = false` (default) `sure-migrate` is not started at
  boot either; run `systemctl start sure-migrate` before web/worker pick up a
  schema change.
