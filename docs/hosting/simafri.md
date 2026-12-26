# Deploying Sure on a Simafri managed VPS

[Simafri](https://www.simafri.com) runs managed VPS: you keep full access to the server, while Simafri handles its
system and security updates, 24/7 monitoring and encrypted nightly backups kept off the machine.

Sure runs there from its own `compose.example.yml`, as in the [Docker guide](docker.md): the Rails web server, the
Sidekiq worker, PostgreSQL and Redis, with Caddy in front for HTTPS.

## Install

1. Download the sample Compose file of the release you install into a folder of its own:

   ```bash
   mkdir -p /opt/sure
   cd /opt/sure
   curl --fail --location --silent --show-error --output compose.yml https://raw.githubusercontent.com/we-promise/sure/v2026.11.30/compose.example.yml
   ```

2. Keep `compose.yml` as it is and put your changes in a `compose.override.yml` beside it. This one publishes the
   app on `127.0.0.1` only (`PORT` from `.env`, 8121 otherwise), tells Rails it is served over HTTPS, requires your own
   `SECRET_KEY_BASE` and passes your own encryption keys (see
   [Encrypting sensitive data](docker.md#encrypting-sensitive-data)):

   ```yaml
   x-sure-env: &sure_env
     SECRET_KEY_BASE: ${SECRET_KEY_BASE:?set SECRET_KEY_BASE in .env}
     ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY: ${ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY:?set it in .env}
     ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY: ${ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY:?set it in .env}
     ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT: ${ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT:?set it in .env}
     RAILS_ASSUME_SSL: "true"

   services:
     web:
       ports: !override
         - "127.0.0.1:${PORT:-8121}:3000"
       environment: *sure_env
     worker:
       environment: *sure_env
   ```

3. Generate the secrets into a `.env` file readable by root only, pin the image tag, then start the app:

   ```bash
   umask 077
   printf 'SURE_IMAGE_TAG=2026.11.30\nSECRET_KEY_BASE=%s\nPOSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 64)" "$(openssl rand -hex 24)" > .env
   printf 'ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=%s\nACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=%s\nACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=%s\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" >> .env
   mkdir -p backups
   umask 022
   docker compose up -d
   ```

4. Once the app answers, run the encryption conversion once, as described in
   [Encrypting data stored without encryption](docker.md#encrypting-data-stored-without-encryption): until then,
   2026.11.30 logs a `[SECURITY]` warning at each start, even on a new instance with its own keys. Go on only if each
   report shows `"ok":true` and `"failed_count":0`. On a failure the sequence stops with the app stopped: the
   report's `failed_samples` name the rows at fault, and the command is safe to run again.

   ```bash
   docker compose stop web worker &&
   docker compose run --rm web bin/rails "security:backfill_encryption[100,1]" &&
   docker compose run --rm web bin/rails "security:backfill_encryption[100,0]" &&
   docker compose up -d
   ```

5. Point your domain to the server, then add it to `/etc/caddy/Caddyfile` and run `sudo systemctl reload caddy`.
   Caddy obtains the certificate itself:

   ```txt
   sure.example.com {
   	reverse_proxy 127.0.0.1:8121
   }
   ```

6. Open the address and create your first account. To restrict future signups, see
   [Step 5a of the Docker guide](docker.md#step-5a-restrict-future-signups-optional).

## Backups and updates

Use the `backup` service of the Compose file, as described in
[Backups, upgrades and rollbacks](docker.md#backups-upgrades-and-rollbacks): `docker compose run --rm backup create`
takes a backup now, and `docker compose --profile backup up -d backup` takes one every day. Keep `.env` with them:
without its keys, the encrypted data cannot be read. In 2026.11.30, `backup restore` drops the live database before
loading the dump: stop `web` and `worker`, check that the disk has room for the dump, and keep another copy of the
backup off the server.

To update, download the new release's `compose.example.yml` as `compose.yml`, set `SURE_IMAGE_TAG` in `.env` to it,
then run `docker compose pull web worker` and `docker compose up -d`. Compare the `db` service before replacing the file:
the next releases move to PostgreSQL 18, with a new image and data mount, so keep the `db` service of your current
file or follow [PostgreSQL major version upgrades](docker.md#postgresql-major-version-upgrades) first.

A full walkthrough, with a restore and an upgrade tested on a Simafri VPS, is in the
[Simafri guide for Sure](https://www.simafri.com/en/guides/self-host-sure/).
