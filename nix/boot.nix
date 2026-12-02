{
  pkgs,
  lib,
  module,
  system ? pkgs.stdenv.hostPlatform.system,
}:

# One VM, one closure. These are the failures that only ever showed up on a real
# deployment and that eval-time checks cannot see: the application tree as a
# symlink farm (assets/paths), peer auth over the Postgres socket, Sidekiq's
# `INFO` permission against the Redis ACL, and the backup stamp written by the
# migration unit.
#
# Requires a usable /dev/kvm where `nix flake check` runs; it is deliberately not
# re-exported by consumer repos whose CI may lack nested virtualisation.
let
  secret = name: text: {
    "sure/${name}".text = text;
  };

  # Fixed, obviously-fake material: 128 hex chars for SECRET_KEY_BASE, and
  # base64 of 32 bytes for the Active Record keys (Rails validates the shape).
  secretFiles =
    secret "secret_key_base" (lib.concatStrings (lib.replicate 8 "0123456789abcdef"))
    // secret "encryption_primary_key" "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="
    // secret "encryption_deterministic_key" "ZmVkY2JhOTg3NjU0MzIxMGZlZGNiYTk4NzY1NDMyMTA="
    // secret "encryption_key_derivation_salt" "c2FsdHNhbHRzYWx0c2FsdHNhbHRzYWx0c2FsdHNhbHQ=";
in
pkgs.testers.nixosTest {
  name = "sure-boot";

  nodes.machine =
    { ... }:
    {
      imports = [ module ];

      system.stateVersion = lib.trivial.release;
      virtualisation = {
        memorySize = 4096;
        cores = 2;
      };

      environment.systemPackages = [ pkgs.curl ];
      environment.etc = secretFiles;

      # Local services, provisioned through the module's opt-in options.
      services = {
        postgresql.enable = true;
        redis.servers.sure = {
          enable = true;
          port = 6379;
          bind = "127.0.0.1";
        };

        sure = {
          enable = true;
          port = 3010;

          secrets = {
            secretKeyBaseFile = "/etc/sure/secret_key_base";
            activeRecordEncryptionPrimaryKeyFile = "/etc/sure/encryption_primary_key";
            activeRecordEncryptionDeterministicKeyFile = "/etc/sure/encryption_deterministic_key";
            activeRecordEncryptionKeyDerivationSaltFile = "/etc/sure/encryption_key_derivation_salt";
          };

          # `createLocally` owns the database through nixpkgs' ensureDBOwnership,
          # which matches by name — hence the identical name here.
          database = {
            name = "sure";
            user = "sure";
            createLocally = true;
          };

          redis = {
            host = "127.0.0.1";
            port = 6379;
          };

          stateDir = {
            path = "/srv/sure";
            create = true;
          };

          migrations.autoRun = true;
          web.healthCheck.enable = true;

          extraEnvironment = {
            RAILS_ASSUME_SSL = "false";
            ALLOWED_HOSTS = "localhost";
            APP_DOMAIN = "localhost";
          };
        };
      };
    };

  testScript = ''
    start_all()

    machine.wait_for_unit("postgresql.service")
    machine.wait_for_unit("sure-setup.service", timeout=300)
    machine.wait_for_unit("sure-web.service", timeout=900)
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:3010/up", timeout=300)

    machine.wait_for_unit("sure-worker.service", timeout=300)
    machine.wait_until_succeeds(
        "journalctl -u sure-worker --no-pager | grep -qi 'sidekiq'", timeout=180
    )

    # The stamp the backup side of a deployment reads.
    machine.succeed("test -s /srv/sure/storage/.sure-runtime")
    machine.succeed("grep -q '^SURE_VERSION=' /srv/sure/storage/.sure-runtime")

    # Peer auth through the socket is what `database.mode = "socket"` relies on.
    machine.succeed("sudo -u sure psql -d sure -c 'select 1' >/dev/null")

    machine.shutdown()
  '';
}
