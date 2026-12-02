{
  lib,
  stdenv,
  bundlerEnv,
  makeWrapper,
  pkgs,
  ruby_3_4,
  src,
  platform,
  lockfile,
  gemset,
  ruby ? ruby_3_4,
  tailwindcss ? pkgs.tailwindcss_4,
  commit ? null,
}:

let
  env = bundlerEnv {
    name = "sure-gems";
    gemfile = ../Gemfile;
    inherit lockfile gemset ruby;
  };

  # The tailwindcss-ruby platform gem ships a bun-compiled CLI whose payload is
  # destroyed by the default strip, so the matching nixpkgs Tailwind 4 CLI is
  # used for asset compilation instead. Gemfile.lock still pins the gem itself
  # (it is only needed for its `tailwindcss:*` rake tasks).
  shortCommit = if commit == null || commit == "" then null else builtins.substring 0 7 commit;

  version = if shortCommit == null then "unstable" else "unstable-${shortCommit}";

  # One binary per systemd role. The units and `nix run .# -- <role>` then run
  # the same code path, instead of every consumer re-deriving
  # `bundle exec puma -C …` (or discovering that `nix run .# -- worker` used to
  # reach `rails worker`).
  mkEntrypoint =
    name: command:
    pkgs.writeShellScriptBin name ''
      set -eu
      export GEM_HOME=${lib.escapeShellArg "${env}/${ruby.gemPath}"}
      export GEM_PATH="$GEM_HOME"
      # A unit sets BUNDLE_GEMFILE to its writable app root; interactive use
      # (`nix run .# -- web`) works from a checkout too.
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
in
stdenv.mkDerivation (finalAttrs: {
  pname = "sure";
  inherit version src;

  # The bundle comes from bundlerEnv; nothing else is compiled at build time.
  nativeBuildInputs = [
    ruby
    env
    makeWrapper
  ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    # Writable copy: asset precompilation and bootsnap both write into the tree.
    cp -a . "$TMPDIR/app"
    cd "$TMPDIR/app"
    chmod -R u+w .

    export HOME="$TMPDIR"
    export RAILS_ENV=production
    export BUNDLE_FROZEN=true
    export BUNDLE_APP_CONFIG="$TMPDIR/.bundle"
    # The lockfile shipped here is the single-platform one the gemset was
    # generated from; the repo copy is multi-platform and would re-resolve.
    cp ${lockfile} Gemfile.lock
    export GEM_HOME="${env}/${ruby.gemPath}"
    export GEM_PATH="$GEM_HOME"

    export SECRET_KEY_BASE_DUMMY=1
    # The gem's bundled binary cannot be executed in the sandbox; use the
    # patched copy of the same upstream version.
    export TAILWINDCSS_INSTALL_DIR="${tailwindcss}/bin"

    bundle exec rails assets:precompile
    bundle exec bootsnap precompile -j 0 app/ lib/

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/share"
    cp -a "$TMPDIR/app" "$out/share/sure"

    # Written at runtime instead; seeded empty so the module can bind-mount or
    # symlink them into the writable app root.
    mkdir -p "$out/share/sure"/{tmp,log,storage}

    # Always present, even for a `path:` input where no revision exists: the
    # migration unit writes the backup stamp from it, and a missing file there
    # makes `clan backups`/borg refuse the archive version.
    printf '%s\n' "${version}" > "$out/share/sure/.sure-version"

    runHook postInstall
  '';

  # `sure` runs rails; the role binaries cover web/worker/migrate. Kept as
  # symlinks into the store so `passAsFile`/`PATH` behave and `nix run .#`
  # resolves `mainProgram` (sure).
  postFixup = ''
    mkdir -p "$out/bin"
    makeWrapper ${ruby}/bin/ruby "$out/bin/sure" \
      --add-flags "$out/share/sure/bin/rails" \
      --set-default RAILS_ENV production \
      --set GEM_HOME "${env}/${ruby.gemPath}" \
      --set GEM_PATH "${env}/${ruby.gemPath}" \
      --set BUNDLE_GEMFILE "$out/share/sure/Gemfile" \
      ${lib.optionalString (shortCommit != null) "--set-default BUILD_COMMIT_SHA ${commit}"}

    ln -sf ${entrypoints.web}/bin/sure-web "$out/bin/sure-web"
    ln -sf ${entrypoints.worker}/bin/sure-worker "$out/bin/sure-worker"
    ln -sf ${entrypoints.migrate}/bin/sure-migrate "$out/bin/sure-migrate"
  '';

  passthru = {
    inherit
      env
      ruby
      platform
      lockfile
      gemset
      commit
      version
      ;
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
