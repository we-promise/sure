# Build glue shared by the flake outputs and the NixOS module.
#
# Why a shared file: `packages.default`, `overlays.default` and
# `nixosModules.default` must build the *same* derivation, and the module must
# not need the flake's `self`. Everything that decides "which source tree, which
# lockfile/gemset pair, which Ruby, which Tailwind CLI" lives here, so those
# three cannot drift and a consumer that pins its own nixpkgs gets a package
# built with *that* nixpkgs.
{ lib }:
let
  # The systems `packages`/`devShells`/`checks` are enumerated for. The module
  # itself works on anything with a lockfile/gemset pair; anything else hits the
  # `throw` in mkApp rather than "attribute 'packages.<system>' missing".
  systems = [
    "x86_64-linux"
    "aarch64-linux"
  ];

  gemPlatform = {
    x86_64-linux = "x86_64-linux-gnu";
    aarch64-linux = "aarch64-linux-gnu";
  };

  # Local artifacts and parts of the tree no build step reads. Blacklist, not
  # whitelist: a forgotten directory breaks the build loudly, while a forgotten
  # exclusion only costs store space.
  sourceFilter =
    path: _type:
    let
      base = baseNameOf path;
    in
    !(builtins.elem base [
      ".git"
      ".direnv"
      ".pi"
      ".envrc"
      ".devcontainer"
      ".cursor"
      ".gemini"
      ".junie"
      ".github"
      "node_modules"
      "result"
      "storage"
      "log"
      "tmp"
      "charts"
      "design"
      "desktop"
      "docs"
      # The Nix glue is not part of the application tree: editing it must not
      # rebuild ~900 MiB of assets. `allSourceFilter` still ships it to the lint
      # and gemset checks.
      "nix"
    ])
    && !(lib.hasPrefix "result-" base)
    && !(base == "AGENTS.md" || base == "CLAUDE.md")
    && !(lib.hasPrefix "compose.example" base)
    # `.env*` (`.env.local`, `.envrc`, …) never belong in the store path.
    && !(lib.hasPrefix ".env" base);

  # The full tree, minus VCS/dev noise: rubocop, brakeman and biome read files
  # the app build does not (spec/, test/, config/, .rubocop.yml, …).
  allSourceFilter =
    path: _type:
    let
      base = baseNameOf path;
    in
    !(builtins.elem base [
      ".git"
      ".direnv"
      "result"
    ])
    && !(lib.hasPrefix "result-" base);

  mkSourceWith = filter: src: lib.cleanSourceWith { inherit src filter; };

  # `src = ../.` resolves inside the store copy of this repository, so the
  # module (which is imported from a consumer's configuration) builds from the
  # same tree the flake package would.
  defaultSrc = mkSourceWith sourceFilter ../.;

  mkApp =
    {
      pkgs,
      commit ? null,
      ruby ? pkgs.ruby_3_4,
      # nixpkgs' Tailwind CLI (4.x). Passed in rather than hardcoded so a
      # consumer can override it with a different packaging.
      tailwindcss ? pkgs.tailwindcss_4,
      src ? defaultSrc,
    }:
    let
      system = pkgs.stdenv.hostPlatform.system;
      platform =
        gemPlatform.${system}
          or (throw "sure: unsupported system '${system}' (supported: ${lib.concatStringsSep ", " systems})");
    in
    pkgs.callPackage ./sure.nix {
      inherit
        src
        ruby
        tailwindcss
        commit
        platform
        ;
      lockfile = ./Gemfile.lock.${platform};
      gemset = ./gemset.${platform}.nix;
    };
in
{
  inherit
    systems
    gemPlatform
    sourceFilter
    allSourceFilter
    mkSourceWith
    defaultSrc
    mkApp
    ;
}
