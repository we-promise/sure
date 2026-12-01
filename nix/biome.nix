{
  lib,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  stdenv,
}:

# Biome 1.9.3 — the version pinned by package.json and biome.json. nixpkgs ships
# Biome 2.x, which refuses the 1.x configuration, so the CLI binary from the
# matching npm package is used instead.
let
  version = "1.9.3";

  targets = {
    x86_64-linux = {
      arch = "x64";
      hash = "sha256-byvfw9YpeborWwoFL5qAfUvj/rRXkyxJFU8gkfUb40s=";
    };
    aarch64-linux = {
      arch = "arm64";
      hash = "sha256-f6rvUB2fY0nVFwrQXICgVsPJLdMZsCpXvFGt/VlHX30=";
    };
  };

  system = stdenvNoCC.hostPlatform.system;
  target =
    targets.${system} or (throw "biome: unsupported system ${system}; add it to nix/biome.nix");
in
stdenvNoCC.mkDerivation {
  pname = "biome";
  inherit version;

  src = fetchurl {
    url = "https://registry.npmjs.org/@biomejs/cli-linux-${target.arch}/-/cli-linux-${target.arch}-${version}.tgz";
    inherit (target) hash;
  };

  sourceRoot = "package";

  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 biome "$out/bin/biome"
    runHook postInstall
  '';

  meta = {
    description = "Formatter and linter for JavaScript/TypeScript/JSON (pinned CLI binary)";
    homepage = "https://biomejs.dev";
    license = lib.licenses.mit;
    mainProgram = "biome";
    platforms = builtins.attrNames targets;
  };
}
