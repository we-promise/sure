{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:

# NixOS module for Sure: Rails (puma) web service, Sidekiq worker and a
# migration oneshot, all running natively from the packaged application.
#
# Standalone by design: nothing here knows about containers, reverse proxies or
# a specific database server. Everything the app needs at runtime arrives through
# `environmentFile`, the typed `secrets.*File` paths or `extraEnvironment`, so a
# downstream flake can drive it with a handful of options.
let
  cfg = config.services.sure;

  inherit (lib)
    concatMapStrings
    mkEnableOption
    mkIf
    mkOption
    optional
    optionalAttrs
    optionalString
    types
    ;

  defaultPackage = self.packages.${pkgs.stdenv.hostPlatform.system}.default;

  appRoot = "${cfg.package}/share/sure";
  stateDir = cfg.stateDir;
  appDir = "${stateDir}/app";

  ruby = cfg.package.passthru.ruby;
  gemPath = cfg.package.passthru.gemPath;
  commit = cfg.package.passthru.commit or null;

  # Only assemble an authority when there is something to authenticate with,
  # otherwise "redis://@host" would be malformed.
  redisAuth =
    if cfg.redis.username != null && cfg.redis.passwordFile != null then
      "${cfg.redis.username}:__REDIS_PASSWORD__@"
    else if cfg.redis.username != null then
      "${cfg.redis.username}:@"
    else if cfg.redis.passwordFile != null then
      ":__REDIS_PASSWORD__@"
    else
      "";

  redisUrl =
    if cfg.redis.url != null then
      cfg.redis.url
    else
      "redis://${redisAuth}${cfg.redis.host}:${toString cfg.redis.port}/${toString cfg.redis.db}";

  # Secrets are read at service start; only paths live in the store. When the
  # unit is started with LoadCredential, the credential of the same name wins.
  secretList =
    optional (cfg.secrets.secretKeyBaseFile != null) {
      name = "SECRET_KEY_BASE";
      file = cfg.secrets.secretKeyBaseFile;
    }
    ++ optional (cfg.secrets.activeRecordEncryptionPrimaryKeyFile != null) {
      name = "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY";
      file = cfg.secrets.activeRecordEncryptionPrimaryKeyFile;
    }
    ++ optional (cfg.secrets.activeRecordEncryptionDeterministicKeyFile != null) {
      name = "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY";
      file = cfg.secrets.activeRecordEncryptionDeterministicKeyFile;
    }
    ++ optional (cfg.secrets.activeRecordEncryptionKeyDerivationSaltFile != null) {
      name = "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT";
      file = cfg.secrets.activeRecordEncryptionKeyDerivationSaltFile;
    }
    ++ optional (cfg.secrets.railsMasterKeyFile != null) {
      name = "RAILS_MASTER_KEY";
      file = cfg.secrets.railsMasterKeyFile;
    }
    ++ optional (cfg.database.passwordFile != null) {
      name = "POSTGRES_PASSWORD";
      file = cfg.database.passwordFile;
    }
    ++ optional (cfg.database.urlFile != null) {
      name = "DATABASE_URL";
      file = cfg.database.urlFile;
    }
    ++ optional (cfg.redis.passwordFile != null) {
      name = "REDIS_PASSWORD";
      file = cfg.redis.passwordFile;
    };

  secretPreamble = ''
    read_secret() {
      _var=$1
      _file=$2
      if [ -n "''${CREDENTIALS_DIRECTORY:-}" ] && [ -r "$CREDENTIALS_DIRECTORY/$_var" ]; then
        _value=$(cat "$CREDENTIALS_DIRECTORY/$_var")
      elif [ -n "$_file" ] && [ -r "$_file" ]; then
        _value=$(cat "$_file")
      else
        return 0
      fi
      export "$_var=$_value"
    }
    ${concatMapStrings (
      s: "read_secret ${s.name} ${lib.escapeShellArg (toString s.file)}" + "\n"
    ) secretList}
    ${optionalString (cfg.redis.passwordFile != null) ''
      if [ -n "''${REDIS_PASSWORD:-}" ]; then
        export REDIS_URL="''${REDIS_URL/__REDIS_PASSWORD__/$REDIS_PASSWORD}"
      fi
    ''}
    if [ -z "''${DISABLE_JEMALLOC:-}" ] && [ -e ${pkgs.jemalloc}/lib/libjemalloc.so.2 ]; then
      export LD_PRELOAD="${pkgs.jemalloc}/lib/libjemalloc.so.2''${LD_PRELOAD:+:$LD_PRELOAD}"
    fi
  '';

  sharedEnv = {
    RAILS_ENV = "production";
    HOME = stateDir;
    BUNDLE_GEMFILE = "${appDir}/Gemfile";
    GEM_HOME = gemPath;
    GEM_PATH = gemPath;
    REDIS_URL = redisUrl;
  }
  // optionalAttrs (cfg.database.mode == "socket") {
    DB_HOST = cfg.database.socketDir;
    POSTGRES_DB = cfg.database.name;
    POSTGRES_USER = cfg.database.user;
  }
  // optionalAttrs (cfg.database.mode == "url" && cfg.database.url != null) {
    DATABASE_URL = cfg.database.url;
  }
  // optionalAttrs (commit != null) {
    BUILD_COMMIT_SHA = commit;
  }
  // cfg.extraEnvironment;

  # Helper tools used by the ExecStart scripts (cat/date/tr/sed/mkdir/ln/cp).
  unitPath = [
    pkgs.coreutils
    pkgs.gnused
    pkgs.gnugrep
    pkgs.findutils
  ];

  hardened = {
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    RemoveIPC = true;
    SystemCallArchitectures = "native";
    UMask = "0027";
    ReadWritePaths = [
      stateDir
      cfg.storageDir
    ];
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
      "AF_NETLINK"
    ];
  };
in
{
  options.services.sure = {
    enable = mkEnableOption "Sure (self-hosted personal finance)";

    package = mkOption {
      type = types.package;
      default = defaultPackage;
      defaultText = lib.literalExpression "sure.packages.\${system}.default";
      description = ''
        The Sure application package. It must provide `$out/share/sure` (the
        application tree) plus `passthru` attributes `ruby` and `gemPath`, which
        the flake's default package does.
      '';
    };

    createUser = mkOption {
      type = types.bool;
      default = true;
      description = "Create the service user and group.";
    };

    user = mkOption {
      type = types.str;
      default = "sure";
      description = "User the services run as.";
    };

    group = mkOption {
      type = types.str;
      default = "sure";
      description = "Group the services run as.";
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/sure";
      description = ''
        Writable state. Holds the symlinked application root (`app/`), uploads
        (`storage/`) and the `tmp/` and `log/` directories.
      '';
    };

    storageDir = mkOption {
      type = types.str;
      default = "${stateDir}/storage";
      defaultText = lib.literalExpression ''"''${config.services.sure.stateDir}/storage"'';
      description = ''
        Active Storage uploads. Symlinked into the application root as
        `storage/`; point this at a separate volume if uploads should live
        outside `stateDir`.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 3000;
      description = "Port puma listens on.";
    };

    bindAddress = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        Address puma binds to. Keep the default and put a reverse proxy in front
        unless the port is firewalled appropriately.
      '';
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open {option}`services.sure.port` in the firewall.";
    };

    environmentFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Optional systemd `EnvironmentFile` with additional environment variables
        (`APP_DOMAIN`, `ALLOWED_HOSTS`, SMTP, provider keys, …). Values are read
        at service start; prefer this for secrets so they never enter the store.
      '';
    };

    extraEnvironment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        APP_DOMAIN = "sure.example.org";
        RAILS_ASSUME_SSL = "true";
      };
      description = ''
        Extra non-secret environment variables for all Sure services. They end up
        in the unit's `Environment=`, so do not put credentials here.
      '';
    };

    secrets = {
      secretKeyBaseFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File with `SECRET_KEY_BASE`. Required for production. Rotating it
          invalidates sessions and cookies.
        '';
      };

      activeRecordEncryptionPrimaryKeyFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "File with `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`.";
      };

      activeRecordEncryptionDeterministicKeyFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "File with `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY`.";
      };

      activeRecordEncryptionKeyDerivationSaltFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "File with `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT`.";
      };

      railsMasterKeyFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File with `RAILS_MASTER_KEY`, only needed when
          `config/credentials.yml.enc` must be decrypted. Sure builds and runs
          without it when the encryption variables above are set.
        '';
      };
    };

    database = {
      mode = mkOption {
        type = types.enum [
          "socket"
          "url"
        ];
        default = "socket";
        description = ''
          `socket` connects over the Unix socket directory via `DB_HOST`, which
          is the natural choice for a local PostgreSQL and needs no password when
          peer authentication matches the service user. `url` sets
          `DATABASE_URL` and is the escape hatch for remote databases.
        '';
      };

      socketDir = mkOption {
        type = types.str;
        default = "/run/postgresql";
        description = "Directory holding the PostgreSQL Unix socket (`socket` mode).";
      };

      name = mkOption {
        type = types.str;
        default = "sure_production";
        description = "Database name.";
      };

      user = mkOption {
        type = types.str;
        default = cfg.user;
        defaultText = lib.literalExpression "config.services.sure.user";
        description = "Database role.";
      };

      passwordFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File with the database password for {option}`services.sure.database.user`.
          Not needed with peer authentication over the socket.
        '';
      };

      urlFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File with a full `DATABASE_URL`, used in `url` mode. Prefer this over
          {option}`services.sure.database.url` because it keeps credentials out of
          the Nix store.
        '';
      };

      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Full `DATABASE_URL` in `url` mode. Anything containing a password
          belongs in {option}`services.sure.database.urlFile` or
          {option}`services.sure.environmentFile` instead.
        '';
      };
    };

    redis = {
      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Value for `REDIS_URL` (Sidekiq and the Rails cache). When null it is
          assembled from the options below.
        '';
      };

      host = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "Redis/Valkey host used to assemble `REDIS_URL`.";
      };

      port = mkOption {
        type = types.port;
        default = 6379;
        description = "Redis/Valkey port used to assemble `REDIS_URL`.";
      };

      db = mkOption {
        type = types.int;
        default = 0;
        description = "Redis/Valkey database index.";
      };

      username = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Redis/Valkey ACL user, if the server requires one.";
      };

      passwordFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File with the Redis/Valkey password. Sidekiq calls `INFO` on connect, so
          an ACL'd user needs `+info`.
        '';
      };
    };

    web = {
      workers = mkOption {
        type = types.ints.unsigned;
        default = 1;
        description = "Puma worker processes (`WEB_CONCURRENCY`).";
      };

      threads = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "Puma threads per worker (`RAILS_MAX_THREADS`, also the DB pool size).";
      };

      extraServiceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Extra systemd service configuration for `sure-web`.";
      };
    };

    worker = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Run the Sidekiq worker. Disable for web-only instances.";
      };

      concurrency = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = ''
          Pass `-c` to Sidekiq. When null, `config/sidekiq.yml` derives the
          concurrency from `RAILS_MAX_THREADS`.
        '';
      };

      queues = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = "Pass `-q` per queue. When null, `config/sidekiq.yml` decides.";
      };

      extraServiceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Extra systemd service configuration for `sure-worker`.";
      };
    };

    migrations = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Define the `sure-migrate` oneshot unit.";
      };

      autoRun = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run `db:prepare` before the web and worker units start. Keep this off
          when migrations are applied out of band; `systemctl start sure-migrate`
          works either way.
        '';
      };
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Extra runtime packages on the services' `PATH` (e.g. for backups).";
    };

    hardening = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Apply the standard systemd sandboxing options.";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion =
          cfg.secrets.secretKeyBaseFile != null
          || cfg.environmentFile != null
          || cfg.extraEnvironment ? SECRET_KEY_BASE;
        message = ''
          services.sure: no SECRET_KEY_BASE configured. Set
          services.sure.secrets.secretKeyBaseFile (or provide SECRET_KEY_BASE via
          services.sure.environmentFile / extraEnvironment).
        '';
      }
      {
        assertion = cfg.database.mode != "url" || cfg.database.urlFile != null || cfg.database.url != null;
        message = ''
          services.sure: database.mode = "url" needs database.urlFile or
          database.url.
        '';
      }
    ];

    warnings =
      if cfg.worker.enable && cfg.redis.url == null && cfg.redis.passwordFile == null then
        [ "services.sure: no Redis password configured; Sidekiq expects an unauthenticated Redis/Valkey." ]
      else
        [ ];

    users.groups = optionalAttrs cfg.createUser { ${cfg.group} = { }; };

    users.users = optionalAttrs cfg.createUser {
      ${cfg.user} = {
        isSystemUser = true;
        group = cfg.group;
        home = stateDir;
        homeMode = "0750";
        description = "Sure personal finance";
      };
    };

    networking.firewall.allowedTCPPorts = optional cfg.openFirewall cfg.port;

    # systemd ignores an absolute StateDirectory, so the writable roots are
    # created (and owned) by tmpfiles before any unit starts.
    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 ${cfg.user} ${cfg.group} - -"
      "d ${cfg.storageDir} 0750 ${cfg.user} ${cfg.group} - -"
    ];

    systemd.services = lib.mkMerge [
      {
        sure-setup = {
          description = "Sure - prepare writable application root";
          wantedBy = [ "multi-user.target" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          before = [
            "sure-web.service"
            "sure-worker.service"
            "sure-migrate.service"
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = cfg.user;
            Group = cfg.group;
            ExecStart = pkgs.writeShellScript "sure-setup" ''
              set -eu

              app=${lib.escapeShellArg appDir}
              mkdir -p "$app"

              # The application tree is read-only in the store: symlink every
              # entry in, except the three trees that must stay writable.
              for entry in ${appRoot}/* ${appRoot}/.[!.]*; do
                [ -e "$entry" ] || continue
                name=$(basename "$entry")
                case "$name" in
                  storage|tmp|log) continue ;;
                esac
                ln -sfn "$entry" "$app/$name"
              done

              mkdir -p ${lib.escapeShellArg stateDir}/tmp ${lib.escapeShellArg stateDir}/log ${lib.escapeShellArg cfg.storageDir}
              ln -sfn ${lib.escapeShellArg stateDir}/tmp "$app/tmp"
              ln -sfn ${lib.escapeShellArg stateDir}/log "$app/log"
              ln -sfn ${lib.escapeShellArg cfg.storageDir} "$app/storage"

              # Bootsnap was precompiled at build time; seed the writable cache
              # with it once, otherwise the store copy would never be used.
              cache=${lib.escapeShellArg stateDir}/tmp/cache/bootsnap
              if [ -d ${appRoot}/tmp/cache/bootsnap ] && [ ! -e "$cache" ]; then
                mkdir -p "${lib.escapeShellArg stateDir}/tmp/cache"
                cp -r ${appRoot}/tmp/cache/bootsnap "$cache"
                # The store copy is read-only; bootsnap must be able to update it.
                chmod -R u+w "$cache"
              fi
            '';
          };
        };
      }

      {
        sure-web = {
          description = "Sure - web interface (puma)";
          wantedBy = [ "multi-user.target" ];
          after = [
            "network-online.target"
            "sure-setup.service"
          ]
          ++ optional (cfg.migrations.enable && cfg.migrations.autoRun) "sure-migrate.service";
          requires = [
            "sure-setup.service"
          ]
          ++ optional (cfg.migrations.enable && cfg.migrations.autoRun) "sure-migrate.service";
          environment = sharedEnv // {
            PORT = toString cfg.port;
            WEB_CONCURRENCY = toString cfg.web.workers;
            RAILS_MAX_THREADS = toString cfg.web.threads;
          };
          path = unitPath;
          serviceConfig = {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            WorkingDirectory = appDir;
            Restart = "on-failure";
            RestartSec = 5;
            EnvironmentFile = optional (cfg.environmentFile != null) cfg.environmentFile;
            ExecStart = pkgs.writeShellScript "sure-web" ''
              set -eu
              ${secretPreamble}
              cd ${lib.escapeShellArg appDir}
              exec ${ruby}/bin/bundle exec puma \
                -C config/puma.rb \
                -b tcp://${cfg.bindAddress}:${toString cfg.port}
            '';
          }
          // optionalAttrs cfg.hardening.enable hardened
          // cfg.web.extraServiceConfig;
        };
      }

      (optionalAttrs cfg.worker.enable {
        sure-worker = {
          description = "Sure - background worker (Sidekiq)";
          wantedBy = [ "multi-user.target" ];
          after = [
            "network-online.target"
            "sure-setup.service"
          ]
          ++ optional (cfg.migrations.enable && cfg.migrations.autoRun) "sure-migrate.service";
          requires = [
            "sure-setup.service"
          ]
          ++ optional (cfg.migrations.enable && cfg.migrations.autoRun) "sure-migrate.service";
          environment = sharedEnv // {
            RAILS_MAX_THREADS = toString cfg.web.threads;
          };
          path = unitPath;
          serviceConfig = {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            WorkingDirectory = appDir;
            Restart = "on-failure";
            RestartSec = 5;
            EnvironmentFile = optional (cfg.environmentFile != null) cfg.environmentFile;
            ExecStart = pkgs.writeShellScript "sure-worker" ''
              set -eu
              ${secretPreamble}
              cd ${lib.escapeShellArg appDir}
              exec ${ruby}/bin/bundle exec sidekiq \
                -C config/sidekiq.yml \
                ${optionalString (cfg.worker.concurrency != null) "-c ${toString cfg.worker.concurrency}"} \
                ${lib.concatMapStrings (q: "-q ${q} ") (
                  if cfg.worker.queues == null then [ ] else cfg.worker.queues
                )}
            '';
          }
          // optionalAttrs cfg.hardening.enable hardened
          // cfg.worker.extraServiceConfig;
        };
      })

      (optionalAttrs cfg.migrations.enable {
        sure-migrate = {
          description = "Sure - database migrations";
          wantedBy = optional cfg.migrations.autoRun "multi-user.target";
          after = [
            "network-online.target"
            "sure-setup.service"
          ];
          path = unitPath;
          requires = [ "sure-setup.service" ];
          environment = sharedEnv;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = cfg.user;
            Group = cfg.group;
            WorkingDirectory = appDir;
            EnvironmentFile = optional (cfg.environmentFile != null) cfg.environmentFile;
            ExecStart = pkgs.writeShellScript "sure-migrate" ''
              set -eu
              ${secretPreamble}
              cd ${lib.escapeShellArg appDir}
              ${ruby}/bin/bundle exec rails db:prepare

              # Same contract as the container entrypoint: the backup sidecar
              # reads this stamp and refuses a stale one.
              stamp=${lib.escapeShellArg cfg.storageDir}/.sure-runtime
              version=$(tr -d '[:space:]' < .sure-version 2>/dev/null || true)
              schema=$(sed -n 's/.*define(version: \([0-9_]*\)).*/\1/p' db/schema.rb 2>/dev/null | tr -d _ || true)
              if [ -n "$version" ] && [ -n "$schema" ] \
                && printf 'SURE_VERSION=%s\nSURE_COMMIT=%s\nSURE_SCHEMA_VERSION=%s\nSURE_STAMPED_AT=%s\n' \
                  "$version" ${
                    lib.escapeShellArg (if commit == null then "" else commit)
                  } "$schema" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$stamp.tmp" \
                && mv "$stamp.tmp" "$stamp"; then
                :
              else
                rm -f "$stamp" "$stamp.tmp"
                echo "warning: could not write $stamp; backups will need --version" >&2
              fi
            '';
          }
          // optionalAttrs cfg.hardening.enable hardened;
        };
      })
    ];
  };
}
