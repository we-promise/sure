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
  commit ? null,
}:

let
  ruby = ruby_3_4;

  env = bundlerEnv {
    name = "sure-gems";
    gemfile = ../Gemfile;
    inherit lockfile gemset ruby;
  };

  # The tailwindcss-ruby platform gem ships a bun-compiled CLI whose payload is
  # destroyed by the default strip, so the matching nixpkgs Tailwind 4 CLI is
  # used for asset compilation instead. Gemfile.lock still pins the gem itself
  # (it is only needed for its `tailwindcss:*` rake tasks).
  tailwindcss = pkgs.tailwindcss_4;

  shortCommit = if commit == null || commit == "" then null else builtins.substring 0 7 commit;

  version = if shortCommit == null then "unstable" else "unstable-${shortCommit}";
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
  ''
  + lib.optionalString (shortCommit != null) ''
    printf '%s\n' "${shortCommit}" > "$out/share/sure/.sure-version"
  ''
  + ''
    runHook postInstall
  '';

  # Wrapper so `nix run .#` has something to execute.
  postFixup = ''
    mkdir -p "$out/bin"
    makeWrapper ${ruby}/bin/ruby "$out/bin/sure" \
      --add-flags "$out/share/sure/bin/rails" \
      --set-default RAILS_ENV production \
      --set GEM_HOME "${env}/${ruby.gemPath}" \
      --set GEM_PATH "${env}/${ruby.gemPath}" \
      --set BUNDLE_GEMFILE "$out/share/sure/Gemfile" \
      ${lib.optionalString (shortCommit != null) "--set-default BUILD_COMMIT_SHA ${commit}"}
  '';

  passthru = {
    inherit
      env
      ruby
      platform
      lockfile
      commit
      ;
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
