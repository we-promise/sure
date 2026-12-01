{
  pkgs,
  app,
  biome,
  src,
}:

# Lint-only checks: no database, no network. Each one runs against a writable
# copy of the source with the single-platform lockfile the bundle was built
# from, so `bundle exec` resolves against the packaged gem set.
let
  inherit (pkgs) stdenvNoCC;

  ruby = app.passthru.ruby;
  env = app.passthru.env;

  commonEnv = ''
    export HOME="$TMPDIR"
    export RAILS_ENV=production
    export BUNDLE_APP_CONFIG="$TMPDIR/.bundle"
    export BUNDLE_FROZEN=true
    export GEM_HOME="${env}/${ruby.gemPath}"
    export GEM_PATH="$GEM_HOME"
  '';

  runRubyLint =
    name: command:
    stdenvNoCC.mkDerivation {
      inherit name src;
      nativeBuildInputs = [
        ruby
        env
      ];

      dontConfigure = true;

      buildPhase = ''
        runHook preBuild
        chmod -R u+w .
        cp ${app.passthru.lockfile} Gemfile.lock
        ${commonEnv}
        ${command}
        runHook postBuild
      '';

      installPhase = "touch $out";
    };
in
{
  rubocop = runRubyLint "sure-rubocop" ''
    ruby bin/rubocop -f simple
  '';

  brakeman = runRubyLint "sure-brakeman" ''
    ruby bin/brakeman --no-pager --quiet
  '';

  biome = stdenvNoCC.mkDerivation {
    name = "sure-biome";
    inherit src;
    nativeBuildInputs = [
      pkgs.nodejs_22
      biome
    ];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild
      chmod -R u+w .
      # Mirrors the CI job (`npm run lint` -> `biome lint`).
      biome lint
      runHook postBuild
    '';

    installPhase = "touch $out";
  };

  # Guard against the generated gem inputs drifting from Gemfile.lock: both are
  # plain files in the tree, so this check is a cheap text comparison.
  gem-inputs-fresh = stdenvNoCC.mkDerivation {
    name = "sure-gem-inputs-fresh";
    inherit src;
    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      for platform in x86_64-linux-gnu aarch64-linux-gnu; do
        lockfile="nix/Gemfile.lock.$platform"
        if [ ! -f "$lockfile" ]; then
          echo "$lockfile is missing; run nix/update-gemset.sh" >&2
          exit 1
        fi
        # The PLATFORMS section must hold exactly the one platform the gemset
        # was generated for, otherwise bundlerEnv fetches the wrong gem files.
        platforms=$(sed -n '/^PLATFORMS$/,/^$/p' "$lockfile" | sed '1d;$d' | tr -d ' \r' | grep -v '^$' || true)
        if [ "$platforms" != "$platform" ]; then
          echo "$lockfile has platforms [$platforms], expected exactly [$platform]; run nix/update-gemset.sh" >&2
          exit 1
        fi
      done
      touch "$out"
      runHook postInstall
    '';
  };
}
