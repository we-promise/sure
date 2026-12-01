{
  pkgs,
  app,
  biome,
}:

# Development shell: the packaged bundle is already on GEM_PATH, so `bin/rails`
# and `bundle check` work without running `bundle install` first. GEM_HOME stays
# writable so a plain `bundle install` (e.g. after editing the Gemfile) does not
# try to write into the store.
pkgs.mkShell {
  name = "sure-dev";

  packages = [
    app.passthru.ruby
    pkgs.bundler
    pkgs.nodejs_22
    pkgs.postgresql
    pkgs.valkey
    pkgs.redis
    pkgs.vips
    pkgs.poppler-utils
    pkgs.sqlcipher
    pkgs.jemalloc
    pkgs.libyaml
    pkgs.openssl
    pkgs.zlib
    pkgs.libpq
    pkgs.gcc
    pkgs.gnumake
    pkgs.pkg-config
    pkgs.git
    biome
  ];

  shellHook = ''
    export GEM_HOME="$PWD/.direnv/gems"
    mkdir -p "$GEM_HOME"
    export GEM_PATH="${app.passthru.gemPath}:$GEM_HOME"
    export BUNDLE_USER_HOME="$PWD/.direnv/bundle"
    # Image/PDF processing and the MoneyMoney importer expect these on PATH.
    export LD_LIBRARY_PATH="${pkgs.vips}/lib:${pkgs.libyaml}/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

    if [ ! -f .env.local ] && [ -f .env.local.example ]; then
      echo "sure: copy .env.local.example to .env.local and run 'bin/setup' if the database is empty"
    fi
  '';
}
