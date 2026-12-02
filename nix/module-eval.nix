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

  # Same module, opt-in provisioning switched on: this is the half of the
  # contract that eval-only tests otherwise miss.
  provisioned = lib.nixosSystem {
    inherit system;
    modules = [
      module
      {
        system.stateVersion = lib.trivial.release;
        services.sure = {
          enable = true;
          secrets.secretKeyBaseFile = "/run/secrets/sure/secret_key_base";
          database = {
            name = "sure";
            user = "sure";
            createLocally = true;
          };
          stateDir = {
            path = "/srv/sure";
            create = true;
          };
        };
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

    "provisioning/create-locally-off" = evaluated.config.services.sure.database.createLocally == false;
    "provisioning/state-dir-create-off" = evaluated.config.services.sure.stateDir.create == false;
    "provisioning/postgres-untouched" =
      (evaluated.config.services.postgresql.ensureDatabases or [ ]) == [ ];
    "provisioning/no-tmpfiles-rule" =
      !(builtins.any (r: lib.hasInfix "/srv/sure" r) (evaluated.config.systemd.tmpfiles.rules or [ ]));

    "provisioning/ensure-databases" =
      provisioned.config.services.postgresql.ensureDatabases == [ "sure" ];
    "provisioning/ensure-users" =
      builtins.map (u: u.name) provisioned.config.services.postgresql.ensureUsers == [
        "sure"
      ];
    "provisioning/db-ownership" = builtins.all (
      u: u.ensureDBOwnership
    ) provisioned.config.services.postgresql.ensureUsers;
    "provisioning/postgres-enabled" = provisioned.config.services.postgresql.enable;
    "provisioning/tmpfiles-rule" = builtins.any (r: lib.hasInfix "/srv/sure" r) (
      provisioned.config.systemd.tmpfiles.rules or [ ]
    );
    "provisioning/state-dir-default-off" =
      evaluated.config.services.sure.stateDir.path == "/var/lib/sure";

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
    # The setup unit materialises the app tree (a symlinked tree makes Rails.root
    # resolve into the read-only store) and refreshes it only per version.
    grep -q "\.sure-version-store" ${scriptOf "sure-setup"}
    grep -q "cp -a" ${scriptOf "sure-setup"}
    grep -q "storage" ${scriptOf "sure-setup"}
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
