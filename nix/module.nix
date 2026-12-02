{
  commit ? null,
}:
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
# `environmentFile`, the typed `secrets.*File` paths (installed as systemd
# credentials, so they may stay root-owned) or `extraEnvironment`, so a
# downstream flake can drive it with a handful of options.
#
# The package defaults to `nix/lib.nix`'s `mkApp` built with *this
# configuration's* nixpkgs, so a consumer that pins nixpkgs does not inherit the
# flake's pin, and `services.sure.package = pkgs.sure` (overlay) is equivalent.
let
  cfg = config.services.sure;

  inherit (lib)
    concatMapStrings
    escapeShellArg
    mkEnableOption
    mkIf
    mkOption
    optional
    optionalAttrs
    optionalString
    types
    ;

  glue = import ./lib.nix { inherit lib; };

  defaultPackage = glue.mkApp { inherit pkgs commit; };

  appRoot = "${cfg.package}/share/sure";
  stateDir = cfg.stateDir.path;
  appDir = "${stateDir}/app";

  gemPath = cfg.package.passthru.gemPath;

  # The package may come from a `path:` input (no revision). The module argument
  # is the fallback, and `version` is always written by the package now, so the
  # backup stamp never degrades to "unknown".
  appCommit = cfg.package.passthru.commit or commit;
  appVersion = cfg.package.passthru.version or "unstable";

  # `environmentFile` accepts one path or a list; everything below works on the
  # normalized list. Multiple files are appended in order, which is what a
  # consumer needs to layer a generated file under an operator-owned one.
  envFiles =
    if cfg.environmentFile == null then
      [ ]
    else if builtins.isList cfg.environmentFile then
      cfg.environmentFile
    else
      [ cfg.environmentFile ];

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

  # Secrets are read at service start; only paths live in the store. They are
  # installed with `LoadCredential`, so the files themselves may stay
  # root-owned — that is what makes this work with any file-based secret manager
  # without a chown step.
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
      s: "read_secret ${s.name} ${escapeShellArg (toString s.file)}" + "\n"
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
  // cfg.extraEnvironment;

  # Helper tools used by the ExecStart scripts (cat/date/tr/sed/mkdir/ln/cp).
  unitPath = [
    pkgs.coreutils
    pkgs.gnused
    pkgs.gnugrep
    pkgs.findutils
  ]
  ++ optional cfg.web.healthCheck.enable pkgs.curl;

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
    ]
    ++ cfg.hardening.extraReadWritePaths;
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
      "AF_NETLINK"
    ];
  };

  # systemd can only create `/var/lib/<name>`; a customized `stateDir` (a ZFS
  # dataset, a tmpfs, …) is the consumer's business. Without this, `sure-setup`
  # would have to `mkdir /var/lib/sure` as the unprivileged service user.
  stateDirConfig = optionalAttrs (cfg.stateDir.path == "/var/lib/sure") {
    StateDirectory = "sure";
    StateDirectoryMode = "0750";
  };

  credentialConfig = optionalAttrs (secretList != [ ]) {
    LoadCredential = map (s: "${s.name}:${toString s.file}") secretList;
  };

  healthCheckScript = pkgs.writeShellScript "sure-healthcheck" ''
    set -eu
    url="http://${cfg.bindAddress}:${toString cfg.port}${cfg.web.healthCheck.path}"
    i=0
    while [ "$i" -lt ${toString cfg.web.healthCheck.attempts} ]; do
      if ${pkgs.curl}/bin/curl -fsS --max-time 5 "$url" >/dev/null 2>&1; then
        exit 0
      fi
      i=$((i + 1))
      sleep ${toString cfg.web.healthCheck.intervalSeconds}
    done
    echo "sure: health check failed for $url" >&2
    exit 1
  '';

  # The unit names the rest of a deployment has to order against and restart.
  # Read-only so a consumer (a secret manager, a deploy script) can read them
  # instead of hardcoding strings that this module owns.
  units = [
    "sure-setup.service"
    "sure-web.service"
  ]
  ++ optional cfg.worker.enable "sure-worker.service"
  ++ optional cfg.migrations.enable "sure-migrate.service";
in
{
  options.services.sure = {
    enable = mkEnableOption "Sure (self-hosted personal finance)";

    package = mkOption {
      type = types.package;
      default = defaultPackage;
      defaultText = lib.literalExpression "sure.mkApp { inherit pkgs; }";
      description = ''
        The Sure application package. It must provide `$out/share/sure` (the
        application tree), `$out/bin/sure-{web,worker,migrate}` plus `passthru`
        attributes `ruby` and `gemPath`, which the flake's package does.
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
      description = "Service user.";
    };

    group = mkOption {
      type = types.str;
      default = "sure";
      description = "Service group.";
    };

    stateDir = {
      path = mkOption {
        type = types.str;
        default = "/var/lib/sure";
        description = ''
          Writable application root (`app/`, `tmp/`, `log/`). The default is
          created by `StateDirectory`; a customized path must exist and be
          writable by {option}`user` (for example a ZFS dataset), or set
          {option}`stateDir.create`.
        '';
      };

      create = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Create {option}`stateDir.path` (0750, owned by {option}`user`) through
          `systemd.tmpfiles` when it is not the default. Off by default: on the
          default path `StateDirectory` already creates it, and elsewhere the
          filesystem is usually the consumer's job (a dataset, a mount).
        '';
      };
    };

    storageDir = mkOption {
      type = types.str;
      default = "${cfg.stateDir.path}/storage";
      description = "Uploads (Active Storage) directory.";
    };

    port = mkOption {
      type = types.port;
      default = 3000;
      description = "TCP port puma listens on.";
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
      type = types.nullOr (types.either types.str (types.listOf types.str));
      default = null;
      example = [
        "/run/secrets/sure/env"
        "/run/secrets/sure/operator-env"
      ];
      description = ''
        Optional systemd `EnvironmentFile`(s) with additional environment
        variables (`APP_DOMAIN`, `ALLOWED_HOSTS`, SMTP, provider keys, …). Values
        are read at service start; prefer this for secrets that have no typed
        option of their own. Multiple files are read in order, later ones
        winning.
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

    restartTriggers = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "/run/secrets/sure/env" ];
      description = ''
        Additional `restartTriggers` for every unit that reads the environment
        (web, worker, migrate). Use this instead of hardcoding unit names in a
        secret manager's `restartUnits`.
      '';
    };

    units = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = units;
      description = ''
        The systemd units this module owns. Read-only: order against it, do not
        rename it.
      '';
    };

    secrets = {
      secretKeyBaseFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File with `SECRET_KEY_BASE`. Required for production. Rotating it
          invalidates sessions and cookies. Installed via `LoadCredential`, so
          the file may stay root-owned.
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
        description = "File with `RAILS_MASTER_KEY` (only for encrypted credentials).";
      };
    };

    database = {
      createLocally = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Provision {option}`database.name` and {option}`database.user` through
          `services.postgresql.ensureDatabases`/`ensureUsers` (peer auth, which
          is what socket mode expects) and enable PostgreSQL unless the consumer
          already did. Off by default: a consumer that provisions its own roles
          must stay in control.
        '';
      };

      mode = mkOption {
        type = types.enum [
          "socket"
          "url"
        ];
        default = "socket";
        description = ''
          `socket` connects through `socketDir` and relies on peer
          authentication, which is how `services.postgresql` and most
          provisioning modules create their roles. `url` uses
          {option}`database.url`/`database.urlFile` instead.
        '';
      };

      socketDir = mkOption {
        type = types.str;
        default = "/run/postgresql";
        description = "Directory holding the Unix socket (socket mode).";
      };

      name = mkOption {
        type = types.str;
        default = "sure_production";
        description = "Database name.";
      };

      user = mkOption {
        type = types.str;
        default = cfg.user;
        description = ''
          Database role. In socket mode peer auth means this must match
          {option}`user`.
        '';
      };

      passwordFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "File with the role's password (only needed in `url` mode / over TCP).";
      };

      urlFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "File with a complete `DATABASE_URL`.";
      };

      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Complete `DATABASE_URL`. Contains a password: prefer urlFile.";
      };
    };

    redis = {
      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Complete `REDIS_URL`, bypassing host/port/db/username below.";
      };

      host = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "Redis/Valkey host for Sidekiq.";
      };

      port = mkOption {
        type = types.port;
        default = 6379;
        description = "Redis/Valkey port.";
      };

      db = mkOption {
        type = types.int;
        default = 0;
        description = "Logical database index.";
      };

      username = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "ACL user (Valkey). Omit for a password-only instance.";
      };

      passwordFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "File with the password, spliced into `REDIS_URL` at start.";
      };
    };

    web = {
      workers = mkOption {
        type = types.ints.unsigned;
        default = 1;
        description = "puma workers (`WEB_CONCURRENCY`).";
      };

      threads = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "puma/Rails threads (`RAILS_MAX_THREADS`).";
      };

      healthCheck = {
        enable = mkEnableOption "a `/up` health check as `ExecStartPost` of the web unit";

        path = mkOption {
          type = types.str;
          default = "/up";
          description = "Path polled on {option}`bindAddress`:port.";
        };

        attempts = mkOption {
          type = types.ints.positive;
          default = 60;
          description = "Poll attempts before the unit start is declared failed.";
        };

        intervalSeconds = mkOption {
          type = types.ints.positive;
          default = 2;
          description = "Seconds between attempts.";
        };
      };

      extraServiceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Extra `serviceConfig` for `sure-web`.";
      };
    };

    worker = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Run Sidekiq.";
      };

      concurrency = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Sidekiq concurrency (`-c`).";
      };

      queues = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = "Sidekiq queues to process (`-q`), defaults to `config/sidekiq.yml`.";
      };

      extraServiceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Extra `serviceConfig` for `sure-worker`.";
      };
    };

    migrations = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Provide the `sure-migrate` oneshot (`rails db:prepare` + the backup stamp).";
      };

      autoRun = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run `sure-migrate` at boot, ordering web and worker after it. Leave
          off when a deploy pipeline runs migrations itself.
        '';
      };

      extraServiceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Extra `serviceConfig` for `sure-migrate`.";
      };
    };

    setup = {
      extraServiceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Extra `serviceConfig` for `sure-setup` (the symlink farm).";
      };
    };

    hardening = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Apply the standard systemd sandboxing options.";
      };

      extraReadWritePaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Paths outside `stateDir`/`storageDir` the app may write (mail spool, tmp, …).";
      };
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Extra packages on the units' `PATH`.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.database.createLocally || cfg.database.name == cfg.database.user;
        message = ''
          services.sure: `database.createLocally` needs `database.name` ==
          `database.user` (${cfg.database.user}), because
          `services.postgresql.ensureUsers.ensureDBOwnership` only matches a
          database named after the role. Rename the database or provision the
          role/database yourself and drop the option.
        '';
      }
      {
        assertion = cfg.secrets.secretKeyBaseFile != null;
        message = ''
          services.sure: `secrets.secretKeyBaseFile` is required. Rails refuses
          to boot in production without SECRET_KEY_BASE, and failing here turns
          that runtime crash into an evaluation error.
        '';
      }
    ];

    users.users = optionalAttrs cfg.createUser {
      ${cfg.user} = {
        isSystemUser = true;
        inherit (cfg) group;
        home = stateDir;
        homeMode = "0750";
        description = "Sure (self-hosted personal finance)";
      };
    };

    users.groups = optionalAttrs cfg.createUser {
      ${cfg.group} = { };
    };

    networking.firewall.allowedTCPPorts = optional cfg.openFirewall cfg.port;

    # Opt-in provisioning: the module never claims ownership of the database
    # server, it only asks it for a role/database when told to.
    services.postgresql = mkIf cfg.database.createLocally {
      enable = lib.mkDefault true;
      ensureDatabases = [ cfg.database.name ];
      # nixpkgs ties `ensureDBOwnership` to a database named after the role, so
      # it is only set when the two names match; the assertion below refuses the
      # combination it cannot express.
      ensureUsers = [
        {
          name = cfg.database.user;
          ensureDBOwnership = cfg.database.name == cfg.database.user;
        }
      ];
    };

    # systemd's StateDirectory only knows /var/lib/<name>; anything else needs an
    # explicit rule, and only when the consumer asked for it.
    systemd.tmpfiles.rules = optional (
      cfg.stateDir.create && cfg.stateDir.path != "/var/lib/sure"
    ) "d ${cfg.stateDir.path} 0750 ${cfg.user} ${cfg.group} -";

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
          inherit (cfg) restartTriggers;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = cfg.user;
            Group = cfg.group;
            ExecStart = pkgs.writeShellScript "sure-setup" ''
              set -eu

              app=${escapeShellArg appDir}
              store=${appRoot}
              marker="$app/.sure-version-store"
              want=$(cat "$store/.sure-version")

              # Rails derives `Rails.root` from `config/environment.rb`, resolving
              # symlinks: a symlinked app tree points it back into the read-only
              # store, and every write (`tmp`, `log`) fails with EROFS. So the app
              # tree is materialised instead of linked — 27 MiB, refreshed only
              # when the packaged version changes.
              if [ ! -f "$marker" ] || [ "$(cat "$marker")" != "$want" ]; then
                rm -rf "$app"
                mkdir -p "$app"
                cp -a "$store/." "$app/"
                # `cp -a src/. dst/` copies the source directory's mode onto
                # dst, so make it writable before adding anything else.
                chmod -R u+w "$app"
                # Bundler inputs live outside the application tree (upstream's
                # allow list), the units still need them under the app root.
                # Explicit files, not `dir/.`: copying a directory onto the app
                # root would re-apply that directory's mode and make it read-only.
                for f in Gemfile Gemfile.lock .ruby-version; do
                  cp -a "$store/../bundle/$f" "$app/$f"
                  chmod u+w "$app/$f"
                done
                printf '%s\n' "$want" > "$marker"
              fi

              mkdir -p ${escapeShellArg stateDir}/tmp ${escapeShellArg stateDir}/log ${escapeShellArg cfg.storageDir}
              ln -sfn ${escapeShellArg stateDir}/tmp "$app/tmp"
              ln -sfn ${escapeShellArg stateDir}/log "$app/log"
              ln -sfn ${escapeShellArg cfg.storageDir} "$app/storage"
            '';
          }
          // stateDirConfig
          // cfg.setup.extraServiceConfig;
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
            BIND_ADDRESS = cfg.bindAddress;
            WEB_CONCURRENCY = toString cfg.web.workers;
            RAILS_MAX_THREADS = toString cfg.web.threads;
          };
          path = unitPath ++ cfg.extraPackages;
          inherit (cfg) restartTriggers;
          serviceConfig = {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            WorkingDirectory = appDir;
            Restart = "on-failure";
            RestartSec = 5;
            EnvironmentFile = envFiles;
            ExecStart = pkgs.writeShellScript "sure-web" ''
              set -eu
              ${secretPreamble}
              cd ${escapeShellArg appDir}
              exec ${cfg.package}/bin/sure-web
            '';
            ExecStartPost = optional cfg.web.healthCheck.enable healthCheckScript;
          }
          // stateDirConfig
          // credentialConfig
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
          path = unitPath ++ cfg.extraPackages;
          inherit (cfg) restartTriggers;
          serviceConfig = {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            WorkingDirectory = appDir;
            Restart = "on-failure";
            RestartSec = 5;
            EnvironmentFile = envFiles;
            ExecStart = pkgs.writeShellScript "sure-worker" ''
              set -eu
              ${secretPreamble}
              cd ${escapeShellArg appDir}
              exec ${cfg.package}/bin/sure-worker \
                ${optionalString (cfg.worker.concurrency != null) "-c ${toString cfg.worker.concurrency}"} \
                ${concatMapStrings (q: "-q ${q} ") (if cfg.worker.queues == null then [ ] else cfg.worker.queues)}
            '';
          }
          // stateDirConfig
          // credentialConfig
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
          path = unitPath ++ cfg.extraPackages;
          requires = [ "sure-setup.service" ];
          environment = sharedEnv;
          inherit (cfg) restartTriggers;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = cfg.user;
            Group = cfg.group;
            WorkingDirectory = appDir;
            EnvironmentFile = envFiles;
            ExecStart = pkgs.writeShellScript "sure-migrate" ''
              set -eu
              ${secretPreamble}
              cd ${escapeShellArg appDir}
              ${cfg.package}/bin/sure-migrate

              # Same contract as the container entrypoint: the backup sidecar
              # reads this stamp and refuses a stale one.
              stamp=${escapeShellArg cfg.storageDir}/.sure-runtime
              version=$(tr -d '[:space:]' < .sure-version 2>/dev/null || true)
              [ -n "$version" ] || version=${escapeShellArg appVersion}
              schema=$(sed -n 's/.*define(version: \([0-9_]*\)).*/\1/p' db/schema.rb 2>/dev/null | tr -d _ || true)
              if [ -n "$version" ] && [ -n "$schema" ] \
                && printf 'SURE_VERSION=%s\nSURE_COMMIT=%s\nSURE_SCHEMA_VERSION=%s\nSURE_STAMPED_AT=%s\n' \
                  "$version" ${escapeShellArg (if appCommit == null then "" else appCommit)} \
                  "$schema" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$stamp.tmp" \
                && mv "$stamp.tmp" "$stamp"; then
                :
              else
                rm -f "$stamp" "$stamp.tmp"
                echo "warning: could not write $stamp; backups will need --version" >&2
              fi
            '';
          }
          // stateDirConfig
          // credentialConfig
          // optionalAttrs cfg.hardening.enable hardened
          // cfg.migrations.extraServiceConfig;
        };
      })
    ];
  };
}
