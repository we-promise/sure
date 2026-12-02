# Minimal standalone configuration used to prove the module evaluates without a
# consumer (and to document the smallest useful option set). It is not meant to
# be deployed as-is: the secret paths must exist on the target host.
_: # no module arguments are used
{
  system.stateVersion = "25.11";
  networking.hostName = "sure-example";

  boot.loader.grub.devices = [ "/dev/sda" ];
  fileSystems."/" = {
    device = "/dev/sda1";
    fsType = "ext4";
  };

  # Provisioning the role and database is the consumer's job (peer auth over the
  # socket uses the service user's name), so the example only enables PostgreSQL.
  services.postgresql.enable = true;

  services.sure = {
    enable = true;
    environmentFile = "/run/secrets/sure/env";
    secrets = {
      secretKeyBaseFile = "/run/secrets/sure/secret_key_base";
      activeRecordEncryptionPrimaryKeyFile = "/run/secrets/sure/encryption_primary_key";
      activeRecordEncryptionDeterministicKeyFile = "/run/secrets/sure/encryption_deterministic_key";
      activeRecordEncryptionKeyDerivationSaltFile = "/run/secrets/sure/encryption_key_derivation_salt";
    };
    database = {
      mode = "socket";
      name = "sure_production";
      user = "sure";
    };
    redis.host = "127.0.0.1";
    extraEnvironment = {
      APP_DOMAIN = "sure.example.org";
      RAILS_ASSUME_SSL = "false";
    };
  };
}
