# Reaching Sure over HTTPS with Tailscale

If you use [Tailscale](https://tailscale.com), you can give your Sure instance
its own name on your tailnet, such as `https://sure.<tailnet>.ts.net`, with a
valid HTTPS certificate, without a domain or a reverse proxy. Tailscale doesn't
expose anything to the internet, but Sure's own port 3000 is still published as
before; see [Only through Tailscale](#only-through-tailscale) to close it.

This works by adding a small Tailscale container next to Sure in your
`compose.yml`. It joins your tailnet as its own machine, gets a certificate from
Let's Encrypt (and renews it), and forwards requests to the `web` container.
Sure keeps answering on port 3000 as before.

## Before you start

In the [Tailscale admin console](https://login.tailscale.com/admin):

1. Turn on MagicDNS and HTTPS certificates under **DNS**. See
   [Enabling HTTPS](https://tailscale.com/kb/1153/enabling-https).
2. Create an [auth key](https://tailscale.com/kb/1085/auth-keys) under
   **Settings > Keys**. It is only used the first time the container starts.

Your machine name ends up in public Certificate Transparency logs. The service
itself stays reachable only from your tailnet.

## 1. Add the serve config

Next to your `compose.yml`, create `tailscale/serve.json`:

```json
{
  "TCP": { "443": { "HTTPS": true } },
  "Web": {
    "${TS_CERT_DOMAIN}:443": {
      "Handlers": { "/": { "Proxy": "http://web:3000" } }
    }
  },
  "AllowFunnel": { "${TS_CERT_DOMAIN}:443": false }
}
```

Keep `${TS_CERT_DOMAIN}` as written: the container fills in its own name.

## 2. Add the Tailscale container

In `compose.yml`, add this service:

```yaml
  tailscale:
    image: tailscale/tailscale:latest
    hostname: sure                      # becomes sure.<tailnet>.ts.net
    restart: unless-stopped
    environment:
      TS_AUTHKEY: ${TS_AUTHKEY:-}
      TS_STATE_DIR: /var/lib/tailscale
      TS_SERVE_CONFIG: /config/serve.json
      TS_USERSPACE: "true"
      TS_AUTH_ONCE: "true"              # use the key only if not logged in yet
    volumes:
      - tailscale-state:/var/lib/tailscale
      - ./tailscale:/config:ro
    depends_on:
      - web
    networks:
      - sure_net
```

and add the volume to the `volumes:` list at the bottom:

```yaml
volumes:
  # ...existing volumes
  tailscale-state:
```

Change `hostname` if you want a different name than `sure`.

## 3. Add the auth key and start

Add the key to `.env`:

```bash
TS_AUTHKEY=tskey-auth-...
```

Then start it and watch it log in:

```bash
docker compose up -d
docker compose logs -f tailscale
```

The first request to `https://sure.<tailnet>.ts.net` can take a few seconds
while the certificate is issued; the log shows `got cert` when it is done.

## 4. Clean up

- The login is stored in the `tailscale-state` volume, so you can remove
  `TS_AUTHKEY` from `.env` and revoke the key. If you ever delete the volume,
  you need a new key.
- Machines added with an auth key expire after a while (180 days by default).
  To keep Sure on your tailnet, open the machine in the admin console and
  [disable key expiry](https://tailscale.com/kb/1028/key-expiry), or use a
  [tagged](https://tailscale.com/kb/1068/tags) auth key.

## Notes

- **Keep `RAILS_FORCE_SSL` and `RAILS_ASSUME_SSL` at `"false"`**, as in
  `compose.example.yml` (both default to `true` if left out). Tailscale tells
  Sure when a request came in over HTTPS, so pages on the tailnet name already
  link to `https://`. With either set to `"true"`, `http://localhost:3000`
  redirects to `https://localhost:3000`, which doesn't work.
- **`ALLOWED_HOSTS`**: if you set it, add your Tailscale name (for example
  `sure.<tailnet>.ts.net`), and `localhost` if you still use port 3000. See
  [Restricting who can reach your instance](docker.md#restricting-who-can-reach-your-instance).
- **Email links**: if you send email, set `APP_DOMAIN` to the Tailscale name,
  for example `APP_DOMAIN=sure.<tailnet>.ts.net`, so links in emails point
  there (read **Passkeys** below first, as this can affect them). Keep it a
  bare host name, without `https://`, since it is also used
  for host checks, and make sure `compose.yml` passes it to both `web` and
  `worker`; see [Sending email (SMTP)](docker.md#sending-email-smtp). Emails
  are built outside a web request, so with the SSL settings above their links
  use `http://`, and this setup only answers on `https://`. Set
  `APP_PROTOCOL=https` in `.env` and pass it the same way, with
  `APP_PROTOCOL: ${APP_PROTOCOL}` in the `x-rails-env` anchor, so they use
  `https://`.
- **Passkeys**: a passkey works only on the one domain it was registered for.
  When `WEBAUTHN_RP_ID` is not set, Sure uses the RP ID from Rails
  credentials if there is one, then `APP_DOMAIN`, then `localhost`. So setting
  `APP_DOMAIN` to the Tailscale name can move passkeys from `localhost` to that
  name, and passkeys already registered on `localhost` stop working, even on
  `localhost`.

  To choose explicitly, first make `compose.yml` pass the settings to the
  containers by adding them to the `x-rails-env` anchor (the example file
  doesn't):

  ```yaml
  WEBAUTHN_RP_ID: ${WEBAUTHN_RP_ID:-}
  WEBAUTHN_ALLOWED_ORIGINS: ${WEBAUTHN_ALLOWED_ORIGINS:-}
  ```

  Then set them in `.env` and run `docker compose up -d`, before changing
  `APP_DOMAIN`. If you already set `WEBAUTHN_RP_ID` and passkeys work, keep
  your values.

  - To keep existing passkeys on a default install reached at
    `http://localhost:3000` (they then work only there, not on the Tailscale
    name): `WEBAUTHN_RP_ID=localhost` and
    `WEBAUTHN_ALLOWED_ORIGINS=http://localhost:3000`.
  - To use passkeys on the Tailscale name instead, and register them again
    there: `WEBAUTHN_RP_ID=sure.<tailnet>.ts.net` and
    `WEBAUTHN_ALLOWED_ORIGINS=https://sure.<tailnet>.ts.net`.

  See [WebAuthn MFA Configuration](webauthn.md).
- <a id="only-through-tailscale"></a>**Only through Tailscale**: to stop other
  machines on your network, or the internet on a public server, from reaching
  port 3000, replace the `web` port mapping with
  `127.0.0.1:${PORT:-3000}:3000`, and remove the `[::]` mapping if you added
  it for IPv6. The Tailscale container reaches Sure over the Docker network
  and doesn't need the published port. On Linux this needs Docker Engine 28.0
  or later: older releases let other machines on the same local network reach
  ports published to `127.0.0.1`.
