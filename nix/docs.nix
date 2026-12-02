{
  pkgs,
  lib,
  nixpkgs,
  module,
  system ? pkgs.stdenv.hostPlatform.system,
}:

# Render the module's option reference as `nixosOptionsDoc` artifacts.
#
# `optionsJSON` is the shape a docs pipeline consumes (a derivation directory
# with `share/doc/nixos/options.json`); `optionsCommonMark` is the same content
# as Markdown, for pasting into a README or a book page.
#
# Nothing is built here: `options` is evaluated from a nixosSystem so the module
# sees the same `config`/`pkgs` context it would in a real configuration, but no
# unit is instantiated.
let
  evaluated = lib.nixosSystem {
    inherit system;
    modules = [
      module
      {
        system.stateVersion = lib.trivial.release;
      }
    ];
  };

  doc = pkgs.nixosOptionsDoc {
    # Only this module's subtree: a full NixOS option dump is ~26k entries and
    # useless to a consumer reading the Sure reference. `nixosSystem` hands back
    # the *nested* option tree, so the subtree is re-rooted instead of filtered
    # by a dotted prefix.
    options = {
      services.sure = evaluated.options.services.sure;
    };
    # Keep every field (`visible`/`internal`/`type`/… are required by the
    # renderer) and only rewrite `declarations`, so a published page says
    # `nix/module.nix` instead of a /nix/store path.
    transformOptions =
      opt:
      opt
      // {
        declarations = map (d: lib.removePrefix "${toString ../.}/" d) (opt.declarations or [ ]);
      };
  };
in
{
  inherit (doc) optionsJSON optionsCommonMark;
}
