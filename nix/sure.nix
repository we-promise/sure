{
  lib,
  stdenv,
  bundlerEnv,
  makeWrapper,
  pkgs,
  ruby_3_4,
  src,
  gemset ? ./gemset.nix,
  ruby ? ruby_3_4,
  tailwindcss ? pkgs.tailwindcss_4,
  commit ? null,
  version ? null,
}:

# The packaged application.
#
# Shape follows nixpkgs' `pkgs/by-name/su/sure`: one `gemdir`-based gem set, an
# explicit allow list for the install set, and no writable directories in the
# store path (the deployment owns `tmp`, `log` and `storage`). The release
# identity lives in `nix/VERSION`; the commit is appended so every build has a
# unique stamp.
let
  release = if version != null then version else lib.removeSuffix "\n" (builtins.readFile ./VERSION);

  shortCommit = if commit == null || commit == "" then null else builtins.substring 0 7 commit;

  fullVersion = if shortCommit == null then release else "${release}.g${shortCommit}";

  # `.sure-version` is parsed by the application (`lib/calver.rb` wraps
  # `Gem::Version`), and a RubyGems version accepts no `+`. The release identity
  # therefore uses a dot: "2026.11.30.bunq.1", and the build appends
  # ".g<shortsha>". Verified: `Gem::Version.new("2026.11.30.bunq.1.g16c0916")`
  # is valid, while the same string with `+` raises
  # `ArgumentError (Malformed version number string …)` — which is exactly what
  # made every dashboard render 500.
  appVersion = fullVersion;

  # Gems that ship payload the deployment never executes. `postInstall` runs after
  # buildRubyGem's install, so the gem keeps its spec and `lib/` (bundler can
  # still resolve it, and nothing has to be pruned from the Gemfile) while the
  # dead weight leaves the closure:
  #
  #   tailwindcss-ruby    +35 MiB  bun CLI; asset compilation uses
  #                                 `TAILWINDCSS_INSTALL_DIR` (nixpkgs tailwindcss_4)
  #   selenium-webdriver  +11 MiB  cross-platform `selenium-manager` drivers, only
  #                                 reachable from integration tests we never run
  #
  # Both removals are anchored on the gem name, so a version bump cannot silently
  # turn them into a no-op; the boot test and `assets:precompile` are the proofs
  # that production paths do not load them.
  payloadStrips = {
    tailwindcss-ruby = [ "exe" ];
    selenium-webdriver = [ "bin" ];
  };

  gemsetStripped = lib.mapAttrs (
    name: attrs:
    let
      dirs = payloadStrips.${name} or [ ];
    in
    if dirs == [ ] then
      attrs
    else
      attrs
      // {
        postInstall = lib.concatMapStrings (
          dir: ''rm -rf "$out"/lib/ruby/gems/*/gems/${name}-*/${dir}'' + "
"
        ) dirs;
      }
  ) (import gemset);

  env = bundlerEnv {
    name = "sure-gems-${release}";
    gemfile = src + "/Gemfile";
    gemdir = src;
    inherit ruby;
    gemset = gemsetStripped;
  };

  # One binary per systemd role, so the units and `nix run .# -- <role>` execute
  # the same code path instead of every consumer re-deriving `bundle exec …`.
  mkEntrypoint =
    name: command:
    pkgs.writeShellScriptBin name ''
      set -eu
      export GEM_HOME=${lib.escapeShellArg "${env}/${ruby.gemPath}"}
      export GEM_PATH="$GEM_HOME"
      # A unit sets BUNDLE_GEMFILE to its writable app root; interactive use
      # (`nix run .# -- web`) works from the package tree.
      export BUNDLE_GEMFILE="''${BUNDLE_GEMFILE:-$PWD/Gemfile}"
      export RAILS_ENV="''${RAILS_ENV:-production}"
      cd "''${SURE_APP_ROOT:-$PWD}"
      exec ${ruby}/bin/bundle exec ${command} "$@"
    '';

  entrypoints = {
    web = mkEntrypoint "sure-web" ''puma -C config/puma.rb -b "tcp://''${BIND_ADDRESS:-127.0.0.1}:''${PORT:-3000}"'';
    worker = mkEntrypoint "sure-worker" "sidekiq -C config/sidekiq.yml";
    migrate = mkEntrypoint "sure-migrate" "rails db:prepare";
  };

  # Copied verbatim from the build tree. `Gemfile`/`Gemfile.lock`/`.ruby-version`
  # are part of the runtime contract: the units run `bundle exec` against this
  # directory, and bundler needs the lockfile it was built with.
  installedPaths = [
    "app"
    "bin"
    "config"
    "db"
    "lib"
    "public"
    "vendor"
    "Rakefile"
    "config.ru"
  ];
in
stdenv.mkDerivation (finalAttrs: {
  pname = "sure";
  version = fullVersion;
  inherit src;

  nativeBuildInputs = [
    ruby
    env
    makeWrapper
  ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    # Writable copy: asset precompilation writes into the tree.
    cp -a . "$TMPDIR/app"
    cd "$TMPDIR/app"
    chmod -R u+w .

    export HOME="$TMPDIR"
    export RAILS_ENV=production
    export BUNDLE_FROZEN=true
    export BUNDLE_APP_CONFIG="$TMPDIR/.bundle"
    export GEM_HOME="${env}/${ruby.gemPath}"
    export GEM_PATH="$GEM_HOME"

    export SECRET_KEY_BASE_DUMMY=1
    # The gem's bundled CLI cannot run in the sandbox; use the patched copy of the
    # same upstream version.
    export TAILWINDCSS_INSTALL_DIR="${tailwindcss}/bin"

    bundle exec rails assets:precompile

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/share/sure"
    for path in ${lib.concatStringsSep " " installedPaths}; do
      cp -a "$TMPDIR/app/$path" "$out/share/sure/"
    done

    # The bundler inputs the units run `bundle exec` against. They live outside
    # `share/sure` so that the application tree is exactly the upstream allow
    # list; `sure-setup` copies them into the writable app root.
    mkdir -p "$out/share/bundle"
    cp -a "$TMPDIR/app/Gemfile" "$TMPDIR/app/Gemfile.lock" "$TMPDIR/app/.ruby-version" "$out/share/bundle/"

    # Always present, even for a `path:` input where no revision exists: the
    # migration unit writes the backup stamp from it. Calver only — see
    # `appVersion`.
    printf '%s\n' "${appVersion}" > "$out/share/sure/.sure-version"

    runHook postInstall
  '';

  postFixup = ''
    mkdir -p "$out/bin"

    # The bundler inputs live in `share/bundle` (the app tree is exactly
    # upstream's allow list), so BUNDLE_GEMFILE must point at that copy.
    # Pointing at `share/sure/Gemfile` fails with `Bundler::GemfileNotFound`.
    makeWrapper ${ruby}/bin/ruby "$out/bin/sure" \
      --add-flags "$out/share/sure/bin/rails" \
      --set-default RAILS_ENV production \
      --set GEM_HOME "${env}/${ruby.gemPath}" \
      --set GEM_PATH "${env}/${ruby.gemPath}" \
      --set BUNDLE_GEMFILE "$out/share/bundle/Gemfile" \
      ${lib.optionalString (shortCommit != null) "--set-default BUILD_COMMIT_SHA ${commit}"}

    ln -sf ${entrypoints.web}/bin/sure-web "$out/bin/sure-web"
    ln -sf ${entrypoints.worker}/bin/sure-worker "$out/bin/sure-worker"
    ln -sf ${entrypoints.migrate}/bin/sure-migrate "$out/bin/sure-migrate"
  '';

  passthru = {
    inherit
      env
      ruby
      commit
      release
      ;
    version = fullVersion;
    inherit appVersion;
    inherit entrypoints;
    appRoot = "${finalAttrs.finalPackage}/share/sure";
    gemPath = "${env}/${ruby.gemPath}";
  };

  meta = {
    description = "Self-hosted personal finance app (Rails + Sidekiq)";
    homepage = "https://github.com/we-promise/sure";
    license = lib.licenses.agpl3Only;
    mainProgram = "sure";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
})
