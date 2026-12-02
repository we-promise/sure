{
  pkgs,
  lib,
  module,
  system ? pkgs.stdenv.hostPlatform.system,
}:

# Cheap module regression check: evaluate `services.sure` and assert the shape a
# consumer depends on, without building a system or faking disks.
#
# What is pinned here is exactly what a consumer relies on and what broke before
# the module was reusable: the unit set, the role entrypoints the units exec,
# systemd credentials instead of `cat`, `StateDirectory` for the default state
# dir, hardening, and the environment the migration stamp needs.
let
  evaluated = lib.nixosSystem {
    inherit system;
    modules = [
      module
      {
        system.stateVersion = lib.trivial.release;
        # The minimum a real consumer must provide.
        services.sure = {
          enable = true;
          secrets.secretKeyBaseFile = "/run/secrets/sure/secret_key_base";
          database.name = "sure_production";
          database.user = "sure";
        };
        services.postgresql.enable = true;
      }
    ];
  };

  services = evaluated.config.systemd.services;

  exists = name: services ? ${name};

  # `ExecStart` is a store path to a generated script; its *content* (which
  # entrypoint it execs) is only readable after realisation, so those checks live
  # in the derivation below instead of in an eval-time assertion.
  scriptOf = name: services.${name}.serviceConfig.ExecStart;

  execStartPost = services.sure-web.serviceConfig.ExecStartPost or [ ];

  expectations = {
    "unit/setup-exists" = exists "sure-setup";
    "unit/web-exists" = exists "sure-web";
    "unit/worker-exists" = exists "sure-worker";
    "unit/migrate-exists" = exists "sure-migrate";

    "web/credential-secret-key-base" = builtins.any (
      c: lib.hasPrefix "SECRET_KEY_BASE:" c
    ) services.sure-web.serviceConfig.LoadCredential;
    "migrate/credential-secret-key-base" = builtins.any (
      c: lib.hasPrefix "SECRET_KEY_BASE:" c
    ) services.sure-migrate.serviceConfig.LoadCredential;

    "web/state-directory" = (services.sure-web.serviceConfig.StateDirectory or null) == "sure";
    "setup/state-directory" = (services.sure-setup.serviceConfig.StateDirectory or null) == "sure";
    "web/read-write-paths" =
      builtins.elem "/var/lib/sure" services.sure-web.serviceConfig.ReadWritePaths;
    "web/hardened" = (services.sure-web.serviceConfig.ProtectSystem or null) == "strict";
    "web/healthcheck-off-by-default" = execStartPost == [ ];
    "storage/default-off-state-dir" =
      evaluated.config.services.sure.storageDir == "/var/lib/sure/storage";

    "unit-names" =
      evaluated.config.services.sure.units == [
        "sure-setup.service"
        "sure-web.service"
        "sure-worker.service"
        "sure-migrate.service"
      ];

    "user/created" = evaluated.config.users.users.sure.isSystemUser;
    "package/from-consumer-nixpkgs" = evaluated.config.services.sure.package.pname or null == "sure";
  };

  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) expectations);
  report = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: ok: "${if ok then "ok  " else "FAIL"} ${name}") expectations
  );
in
if failed != [ ] then
  throw "sure module-eval: failed expectations: ${lib.concatStringsSep ", " failed}"
else
  pkgs.runCommand "sure-module-eval" { } ''
    set -eu
    grep -q "/bin/sure-web" ${scriptOf "sure-web"}
    grep -q "/bin/sure-worker" ${scriptOf "sure-worker"}
    grep -q "/bin/sure-migrate" ${scriptOf "sure-migrate"}
    # The migration unit also writes the backup stamp the container entrypoint
    # used to write; losing it silently degrades a consumer's backups.
    grep -q "\.sure-runtime" ${scriptOf "sure-migrate"}
    # The setup unit must exclude the three writable trees from the symlink farm.
    grep -q "storage|tmp|log" ${scriptOf "sure-setup"}
    {
      echo "sure module-eval (structure)"
      cat <<'REPORT'
    ${report}
    REPORT
      echo "ok   web/exec-sure-web (content)"
      echo "ok   worker/exec-sure-worker (content)"
      echo "ok   migrate/exec-sure-migrate (content)"
      echo "ok   migrate/stamp (content)"
    } > "$out"
  ''
