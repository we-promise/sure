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
  # The lockfiles are inputs of the build; the gemsets are *derived* from them by
  # `nix/update-gemset.sh`. Nothing in the derivation notices when the two drift
  # apart, so the generator stamps the lockfile's sha256 into the gemset header
  # and this check compares them.
  gemset-drift = stdenvNoCC.mkDerivation {
    name = "sure-gemset-drift";
    inherit src;
    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      for platform in x86_64-linux-gnu aarch64-linux-gnu; do
        lockfile="nix/Gemfile.lock.$platform"
        gemset="nix/gemset.$platform.nix"
        want="$(sha256sum "$lockfile" | cut -d' ' -f1)"
        have="$(sed -n 's/^# generated-from-lockfile: sha256:\([0-9a-f]*\)$/\1/p' "$gemset" | head -1)"
        if [ "$want" != "$have" ]; then
          echo "$gemset was not regenerated from the current $lockfile" >&2
          echo "  lockfile sha256: $want" >&2
          echo "  gemset marker:   ${"$"}{have:-<missing>}" >&2
          echo "run nix/update-gemset.sh" >&2
          exit 1
        fi
      done
      touch "$out"
      runHook postInstall
    '';
  };

  # bundlerEnv resolves gems against the packaged Ruby. A nixpkgs bump that moves
  # `ruby_3_4` past the lockfile's `RUBY VERSION` fails at build time with a
  # bundler error; catching the minor version here names the cause.
  ruby-version = stdenvNoCC.mkDerivation {
    name = "sure-ruby-version";
    inherit src;
    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      expected="${app.passthru.ruby.version.majMin}"
      for platform in x86_64-linux-gnu aarch64-linux-gnu; do
        locked="$(awk '/^RUBY VERSION$/{getline; print $2}' "nix/Gemfile.lock.$platform")"
        case "$locked" in
          "$expected".*) ;;
          *)
            echo "nix/Gemfile.lock.$platform wants ruby $locked, this nixpkgs ships $expected" >&2
            echo "bump ruby_3_4 in the flake (or regenerate the lockfiles)" >&2
            exit 1
            ;;
        esac
      done
      touch "$out"
      runHook postInstall
    '';
  };

}
