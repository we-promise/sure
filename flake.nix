{
  description = "Sure — self-hosted personal finance (Rails + Sidekiq)";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      glue = import ./nix/lib.nix { inherit lib; };
      inherit (glue)
        systems
        mkApp
        sourceFilter
        allSourceFilter
        ;

      # `self.rev` exists for a branch, a tag and a pinned rev alike — a tag
      # input is just a ref, so the version stamp, `BUILD_COMMIT_SHA` and the
      # backup stamp all work. Only a `path:` input has no revision; the
      # `-dirty` suffix must not leak into either.
      commit =
        if self ? rev then
          self.rev
        else if self ? dirtyRev then
          builtins.head (lib.splitString "-dirty" self.dirtyRev)
        else
          null;

      # Lint checks read files the app build does not (spec/, test/, config/,
      # linter configs), so they get the full tree instead of the build filter.
      srcAll = glue.mkSourceWith allSourceFilter self;

      module = import ./nix/module.nix { inherit commit; };

      eachSystem =
        f:
        lib.genAttrs systems (
          system:
          f {
            inherit system;
            pkgs = nixpkgs.legacyPackages.${system};
            app = mkApp {
              pkgs = nixpkgs.legacyPackages.${system};
              inherit commit;
            };
            biome = nixpkgs.legacyPackages.${system}.callPackage ./nix/biome.nix { };
          }
        );
    in
    {
      # A downstream flake can build with *its own* nixpkgs and an explicit
      # version (e.g. from a release tag) without going through `packages`:
      #
      #   packages.foo = sure.lib.mkApp { pkgs = final; version = "2026.12.1"; };
      lib = {
        inherit
          mkApp
          systems
          sourceFilter
          allSourceFilter
          ;
        inherit (glue) mkSourceWith;
      };

      # `nixpkgs.overlays = [ inputs.sure.overlays.default ]` → `pkgs.sure` is the
      # same derivation `packages.default` provides, so one build serves both.
      overlays.default = _final: prev: {
        sure = mkApp {
          pkgs = prev;
          inherit commit;
        };
      };

      packages = eachSystem (
        {
          pkgs,
          app,
          biome,
          system,
          ...
        }:
        let
          docs = import ./nix/docs.nix {
            inherit
              pkgs
              lib
              nixpkgs
              module
              system
              ;
          };
        in
        {
          default = app;
          inherit app biome;
          # Same derivation, two roles: a container deployment needs both, and a
          # consumer that cannot run the native unit still has this escape hatch.
          image = import ./nix/image.nix {
            inherit pkgs app;
            entrypoint = "sure-web";
            tag = if commit == null then "latest" else builtins.substring 0 12 commit;
          };
          image-worker = import ./nix/image.nix {
            inherit pkgs app;
            entrypoint = "sure-worker";
            name = "sure-worker";
            tag = if commit == null then "latest" else builtins.substring 0 12 commit;
          };
          # Option reference as JSON (a derivation directory with
          # `share/doc/nixos/options.json`) and as Markdown.
          docs = docs.optionsJSON;
          docs-commonmark = docs.optionsCommonMark;
        }
      );

      devShells = eachSystem (
        {
          pkgs,
          app,
          biome,
          ...
        }:
        {
          default = import ./nix/devshell.nix { inherit pkgs app biome; };
        }
      );

      checks = eachSystem (
        {
          pkgs,
          app,
          biome,
          system,
          ...
        }:
        (import ./nix/checks.nix {
          inherit pkgs app biome;
          src = srcAll;
        })
        // {
          default = app;
          # Cheap gate: a consumer's CI can build this instead of the lint set.
          package = app;
          formatting = import ./nix/formatting.nix { inherit pkgs lib self; };
          # Needs KVM; documented in nix/README.md. Not re-exported by consumers
          # whose CI lacks nested virtualisation.
          boot = import ./nix/boot.nix {
            inherit
              pkgs
              lib
              module
              system
              ;
          };
          module-eval = import ./nix/module-eval.nix {
            inherit
              pkgs
              lib
              module
              system
              ;
          };
        }
      );

      formatter = eachSystem ({ pkgs, ... }: pkgs.nixfmt);

      nixosModules.default = module;
      nixosModules.sure = self.nixosModules.default;

      # Evaluated by `nix flake check`/CI to prove the module stands alone.
      # `checks.<system>.module-eval` does the same without the fake disks.
      nixosConfigurations.example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.default
          ./nix/example.nix
        ];
      };
    };
}
