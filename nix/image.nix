{
  pkgs,
  app,
  entrypoint ? "sure-web",
  name ? "sure",
  tag ? "latest",
}:

# OCI image built from the *same* derivation `packages.default` provides.
#
# Why this exists: a native systemd unit is the recommended deployment, but not
# every consumer can run it that way (containers, Quadlet, Kubernetes, a
# dev-cluster, or a rollback escape hatch). Building the image from the Nix
# package keeps one build, one gem set and one version stamp across both.
pkgs.dockerTools.buildLayeredImage {
  inherit name tag;

  contents = [
    app
    pkgs.bash
    pkgs.coreutils
    pkgs.cacert
    pkgs.tzdata
    pkgs.curl
    pkgs.jemalloc
  ];

  config = {
    Entrypoint = [ "${app}/bin/${entrypoint}" ];
    Env = [
      "RAILS_ENV=production"
      "HOME=/rails"
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      "TZDIR=${pkgs.tzdata}/share/zoneinfo"
      "PORT=3000"
      "BIND_ADDRESS=0.0.0.0"
      "SURE_APP_ROOT=/rails"
    ];
    WorkingDir = "/rails";
    ExposedPorts = {
      "3000/tcp" = { };
    };
    Volumes = {
      "/rails/storage" = { };
      "/rails/tmp" = { };
      "/rails/log" = { };
    };
    Labels = {
      "org.opencontainers.image.title" = "sure";
      "org.opencontainers.image.version" = app.version;
      "org.opencontainers.image.revision" =
        if app.passthru.commit == null then "unknown" else app.passthru.commit;
      "org.opencontainers.image.licenses" = "AGPL-3.0-only";
    };
  };
}
