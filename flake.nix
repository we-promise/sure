{
  description = "Sure — self-hosted personal finance (Rails + Sidekiq)";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      # The gem inputs (nix/Gemfile.lock.<platform>, nix/gemset.<platform>.nix)
      # are generated per platform; regenerate them with nix/update-gemset.sh.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      gemPlatform = {
        x86_64-linux = "x86_64-linux-gnu";
        aarch64-linux = "aarch64-linux-gnu";
      };

      # Keep local artifacts (direnv, build results, caches) out of the source,
      # so the derivation also builds when the tree is dirty or a devShell ran.
      sourceFilter =
        path: _type:
        let
          base = baseNameOf path;
        in
        !(builtins.elem base [
          ".direnv"
          ".git"
          ".pi"
          "node_modules"
          "result"
          "storage"
          "log"
          "tmp"
        ])
        && !(lib.hasPrefix "result-" base);

      mkApp =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          platform = gemPlatform.${system};
        in
        pkgs.callPackage ./nix/sure.nix {
          src = lib.cleanSourceWith {
            src = self;
            filter = sourceFilter;
          };
          inherit platform;
          lockfile = ./nix/Gemfile.lock.${platform};
          gemset = ./nix/gemset.${platform}.nix;
          # dirtyRev carries a "-dirty" suffix that must not leak into
          # BUILD_COMMIT_SHA or the backup stamp.
          commit =
            if self ? rev then
              self.rev
            else if self ? dirtyRev then
              builtins.head (lib.splitString "-dirty" self.dirtyRev)
            else
              null;
        };

      eachSystem =
        f:
        lib.genAttrs systems (
          system:
          let
            pkgs = nixpkgs.legacyPackages.${system};
          in
          f {
            inherit system pkgs;
            app = mkApp system;
            biome = pkgs.callPackage ./nix/biome.nix { };
          }
        );
    in
    {
      packages = eachSystem (
        { app, biome, ... }:
        {
          default = app;
          inherit app biome;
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
          ...
        }:
        (import ./nix/checks.nix {
          inherit pkgs app biome;
          src = self;
        })
        // {
          default = app;
        }
      );

      formatter = eachSystem (
        { pkgs, ... }:
        pkgs.nixfmt
      );

      nixosModules.default = import ./nix/module.nix { inherit self; };
      nixosModules.sure = self.nixosModules.default;

      # Evaluated by `nix flake check`/CI to prove the module stands alone.
      nixosConfigurations.example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.default
          ./nix/example.nix
        ];
      };
    };
}
