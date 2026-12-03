{
  pkgs,
  app,
  biome,
  src,
}:

# Lint-only checks: no database, no network. Each one runs against a writable
# copy of the source; `bundle exec` resolves against the packaged gem set, whose
# `gemdir` is that same source tree.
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

  gemset-drift = stdenvNoCC.mkDerivation {
    name = "sure-gemset-drift";
    inherit src;
    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      want="$(sha256sum Gemfile.lock | cut -d' ' -f1)"
      have="$(sed -n 's/^# generated-from-lockfile: sha256:\([0-9a-f]*\).*/\1/p' nix/gemset.nix | head -1)"
      if [ "$want" != "$have" ]; then
        echo "nix/gemset.nix was not regenerated from the current Gemfile.lock" >&2
        echo "  Gemfile.lock sha256: $want" >&2
        echo "  gemset marker:       ${"$"}{have:-<missing>}" >&2
        echo "run nix/update-gemset.sh" >&2
        exit 1
      fi
      touch "$out"
      runHook postInstall
    '';
  };

  # The packaged entrypoints must actually start. `sure` used to point
  # BUNDLE_GEMFILE at `share/sure/Gemfile`, which does not exist any more (the
  # bundler inputs live in `share/bundle`), so every `nix run .#` died with
  # `Bundler::GemfileNotFound`. One cheap invocation keeps that honest.
  package-runs = stdenvNoCC.mkDerivation {
    name = "sure-package-runs";
    nativeBuildInputs = [ app ];
    dontUnpack = true;

    buildPhase = ''
      export HOME=$TMPDIR
      export RAILS_ENV=production
      export SECRET_KEY_BASE_DUMMY=1
      test -f ${app}/share/bundle/Gemfile
      test -x ${app}/bin/sure-web
      test -x ${app}/bin/sure-worker
      test -x ${app}/bin/sure-migrate
      ${app}/bin/sure --version
    '';

    installPhase = "touch $out";
  };

  # Drift guard for the app source filter (`lib.nix`): every top-level entry must
  # be classified in nix/source-entries.nix, so a new directory cannot slip into
  # (or out of) the build source unnoticed.
  source-entries =
    let
      manifest = import ./source-entries.nix;
      patterns = pkgs.writeText "sure-source-entries" (
        pkgs.lib.concatStringsSep "\n" (manifest.kept ++ manifest.excluded) + "\n"
      );
    in
    stdenvNoCC.mkDerivation {
      name = "sure-source-entries";
      inherit src;
      dontConfigure = true;
      dontBuild = true;

      installPhase = ''
        runHook preInstall
        unknown=""
        for entry in $(cd ${src} && ls -A); do
          if ! printf '%s\n' "$entry" | grep -qE -f ${patterns}; then
            unknown="$unknown $entry"
          fi
        done
        if [ -n "$unknown" ]; then
          echo "unclassified top-level entries:$unknown" >&2
          echo "add a pattern to nix/source-entries.nix (kept or excluded)" >&2
          exit 1
        fi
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
      locked="$(awk '/^RUBY VERSION$/{getline; print $2}' Gemfile.lock)"
      case "$locked" in
        "$expected".*) ;;
        *)
          echo "Gemfile.lock wants ruby $locked, this nixpkgs ships $expected" >&2
          echo "bump ruby_3_4 in the flake (or update the lockfile)" >&2
          exit 1
          ;;
      esac
      touch "$out"
      runHook postInstall
    '';
  };

}
