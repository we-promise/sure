# Self Hosting Sure with Docker

This guide will help you setup, update, and maintain your self-hosted Sure application with Docker Compose. Docker Compose is the most popular and recommended way to self-host the Sure app.

## Setup Guide

Follow the guide below to get your app running.

### Step 1: Install Docker

Complete the following steps:

1. Install Docker Engine by following [the official guide](https://docs.docker.com/engine/install/)
2. Start the Docker service on your machine
3. Verify that Docker is installed correctly and is running by opening up a terminal and running the following command:

```bash
# If Docker is setup correctly, this command will succeed
docker run hello-world
```

### Step 2: Configure your Docker Compose file and environment

#### Create a directory for your app to run

Open your terminal and create a directory where your app will run. Below is an example command with a recommended directory:

```bash
# Create a directory on your computer for Docker files (name it whatever you like)
mkdir -p ~/docker-apps/sure

# Once created, navigate your current working directory to the new folder
cd ~/docker-apps/sure
```

#### Copy our sample Docker Compose file

Make sure you are in the directory you just created and run the following command:

```bash
# Download the sample compose.yml file from the GitHub repository
curl --fail --location --silent --show-error --output compose.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.yml
```

This command will do the following:

1. Fetch the sample docker compose file from the latest release, so it matches the `stable` image (the copy on `main` follows development)
2. Creates a file in your current directory called `compose.yml` with the contents of the example file

At this point, you should have `compose.yml` in your directory. It includes an optional `backup` service; see [Backups, upgrades and rollbacks](#backups-upgrades-and-rollbacks).

### Step 3 (required): Configure your environment

`compose.yml` requires a `SECRET_KEY_BASE` you provide yourself — there is no built-in default. This isn't just a Rails formality: `SECRET_KEY_BASE` also seeds the automatic generation of your Active Record encryption keys (used to encrypt provider API tokens/keys and other sensitive data at rest) when you don't set `ACTIVE_RECORD_ENCRYPTION_*` explicitly. A shared or guessable value would mean session cookies can be forged **and** your encryption keys can be computed by anyone. Follow the steps below before starting the app.

> **Upgrading an existing install?** Keep the `SECRET_KEY_BASE` it already runs with; generating a new one makes already-encrypted data unreadable. See [Upgrading an install that is already running](#upgrading-an-install-that-is-already-running-keep-your-secret_key_base).

#### Create your environment file

In order to configure the app, you will need to create a file called `.env`, which is where Docker will read environment variables from.

To do this, you should get our .env.example as a starting point:

```bash
[ -e .env ] || (umask 077 && curl --fail --location --silent --show-error --output .env https://raw.githubusercontent.com/we-promise/sure/main/.env.example)
```

The command does nothing if `.env` already exists, and creates it readable only by you. An existing `.env` keeps its permissions; run `chmod 600 .env` to restrict it. Upgrading an install that is already running? Don't download `.env.example`; see [Upgrading an install that is already running](#upgrading-an-install-that-is-already-running-keep-your-secret_key_base).

Optional linked-account balance anchoring is documented separately; see [Linked-account balance anchoring](balance-anchors.md) before enabling `BALANCE_REUSE_EXPLAINED_ANCHOR`.

#### Generate the app secret key

The app requires an environment variable called `SECRET_KEY_BASE` to run.

We will first need to generate this in the terminal. If you have `openssl` installed on your computer, you can generate it with the following command:

```bash
openssl rand -hex 64
```

_Alternatively_, you can generate a key without openssl or any external dependencies by pasting the following bash command in your terminal and running it:

```bash
head -c 64 /dev/urandom | od -An -tx1 | tr -d ' \n' && echo
```

Once you have generated a key, save it and move on to the next step.

#### Fill in your environment file

Open the file named `.env` that we created in a prior step using your favorite text editor.

Fill in this file with the following variables:

```txt
SECRET_KEY_BASE="replacemewiththegeneratedstringfromthepriorstep"
POSTGRES_PASSWORD="replacemewithyourdesireddatabasepassword"
```

To encrypt sensitive data such as bank credentials with your own keys, set them now, before the first start; see [Encrypting sensitive data](#encrypting-sensitive-data).

#### Restricting who can reach your instance

These optional variables tighten things once your instance is reachable from
the internet. All are unset by default, and leaving them unset keeps the app
answering to any `Host`. Cross-origin browser requests are refused unless an
origin is listed.

| Variable | Purpose |
|---|---|
| `ALLOWED_ORIGINS` | Comma-separated list of browser origins allowed to call the app cross-origin, including the scheme, for example `https://app.example.com,https://staging.example.com`. Without it the app answers cross-origin requests the way any site does by default: it does not. Native mobile clients are unaffected, since they send no `Origin` header. |
| `APP_DOMAIN` | The single host your instance is served on. Used as the fallback for `ALLOWED_ORIGINS`, and added to the `Host` allow-list once `ALLOWED_HOSTS` is set. On its own it does not turn the `Host` check on. |
| `ALLOWED_HOSTS` | Comma-separated hostnames the app answers to. Setting it turns the `Host` check on, with `APP_DOMAIN` added to the list. One host per entry: a leading dot is refused rather than read as a wildcard, and IPv6 goes in brackets, `[::1]`. |

Prefer `ALLOWED_ORIGINS` when a reverse proxy terminates TLS for you. The
`APP_DOMAIN` fallback has to guess the scheme from `RAILS_FORCE_SSL` and
`RAILS_ASSUME_SSL`, so with both off, a common setting behind Traefik, NGINX or
a Cloudflare Tunnel, it builds an `http://` origin while the browser sends
`https://` and the request is refused.

Setting `ALLOWED_HOSTS` turns on DNS-rebinding protection: any request whose
`Host` header is neither in `ALLOWED_HOSTS` nor `APP_DOMAIN` is refused with a
403. List every name you reach the app by, such as a LAN address, a Tailscale
name or `localhost`, or those requests stop working. The `/up` health endpoint
is always exempt, so container probes keep passing. With
`compose.example.ai.yml`, Pipelock forwards MCP requests to the app with the
`Host` header `web:3000`, so add `web` to `ALLOWED_HOSTS` or every MCP call
through it is refused.

Without `ALLOWED_HOSTS`, the app answers to any `Host`, whether or not
`APP_DOMAIN` is set, and logs a `[SECURITY]` warning when the web server
starts.

Like the SMTP settings below, these reach the app only when `compose.yml` lists
them in the `x-rails-env` anchor, for example `ALLOWED_HOSTS: ${ALLOWED_HOSTS}`.
Setting them in `.env` alone does nothing; see **Passing the settings to the
containers** under [Sending email (SMTP)](#sending-email-smtp).

#### Using HTTPS

Assuming you want to access your instance from the internet, you should have secured your URL address with an SSL certificate.  
The Docker instance runs in plain HTTP and you need to tell it that you are redirecting your HTTPS stream to the HTTP one.  
To do this, edit the `compose.yml` file and find the line stating:  

```yaml
RAILS_ASSUME_SSL: "false"
```

and change it to `true`

```yaml
RAILS_ASSUME_SSL: "true"
```

Links in emails then use `https://` too. A setup that keeps `RAILS_ASSUME_SSL` off sets `APP_PROTOCOL` for that instead; see [Sending email (SMTP)](#sending-email-smtp).

If you only need HTTPS inside your own [Tailscale](https://tailscale.com) network, see [Reaching Sure over HTTPS with Tailscale](tailscale.md) instead; that setup keeps `RAILS_ASSUME_SSL` at `"false"`.

#### Sending email (SMTP)

Sure sends email through an SMTP server that you provide. Email is sent by the background worker (the `worker` service), not by `web`, so the worker must have these settings.

On a self-hosted instance, Sure sends these emails:

- Password reset links, when password sign-in is enabled.
- A confirmation link when a user changes their email address, but only when **Require email confirmation** is on under Settings > Self-Hosting. When it is off, the new address is saved straight away and nothing is sent.
- Rule notifications, from rules with a "Send email notification" action.
- The follow-up email after a PDF import is processed.
- A daily summary to every super admin after the demo family is refreshed, but only when **Enable daily demo family refresh** is on under Settings > Self-Hosting and a demo family has been selected for it. It is off by default.

Invitations are emailed only when SMTP is fully set up: `SMTP_ADDRESS` and `APP_DOMAIN` are set, `EMAIL_SENDER` is not the default `sender@sure.local`, `SMTP_PORT` (if set) is a valid port, and `SMTP_USERNAME` and `SMTP_PASSWORD` are both set or both left out. **System health** (`/admin/system_health`) shows "SMTP settings are present." when they are. Otherwise no invitation email is sent: after you add a member, copy the invitation link from Settings > Profile Info and send it to them yourself.

| Variable | What it does | Default when not set |
|----------|--------------|----------------------|
| `SMTP_ADDRESS` | Host name of your SMTP server, for example `smtp.example.com`. | None. Required to send email. |
| `SMTP_PORT` | Port of your SMTP server. | `25` |
| `SMTP_USERNAME` | User name for logging in to the SMTP server. | None (no login) |
| `SMTP_PASSWORD` | Password for logging in to the SMTP server. | None |
| `SMTP_TLS_ENABLED` | `true` uses TLS from the start of the connection (SMTPS, usually port 465). Any other value connects in plain text and switches to TLS with STARTTLS when the server offers it (usually port 587). | Off |
| `SMTP_TLS_SKIP_VERIFY` | `true` turns off verification of the SMTP server's certificate. | Off (the certificate is verified) |
| `SSL_CA_FILE` | Path inside the container to a CA certificate (PEM) for verifying a server with a self-signed or internal certificate. The file must be mounted into the containers; see **Using a custom CA certificate** below. | None |
| `EMAIL_SENDER` | Address that emails are sent from, for example `sure@example.com`. | `sender@sure.local` |
| `APP_DOMAIN` | Host name your instance is reached at, for example `sure.example.com`. Used to build links in emails. It does not restrict which `Host` the app answers to unless `ALLOWED_HOSTS` is also set; see [Restricting who can reach your instance](#restricting-who-can-reach-your-instance). | None |
| `APP_PROTOCOL` | `https` or `http`: the scheme of links in emails. Emails are built outside any web request, so links can't take the scheme from it. Set `https` when a proxy serves your instance over HTTPS while `RAILS_FORCE_SSL` and `RAILS_ASSUME_SSL` are both `"false"`, as with [Tailscale](tailscale.md). | `https` when `RAILS_FORCE_SSL` or `RAILS_ASSUME_SSL` is on, otherwise `http` |

A few things to watch:

- `SMTP_TLS_ENABLED` and `SMTP_TLS_SKIP_VERIFY` are on only when the value is exactly the string `true`. `True`, `1` or `yes` all count as off.
- If `EMAIL_SENDER` is not set, email goes out from `sender@sure.local`, which many mail servers reject. Set it to an address your SMTP server is allowed to send from.

**Passing the settings to the containers**

Docker Compose uses `.env` to fill in the `${...}` values in `compose.yml`. It does not pass `.env` to the containers as a whole. A variable set only in `.env` does not reach the app unless `compose.yml` lists it.

Both `web` and `worker` merge the shared `x-rails-env` anchor, so add the keys there once and both services get them. If you run the AI setup from `compose.ai.yml` (see [Using the AI compose file](#using-the-ai-compose-file) below), that file has its own `x-rails-env` anchor with no SMTP keys, so add the same keys there instead:

```yaml
x-rails-env: &rails_env
  # ...existing keys...
  APP_DOMAIN: ${APP_DOMAIN}
  EMAIL_SENDER: ${EMAIL_SENDER}
  SMTP_ADDRESS: ${SMTP_ADDRESS}
  SMTP_PORT: ${SMTP_PORT:-465}
  SMTP_USERNAME: ${SMTP_USERNAME}
  SMTP_PASSWORD: ${SMTP_PASSWORD}
  SMTP_TLS_ENABLED: ${SMTP_TLS_ENABLED:-true}
+  # Only when an otherwise valid certificate uses an untrusted CA:
  # SMTP_TLS_SKIP_VERIFY: ${SMTP_TLS_SKIP_VERIFY:-false}
```

Any other variable from the table reaches the app only if you add it to the anchor the same way. `SMTP_TLS_SKIP_VERIFY` is shown commented out because turning off certificate checks is a last resort; prefer `SSL_CA_FILE` (see **Using a custom CA certificate** below).

The table above lists the app's own defaults. This snippet sets different ones for Compose: port 465 with TLS from the start of the connection (SMTPS), the same values `.env.example` ships with. For a server that uses STARTTLS on port 587, set `SMTP_PORT` and `SMTP_TLS_ENABLED` in `.env` as shown below.

Then set the values in `.env`:

```txt
APP_DOMAIN="sure.example.com"
EMAIL_SENDER="sure@example.com"
SMTP_ADDRESS="smtp.example.com"
SMTP_USERNAME="replacemewithyoursmtpusername"
SMTP_PASSWORD="replacemewithyoursmtppassword"
# For STARTTLS on port 587 instead of SMTPS on 465:
# SMTP_PORT="587"
# SMTP_TLS_ENABLED="false"
```

+Set each key you list in the anchor that has no default in the plain `${VAR}` form. Docker Compose passes such a key that has no value in `.env` as an empty value, not as unset. An empty `EMAIL_SENDER` replaces the `sender@sure.local` fallback with an empty address, and an empty `SMTP_USERNAME` still makes the app try to log in. If your server needs no login, leave the `SMTP_USERNAME` and `SMTP_PASSWORD` lines out of the anchor. Keys written as `${VAR:-default}`, such as `SMTP_PORT` and `SMTP_TLS_ENABLED` above, are different: Compose uses the default when the `.env` value is unset or empty.

**Using a custom CA certificate**

If your SMTP server's certificate is signed by an internal CA or is self-signed, mount the CA certificate into the containers and point `SSL_CA_FILE` at it. Add `SSL_CA_FILE` to the anchor, and the volume to both `web` and `worker`, since both merge the anchor:

```yaml
x-rails-env: &rails_env
  # ...existing keys...
  SSL_CA_FILE: /certs/my-ca.crt

services:
  web:
    volumes:
      - app-storage:/rails/storage
      - ./my-ca.crt:/certs/my-ca.crt:ro
  worker:
    volumes:
      - app-storage:/rails/storage
      - ./my-ca.crt:/certs/my-ca.crt:ro
```

The worker is the service that sends email, so it is the one that must have the file. The same setting is also used for other outbound HTTPS connections; see [Self-signed certificate support](oidc.md#self-signed-certificate-support) for the certificate format and troubleshooting.

Pull request [#2811](https://github.com/we-promise/sure/pull/2811), which is still open, would pass `.env` to both services directly. If it is merged, listing the keys in the anchor is no longer needed.

**Applying changes**

Run `docker compose up -d` after changing `compose.yml` or `.env`. It recreates the containers whose settings changed. `docker compose restart` keeps the old environment, so new settings do not take effect.

To check what the worker sees, without printing the password:

```bash
docker compose exec worker bin/rails runner 'p ActionMailer::Base.smtp_settings.slice(:address, :port, :user_name, :tls)'
docker compose exec worker printenv EMAIL_SENDER APP_DOMAIN
```

#### WebAuthn MFA (passkeys and security keys)

If you enable passkeys, Touch ID, Windows Hello, or hardware security keys as MFA credentials, pin the WebAuthn relying party settings in your `.env` file:

```txt
WEBAUTHN_RP_ID="example.com"
WEBAUTHN_ALLOWED_ORIGINS="https://sure.example.com"
```

`WEBAUTHN_RP_ID` should usually be your registrable domain, not a full URL. See [WebAuthn MFA Configuration](webauthn.md) before changing hostnames or reverse proxy settings for an instance with registered passkeys.

#### Privacy policy and terms links (optional)

To link your own privacy policy and terms of service from the login, signup and onboarding pages, set their full URLs in your `.env` file:

```txt
LEGAL_PRIVACY_URL="https://example.com/privacy"
LEGAL_TERMS_URL="https://example.com/terms"
```

`compose.example.yml` passes both to the app through its `x-rails-env` anchor. If your `compose.yml` was copied before they were added, add them there yourself:

```yaml
x-rails-env: &rails_env
  # ...existing keys...
  LEGAL_PRIVACY_URL: ${LEGAL_PRIVACY_URL:-}
  LEGAL_TERMS_URL: ${LEGAL_TERMS_URL:-}
```

`/privacy` and `/terms` then redirect to these URLs. Each footer link appears only when its URL is set, so an instance without them shows neither link. Restart the app after changing them; the redirects are read at boot.

#### Sending outbound traffic through a proxy (optional)

Sure can send its outgoing web requests, such as bank syncs, price lookups and AI calls, through an HTTP proxy. This is useful if your network requires one, or if you want to log or limit which sites Sure can reach.

Add these to the `x-rails-env` anchor in `compose.yml`, so that both `web` and `worker` get them:

```yaml
x-rails-env: &rails_env
  # ...existing keys...
  HTTP_PROXY: "http://proxy.example.com:3128"
  HTTPS_PROXY: "http://proxy.example.com:3128"
  NO_PROXY: "ollama,minio.example.lan"
```

- **Set both `HTTP_PROXY` and `HTTPS_PROXY`, to the same address.** Some parts of Sure read only one of them. With `HTTPS_PROXY` alone, most bank syncs and Anthropic chat connect directly, without a warning.
- **Start the address with `http://`**, even in `HTTPS_PROXY`. It is the address of the proxy, not of the sites Sure connects to. An `https://` proxy address is not supported.
- **List services on your own network in `NO_PROXY`**, separated by commas, so Sure connects to them directly. Include any host you use in settings such as `OPENAI_URI_BASE`, `GENERIC_S3_ENDPOINT`, `QDRANT_URL` or `MEMPOOL_SPACE_URL`. Write `example.lan` rather than `.example.lan`: it covers `example.lan` and everything under it. `localhost` never uses the proxy, and `db` and `redis` don't need to be listed.

Setting these only in `.env` does nothing; see **Passing the settings to the containers** under [Sending email (SMTP)](#sending-email-smtp). If you use `compose.example.ai.yml`, they are already set to send traffic through [Pipelock](pipelock.md); change them there instead. On Kubernetes, see [Outbound proxy](../../charts/sure/README.md#outbound-proxy) in the Helm chart guide.

Apply the change with `docker compose up -d`, then check that both services have the settings:

```bash
docker compose exec web printenv HTTP_PROXY HTTPS_PROXY NO_PROXY
docker compose exec worker printenv HTTP_PROXY HTTPS_PROXY NO_PROXY
```

If you use the AI setup, add `-f compose.ai.yml` after `docker compose` in all three commands. Without it, Docker reads `compose.yml` and can recreate the containers without the AI file's settings.

Next, sync an account and look for its provider in the proxy's log. Ruby may log that `HTTP_PROXY` is discouraged; you can ignore that.

**SimpleFIN shows up as an IP address.** For security, Sure connects to the exact address it checked, so the proxy sees the IP address of the SimpleFIN server instead of its name. If your proxy allows sites by name only, it blocks SimpleFIN syncs even when the name is allowed. You can allow the IP address instead, but syncs stop if that address changes.

If your proxy inspects HTTPS traffic with its own certificate, Sure must trust it too; see **Using a custom CA certificate** under [Sending email (SMTP)](#sending-email-smtp).

**What doesn't use the proxy**

These connect directly even with both variables set:

- Trade Republic's live connection (WebSocket), which its syncs need
- Stripe
- Push notifications to Apple devices through the mobile app
- A SimpleFIN bridge on plain `http://`
- Email (SMTP), the database and Redis, which don't use HTTP

If you block all direct internet access, the ones that reach the internet stop working unless you allow them separately.

#### Binding to IPv6 (optional)

By default Sure listens on `0.0.0.0:3000` (IPv4 wildcard) inside the container and Docker publishes the port on the host's IPv4 interface only. If you want the app reachable over IPv6 as well, two things need to change:

1. **Tell the app to bind to `[::]`** by setting `BINDING=::` in the container environment. `BINDING` is Rails' native env var for the server bind address. On any kernel with `net.ipv6.bindv6only=0` (the default on Linux and macOS) a single `[::]` bind is **dual-stack**: it accepts both IPv6 and IPv4 clients from the same socket. You do not need two binds and you do not need two ports.
2. **Tell Docker to publish the host port on IPv6** by adding a bracketed-host `ports:` entry alongside the existing IPv4 one.

In `compose.yml`:

```yaml
services:
  web:
    ports:
      - ${PORT:-3000}:3000
      - "[::]:${PORT:-3000}:3000"
    environment:
      <<: *rails_env
      BINDING: "::"
```

With both changes in place, `http://127.0.0.1:3000/` and `http://[::1]:3000/` both work against the same container.

**Note:** Docker's default userland proxy already bridges host-side IPv6 publishes to the container's internal IPv4 address, so in many setups just adding the `[::]:` port entry is enough. Setting `BINDING=::` inside the container only becomes load-bearing when the Docker daemon has `"ipv6": true` + `"ip6tables": true` configured (uncommon for self-hosters) and forwards raw IPv6 packets into the container via netfilter instead of the proxy. Setting both is harmless and future-proof.

If you are running behind a reverse proxy that terminates TLS, nothing else changes — `proxy_pass http://[::1]:3000` and `proxy_pass http://127.0.0.1:3000` both work because the `[::]` bind is dual-stack.

#### Local development bind

For `bin/dev` on your own machine, the server now defaults to Rails' native `localhost` bind (`127.0.0.1` + `[::1]`) — only reachable from the same machine. If you need external access (phone on the same WiFi, devcontainer port forwarding, LAN testing), set the Rails-native env var:

```bash
BINDING=0.0.0.0 bin/dev   # reachable from LAN
BINDING=::       bin/dev  # IPv6 dual-stack
```

The bundled devcontainer at `.devcontainer/docker-compose.yml` already pins `BINDING: "0.0.0.0"` so Docker port forwarding reaches the app — no manual override needed when using the devcontainer.

### Step 4: Run the app

You are now ready to run the app. Start with the following command to make sure everything is working:

```bash
docker compose up
```

This will pull our official Docker image and start the app. You will see logs in your terminal.

Open your browser, and navigate to `http://localhost:3000`.

If everything is working, you will see the Sure login screen.

### Step 5: Create your account

The first time you run the app, you will need to register a new account by hitting "create your account" on the login page.

1. Enter your email
2. Enter a password

### Step 5a: Restrict future signups (optional)

After creating your initial admin account, you can control how other people join your self-hosted instance from **Settings > Self-Hosting > Onboarding**.

- **Open**: Anyone can create an account from the registration page.
- **Invite-only**: New account creation stays enabled. Signups require a valid invite code unless you configure a default family for invite-only onboarding.
- **Closed**: The registration page is disabled for new signups.

If you do not want additional self-service registrations, switch the instance to **Closed** after the initial setup.

### Step 6: Run the app in the background

Most self-hosting users will want the Sure app to run in the background on their computer so they can access it at all times. To do this, hit `Ctrl+C` to stop the running process, and then run the following command:

```bash
docker compose up -d
```

The `-d` flag will run Docker Compose in "detached" mode. To verify it is running, you can run the following command:

```
docker compose ls
```

### Step 7: Enjoy!

Your app is now set up. You can visit it at `http://localhost:3000` in your browser.

If you find bugs or have a feature request, be sure to read through our [contributing guide here](https://github.com/we-promise/sure/wiki/How-to-Contribute-Effectively-to-Sure).

## AI features, external assistant, and Pipelock

Sure ships with a separate compose file for AI-related features: `compose.example.ai.yml`. It adds:

- **Pipelock** (always on): AI agent security proxy for outbound tunnel controls and inbound MCP scanning
- **Ollama + Open WebUI** (optional `--profile local-ai`): local LLM inference

### Using the AI compose file

```bash
# Download both compose files
curl --fail --location --silent --show-error --output compose.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.yml
curl --fail --location --silent --show-error --output compose.ai.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.ai.yml
curl --fail --location --silent --show-error --output pipelock.example.yaml https://github.com/we-promise/sure/releases/latest/download/pipelock.example.yaml

# Set SECRET_KEY_BASE in .env first, as in Step 3 above. Existing install: keep the key
# it runs with (see "Upgrading an install that is already running" below)

# Run with Pipelock (no local LLM)
docker compose -f compose.ai.yml up -d

# Run with Pipelock + Ollama
docker compose -f compose.ai.yml --profile local-ai up -d
```

### Setting up the external AI assistant

The external assistant delegates chat to a remote AI agent instead of calling LLMs directly. The agent calls back to Sure's `/mcp` endpoint for financial data (accounts, transactions, balance sheet).

1. Set the MCP endpoint credentials in your `.env`:
   ```bash
   MCP_API_TOKEN=generate-a-random-token-here
   MCP_USER_EMAIL=your@email.com   # must match an existing Sure user
   ```

2. Set the external assistant connection:
   ```bash
   EXTERNAL_ASSISTANT_URL=https://your-agent/v1/chat/completions
   EXTERNAL_ASSISTANT_TOKEN=your-agent-api-token
   ```

3. Choose how to activate:
   - **Per-family (UI):** Go to Settings > Self-Hosting > AI Assistant, select "External"
   - **Global (env):** Set `ASSISTANT_TYPE=external` to force all families to use external

To use the bundled OpenClaw service instead of a separately hosted agent, start the `external-assistant` profile. This profile starts OpenClaw without the local Ollama or Open WebUI services:

```bash
docker compose -f compose.ai.yml --profile external-assistant up -d
```

See [docs/hosting/ai.md](ai.md) for full configuration details including agent ID, session keys, and email allowlisting.

### Pipelock security proxy

Pipelock sits between Sure and external services. The default Compose file provides:

- MCP request and response scanning for DLP, prompt injection, and tool poisoning
- HTTPS tunnel controls for destination, SSRF, rate, budget, CONNECT headers, and optional signed receipts

The example doesn't enable TLS interception, so Pipelock can't read encrypted HTTPS request or response bodies. Docker Compose also doesn't prevent a client from bypassing the proxy.

When using `compose.example.ai.yml`, Pipelock is always running. External AI agents should connect to port 8889 (MCP reverse proxy) instead of directly to Sure's `/mcp` on port 3000.

For full Pipelock configuration, see [docs/hosting/pipelock.md](pipelock.md).

## Running Sure on small (512 MB) hosts

Sure runs comfortably on hosts or containers limited to 512 MB of RAM, which makes it a good fit for the smallest tiers on platforms like Render, Fly.io, or a cheap VPS. This section summarizes what fits, what does not, and how to handle the jobs that do not.

### What fits in 512 MB

Measured on a production deploy of the official image with the tuning below:

- Boot, first-run onboarding, and everyday use (dashboard, transactions, budgets, reports)
- Small bank syncs and CSV imports
- Scheduled (cron) jobs such as exchange-rate refreshes

Steady-state memory sits around **352 MB**, leaving comfortable headroom under a 512 MB limit.

### What does not fit in 512 MB

- **The demo-data generator** ("Load sample/demo data"): this is the one operation that deterministically exceeds 512 MB. On a 512 MB container it climbs to the limit and gets OOM-killed mid-generation (observed flat at ~680 MB on a 2 GB container, ~5 minutes). Because the generation runs in the worker, the symptom is a sample-data load that never completes, sometimes with all rows silently rolled back.
- **Very large first-time imports or historical syncs** (tens of thousands of rows) can also exceed the limit. Import your history in smaller batches, or temporarily raise the memory limit for the initial import and lower it afterwards.
- **AI features**: the assistant flavors need extra headroom. If you enable AI, run at least 1 GB.

### Tuning already in the image

The official image ships with the memory tuning that makes 512 MB viable, so no extra configuration is needed:

- **jemalloc** preloaded to reduce memory fragmentation
- **YJIT** (Ruby's JIT) enabled
- **Puma constrained to 1 worker x 3 threads** (`WEB_CONCURRENCY=1`, `RAILS_MAX_THREADS=3`)

If you run your own process supervisor instead of the official image, set those same values.

The worker splits `RAILS_MAX_THREADS` between its default and AI lanes (`RAILS_AI_MAX_THREADS`, default `1`), so keep the worker's value at `2` or more; see [Where AI jobs run](ai.md#where-ai-jobs-run-sidekiq-lanes).

### Limit interface languages

To reduce startup memory, set `SURE_LOCALES` in `.env`. For example, `SURE_LOCALES=en` enables English only. Use `SURE_LOCALES=fr,pt-BR` for French, Brazilian Portuguese and English. English is always available as a fallback. An empty value or a list with no recognized codes keeps all languages enabled. Sure logs unrecognized codes at startup. Use the codes shown in Settings → Preferences.

Both example Compose files pass this setting to the web and worker services. For an older Compose file, add `SURE_LOCALES: ${SURE_LOCALES:-}` under `x-rails-env`. Recreate both services after changing the setting.

Sure skips disabled languages when it selects a language for the interface, generated insights and cleanup messages, push notifications, and the bills calendar feed. Existing preferences remain in the database. Sure keeps the formats and translated names it needs to read imports and recognize existing categories and transactions.

### Operational note for the sample-data button

If you want to load sample/demo data on a small host:

1. Raise the **worker's** memory limit (the generator runs in the worker process, not the web process). On Render, bump the worker service's plan; on Docker Compose, raise the worker container's memory limit.
2. Apply the change with a **fresh deploy/restart of the worker**. Note for Render specifically: plan changes only take effect on the next deploy - they do **not** apply on a plain restart.
3. Load the sample data, then optionally drop the worker back to the small plan with another fresh deploy.

## Daily market data import

Sure imports security prices once a day, Monday to Friday. By default the import runs at 22:00 UTC, about an hour after the New York close. To change the time or turn the import off, open **Settings > Self-Hosting** and use the market data import options under the sync settings. The time you save there is interpreted in your browser's timezone.

You can also set the defaults in your `.env` file. A value saved on the settings page always takes precedence over these variables:

```txt
MARKET_DATA_SYNC_ENABLED=1        # 1 = on, anything else = off
MARKET_DATA_SYNC_TIME=22:00       # HH:MM, 24-hour clock
MARKET_DATA_SYNC_TIMEZONE=UTC     # IANA name such as Europe/Berlin; unknown names fall back to UTC
```

**Upgrading from an earlier version:** the import used to be a fixed entry in `config/schedule.yml`. It is now created by the worker when it starts, from the settings above. Without any change on your side it keeps running at 22:00 UTC, Monday to Friday. If prices stop updating after an upgrade, open `/sidekiq` (see [Inspecting background jobs](#inspecting-background-jobs-sidekiq)), check that the **Cron** tab lists `import_market_data`, and look for `[MarketDataScheduler]` lines in the worker log (`docker compose logs worker`). Saving the import time once on the settings page recreates the job.

### Hosts that sleep (laptops, NAS)

Scheduled jobs such as the daily account sync and the market data import only run if the worker is awake within 10 minutes of their scheduled time. A run missed by more than that is skipped until the next day. If your host sleeps overnight, either schedule the jobs for a time it is awake, or let missed runs catch up by raising the grace period in your `.env` file:

```txt
SIDEKIQ_CRON_GRACE_PERIOD_SECONDS=86400   # default 600 (10 minutes)
```

When the worker wakes, each job then runs once for its most recent missed time, but only if that time is within the grace period; otherwise it waits for its next scheduled time (older missed runs are not replayed). For example, a Friday 22:00 import missed until Monday morning needs `259200` (3 days) to catch up; with `86400` it waits until Monday 22:00.

The value only reaches the worker if your compose file passes it: the current `compose.example.yml` and `compose.example.ai.yml` forward it in the `x-rails-env` block. If your `compose.yml` was copied from an older example, add `SIDEKIQ_CRON_GRACE_PERIOD_SECONDS: ${SIDEKIQ_CRON_GRACE_PERIOD_SECONDS:-}` under `x-rails-env`. After changing it, run `docker compose up -d worker` (`docker compose -f compose.ai.yml up -d worker` for the AI compose file) to recreate the worker; `docker compose restart` keeps the old value.

## How long cached results are kept

Sure caches calculated results, such as report totals and net worth charts, in Redis. An entry with no expiry of its own is removed after 2 days, so results that are no longer used don't fill Redis up. Anything still in use is calculated again the next time it is needed. To keep entries longer, set a whole number of days above 0 in your `.env` file:

```txt
CACHE_DEFAULT_EXPIRY_DAYS=7   # default 2
```

Leave it empty for the default. Any other value is ignored, with a warning in the log. A higher number means fewer recalculations but more memory used by Redis.

The value only reaches the app if your compose file passes it: the current `compose.example.yml` and `compose.example.ai.yml` forward it in the `x-rails-env` block. If your `compose.yml` was copied from an older example, add `CACHE_DEFAULT_EXPIRY_DAYS: ${CACHE_DEFAULT_EXPIRY_DAYS:-}` under `x-rails-env`. After changing it, run `docker compose up -d web worker` (`docker compose -f compose.ai.yml up -d web worker` for the AI compose file) to recreate both services.

The setting applies to entries written from then on. Entries stored without an expiry by an earlier version stay in Redis.

## How to update your app

The mechanism that updates your self-hosted Sure app is the GHCR (Github Container Registry) Docker image that you see in the `compose.yml` file:

```yml
image: ghcr.io/we-promise/sure:${SURE_IMAGE_TAG:-stable}
```

We recommend using one of the following images, but you can pin your app to whatever version you'd like (see [packages](https://github.com/we-promise/sure/pkgs/container/sure)):

- `ghcr.io/we-promise/sure:latest` (latest `alpha`)
- `ghcr.io/we-promise/sure:stable` (latest release)

Release candidates require an explicit version tag such as `2026.11.30-rc.1`;
they do not update either `latest` or `stable`.

By default, your app _will NOT_ automatically update. Take a backup first (see below), then run:

```bash
cd ~/docker-apps/sure # Navigate to whatever directory you configured the app in
docker compose run --rm backup create # Back up the current version (optional, recommended)
docker compose pull web worker # Pull the newest image for your tag
docker compose up -d # Restart on the new version; database migrations run automatically
```

### Upgrading an install that is already running: keep your `SECRET_KEY_BASE`

Older example compose files shipped a built-in `SECRET_KEY_BASE` default. Current ones don't, so after refreshing `compose.yml` from the example, `docker compose up` stops with "Set SECRET_KEY_BASE in your .env file". **Do not generate a new value for an existing install.** Put the value your install already runs with into `.env` first (if you never set one, it is the old built-in default shown below).

To check which value that is, see [Find the values in use](encryption.md#before-you-start-find-the-values-in-use). It also works after you have downloaded the new `compose.yml`, as long as the old `web` container still exists, so don't run `docker compose down` before you have the value.

These values are public, so treat an install that runs on one of them as compromised:

- the old built-in default of the example compose files:

  ```txt
  SECRET_KEY_BASE="a7523c3d0ae56415046ad8abae168d71074a79534a7062258f8d1d51ac2f76d3c3bc86d86b6b0b307df30d9a6a90a2066a3fa9e67c5e6f374dbd7dd4e0778e13"
  ```

- `secret-value`, set by earlier copies of `.env.example`
- the literal text `$(openssl rand -hex 64)`, if you pasted that line from an earlier version of the [Hetzner guide](hetzner.md) into `.env` (Compose does not run it)
- a placeholder left unchanged from a hosting guide, such as `replacemewiththegeneratedstringfromthepriorstep`

If yours is one of them, still put exactly that value into `.env` for now, because your data may be encrypted with keys derived from it. Then move off it as described below. The compose files accept any non-empty value, so a successful start does not mean your key is private.

Don't download `.env.example` onto an existing install: its `POSTGRES_USER` and `POSTGRES_PASSWORD` (`postgres`) differ from the compose defaults (`sure_user` and `sure_password`) your database was created with. If the install has no `.env` yet, create an empty one with `(umask 077 && touch .env)`.

Why: unless `ACTIVE_RECORD_ENCRYPTION_*` are set explicitly, your encryption keys are derived from `SECRET_KEY_BASE`. Changing it makes everything already encrypted under the old keys (provider tokens, API keys in settings, user emails and other encrypted fields) impossible to decrypt, which breaks logins and syncs. It also signs everyone out.

Releases that recognize your public value log a `[SECURITY]` warning at boot. Older releases miss some or all of these values, so don't read a missing warning as proof that your key is private.

If your `.env` already sets `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`, `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY` and `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT`, your data is encrypted with those keys, not with keys derived from `SECRET_KEY_BASE`. Keep them unchanged and skip steps 1 and 2: change `SECRET_KEY_BASE` and re-encrypt the settings as described below. To rotate explicit keys as well, follow [Encryption key rotation](encryption.md), which keeps the replaced keys readable as a `previous` scheme.

Otherwise, move your data to new encryption keys first, with a backup taken and the app stopped:

1. Generate new keys with `docker compose run --rm web bin/rails db:encryption:init` and put the three values into `.env` as `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`, `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY` and `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT`. Keep `SECRET_KEY_BASE` unchanged for now.
2. Stop the app and re-encrypt everything under the new keys. `ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE` holds the `SECRET_KEY_BASE` your data was encrypted with; it makes the keys derived from it a `previous` scheme ([key rotation](https://guides.rubyonrails.org/active_record_encryption.html#key-rotation)), so existing data still decrypts:

```bash
docker compose stop web worker
read -rs ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE && export ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE   # paste the SECRET_KEY_BASE the data was encrypted with
docker compose run --rm -e ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE web bin/rails "security:backfill_encryption[100,1]"  # dry run
```

Continue only if the dry run lists every table with `"failed_count":0`. Then write the changes:

```bash
docker compose run --rm -e ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE web bin/rails "security:backfill_encryption[100,0]"  # writes
unset ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE
```

Start the app only if the JSON report on the last line of the write shows `"ok":true` and `"failed_count":0`; otherwise keep it stopped, restore the backup or fix the listed rows and run the write again:

```bash
docker compose up -d
```

Pass the variable only to these commands, never put it into `.env` or `compose.yml`: while it is set, Rails writes deterministically encrypted values (emails, tokens, API keys) with the old key. Only after that is it safe to change `SECRET_KEY_BASE`. Generating a fresh value right away is only safe for a new install.

If you already changed `SECRET_KEY_BASE` and logins or syncs broke, run step 2 with the old value in `ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE`, then re-encrypt the settings as described next.

Changing `SECRET_KEY_BASE` also affects settings. API keys and tokens saved on the self-hosting settings page (OpenAI and Anthropic tokens, market data and property valuation keys, and similar) are encrypted with a key derived from `SECRET_KEY_BASE` itself, not with the Active Record keys above, so the `previous` scheme does not cover them. Right after the change those settings no longer decrypt: the app does not show an error, it sends the stored ciphertext as the key and the provider rejects it. Re-encrypt them once, with the old value in `OLD_SECRET_KEY_BASE`:

```bash
read -rs OLD_SECRET_KEY_BASE && export OLD_SECRET_KEY_BASE   # paste the previous value; keeps it out of your shell history
docker compose run --rm -e OLD_SECRET_KEY_BASE web bin/rails "security:rotate_setting_secrets[1]"   # dry run: lists what would change
docker compose run --rm -e OLD_SECRET_KEY_BASE web bin/rails "security:rotate_setting_secrets[0]"   # writes
unset OLD_SECRET_KEY_BASE
```

Check that the dry run's report shows `"dry_run":true`. It marks fields it would move as `would_reencrypt`; after the second command they read `reencrypted`. If nothing decrypts with the value you gave, the task stops with `old_secret_key_base_did_not_match`: check the value. Anything listed under `not_decryptable` was saved under neither value (or as plaintext before settings encryption existed); re-enter those keys on the settings page. If you prefer not to run the task, note the keys before the change and re-enter them afterwards.

### Re-encrypting data after an encryption-related update

If a release note mentions a fix to Active Record encryption configuration, data written before you updated may still be stored as plaintext. Convert it as described in [Encrypting data stored without encryption](#encrypting-data-stored-without-encryption).

`web` and `worker` read whether the conversion has finished only when they start. The procedure stops both before converting and starts them again afterwards, so they pick up the result.

### Upgrade note: instance-wide settings need a super admin

Provider credentials (such as Plaid), the shared AI connection settings (LLM provider, endpoints, API keys and models), sync settings, and the external assistant connection are stored once for the whole instance and apply to every family. On an instance with more than one family, only a `super_admin` can change them. When there is a single family, its admins keep access. Family-scoped choices, such as which assistant a family uses, stay with that family's admins.

Installs created before the first user was automatically made `super_admin` may have no super admin at all. If your instance has more than one family (for example, because someone else signed up), these instance-wide settings are hidden after the update and saving them returns "not authorized". Promote your own user once:

```bash
docker compose exec web bin/rails runner 'User.find_by!(email: "you@example.com").update!(role: :super_admin)'
```

After that, you can promote other users at `/admin/users`. See section 3.5 of the [OIDC guide](oidc.md) for the console variant.

## How to change which updates your app receives

Set `SURE_IMAGE_TAG` in your `.env` file to a channel (`stable`, `latest`) or a specific version (for example `0.7.4`):

```bash
SURE_IMAGE_TAG=0.7.4
```

After doing this, pull and restart the app:

```bash
docker compose pull web worker
docker compose up -d
```

## Backups, upgrades and rollbacks

The `backup` service in `compose.example.yml` takes full backups of your instance. It runs the same Sure image as `web` and `worker`, so there is nothing to install or download. Run these commands from the directory that holds `compose.yml`.

**Take a backup now** (do this before every upgrade):

```bash
docker compose run --rm backup create
```

**Take a backup every day** at 02:00 UTC, keeping the last 7 days of daily backups:

```bash
docker compose --profile backup up -d backup
```

**See your backups:**

```bash
docker compose run --rm backup list
```

### What a backup contains

Each backup is a folder under `backups/<version>/<date>-<manual|scheduled>/` with everything needed to bring the same version back up, on this machine or a new one:

| File | Contents |
|---|---|
| `db.dump` | The whole database: accounts, transactions, budgets, rules, users and settings |
| `storage.tar.gz` | Uploaded files: transaction attachments, account statements and documents, imports and exports, profile pictures and account logos |
| `config/.env`, `config/compose.yml` | Your configuration, including `SECRET_KEY_BASE` |
| `manifest.json` | Sure version and image, database schema version, when it was taken |
| `restore.sh` | Restores the backup into a new folder (see below) |
| `SHA256SUMS` | Checksums, verified before every restore |

`db.dump` is written with the PostgreSQL tools in the Sure image (version 18), which older tools can't read. Restore it with `sure-backup` (`restore`, `recover` or `restore.sh`), not with `pg_restore` from the `db` container.

Backups carry across PostgreSQL versions:

| Backup taken on | Restores into |
|---|---|
| PostgreSQL 16 (any Sure version) | PostgreSQL 16 and 18 |
| PostgreSQL 18 | PostgreSQL 18. Into 16 it usually works, but PostgreSQL does not guarantee moving data to an older version |

A restore loads into a scratch database first and replaces the live one only when the load succeeds, so if the database fails to load, your database is left as it was. Uploaded files are restored after the database has been replaced; if that step fails (for example, the disk is full), run the restore again once the problem is fixed.

Uploaded files are backed up from the `app-storage` volume. If you store them in S3, Cloudflare R2, Google Cloud Storage or another bucket (`ACTIVE_STORAGE_SERVICE`), they are not in the backup; use your provider's versioning or replication for those.

The version comes from the running app: every time `web` starts it records its version, and a backup is refused if the database schema no longer matches it.

> [!WARNING]
> `config/.env` contains `SECRET_KEY_BASE`, your API keys and, if you set them, your [encryption keys](#encrypting-sensitive-data). Without them, encrypted data in the database cannot be read. Keep the backup folder private, and encrypt off-site copies (for example with [rclone crypt](https://rclone.org/crypt/)).

### Settings

Set these in `.env`:

| Variable | Default | Meaning |
|---|---|---|
| `BACKUP_DIR` | `./backups` | Host folder for backups |
| `BACKUP_SCHEDULE` | `0 2 * * *` | Daily time for scheduled backups, as `minute hour * * *` in UTC |
| `BACKUP_KEEP_DAYS` | `7` | Scheduled backups older than this are deleted; backups you take with `create` are kept |

### Off-site copies

The optional `backup-offsite` service copies the backup folder to any [rclone](https://rclone.org/) remote (S3, Cloudflare R2, Backblaze B2, SFTP, Google Drive, ...) every hour, under `<BACKUP_DESTINATION>/<INSTANCE_ID>/`, and removes scheduled backups there after `BACKUP_KEEP_DAYS`. Set `BACKUP_DESTINATION` and the `RCLONE_CONFIG_*` variables in `.env` (see `.env.example`), then:

```bash
docker compose --profile backup-offsite up -d backup-offsite
```

### Roll back an upgrade

```bash
docker compose stop web worker
docker compose run --rm backup restore 0.7.4/2026-10-01_080524-manual   # or "latest"
# Set SURE_IMAGE_TAG=0.7.4 in .env
docker compose up -d
```

`restore` replaces the database and all uploaded files (`--database-only` leaves the files alone). It refuses while other clients are connected to the database, and asks you to type `restore` to confirm (pass `--yes` to skip in scripts).

### Restore into a new folder or onto a new machine

Every backup contains `restore.sh`, so all you need is the backup folder and Docker:

```bash
sh 2026-10-01_080524-manual/restore.sh
```

It verifies the backup and asks for a folder for the restored instance (new or empty; its name becomes the Compose project name). Then it:

- refuses if Docker already has containers or volumes for that project name, or if the copied compose files use storage outside the new folder (external volumes or networks, absolute host paths), so it can't overwrite another instance;
- warns if other Sure instances are running on the machine, and offers to start the restored one without its `worker` (see below);
- picks the next free port if the backup's `PORT` is taken;
- stops with a list of files to copy over if your compose files mount local files that are not part of the backup (custom certificates, for example);
- copies the configuration and the backup in, pins `web` and `worker` to the backed-up version in `compose.restore.yml`, and sets `COMPOSE_FILE` in `.env` so plain `docker compose` commands use it;
- restores the database and files, starts the app and prints its address.

For scripts, pass the answers as options: `sh restore.sh --target ~/sure-restored --port 3001 --without-worker --yes`. Add `--no-start` to only prepare the folder.

> [!WARNING]
> Don't run a restored copy with its `worker` while the original instance is still running. Both would sync the same bank connections (some providers rotate access tokens on every sync, so the copy can disconnect the original) and run scheduled jobs such as recurring transactions and emails twice. Signing in to both on `localhost` also signs you out of the other, because browsers share cookies across ports.

### Without the backup service (any version, including 0.7.5 and older)

You can also run backups with the script on its own, without the `backup` service and without editing `compose.yml`. That's the way to back up and restore Sure 0.7.5 and older, whose images don't include the script, and it suits anyone who prefers to keep the script outside the image. Download it once next to `compose.yml`:

```bash
curl --fail --location --silent --show-error --output sure-backup https://raw.githubusercontent.com/we-promise/sure/main/bin/sure-backup
```

Then, from that folder:

```bash
sh sure-backup create                   # Take a backup now
sh sure-backup list                     # List backups
sh sure-backup restore latest           # Roll back in place (stop web and worker first)
sh sure-backup recover backups/<version>/<backup>   # Restore into a new folder
```

The script finds your `web` container and runs itself once in a container from that exact image, with your uploaded-files volume, network and database settings. It reads the version from the image and checks it against the database, so no `--version` is needed. Backups go to `./backups`, or `BACKUP_DIR` from `.env`. `restore` refuses while `web` or `worker` is running.

To take a backup every day without the service, add a cron job on the host, for example `0 2 * * * cd /opt/sure && sh sure-backup scheduled`. That takes a backup and removes scheduled backups older than `BACKUP_KEEP_DAYS`.

### Upgrading from the database-only backup service (v0.7.5)

Sure v0.7.5 shipped a `backup` service that ran `bin/db-backup.sh` and uploaded database dumps with rclone. It keeps working until you change it, but it does not back up uploaded files or configuration and cannot restore. To switch:

1. Replace the `backup` service in your `compose.yml` with the `backup` and `backup-offsite` services from the current [`compose.example.yml`](https://github.com/we-promise/sure/blob/main/compose.example.yml).
2. In `.env`, remove `BACKUP_OVERWRITE`; backups are now kept per version and date. `BACKUP_SCHEDULE` must be a daily time (`minute hour * * *`). `BACKUP_DESTINATION`, `INSTANCE_ID` and the `RCLONE_CONFIG_*` variables now belong to `backup-offsite`.
3. Start them: `docker compose --profile backup --profile backup-offsite up -d backup backup-offsite`.

Off-site backups now go to `<BACKUP_DESTINATION>/<INSTANCE_ID>/<version>/<date>-<trigger>/` and include `.env`, so use an encrypted remote. Earlier `backup_*.sql.gz` files are left in place and are no longer pruned; delete them once you no longer need them. To restore one of them, stop `web` and `worker` and load it with `gunzip -c backup_<timestamp>.sql.gz | docker compose exec -T db psql -U <POSTGRES_USER> -d <POSTGRES_DB>` into an empty database.

If you download the new `bin/db-backup.sh` without updating the compose file, the backup service stops with an error that points here.

## PostgreSQL major version upgrades

`compose.example.yml` runs PostgreSQL 18. Earlier versions of it ran PostgreSQL 16, and PostgreSQL 18 cannot read a PostgreSQL 16 data directory. Nothing changes for you until you change the `db` service in your own `compose.yml`:

- **Keep running PostgreSQL 16:** leave your `db` service as it is. Updating Sure (`docker compose pull`) does not touch it, and backups keep working: the Sure image's PostgreSQL tools back up and restore older servers too.
- **Move to PostgreSQL 18:** change the `db` service as below, then run the upgrade command.

Before you change it:

- **Update Sure first, still on PostgreSQL 16.** The upgrade needs a Sure release whose image ships the PostgreSQL 18 tools: `docker compose run --rm --no-deps --entrypoint pg_dump web --version` should print 18 or newer. Set `SURE_IMAGE_TAG` to that release (or `docker compose pull` if you follow `stable`) and run `docker compose up -d` once with your PostgreSQL 16 setup, so Sure migrates the database and records its version. Coming from 0.7.5 or older this step is required; the command stops and tells you if it was skipped.
- **Check the free disk space.** The upgrade keeps the old data until you remove it, writes a backup, and restores a second copy, so it needs about 1.2 times the database's size free in the volume, plus room for the backup (about half the database plus your uploaded files) in `backups/` (or `BACKUP_DIR`). It checks this before it stops Sure.

The image, the volume mount and the `depends_on` of the `db` service change, and the `db-version-check` service is new. Copy them from [`compose.example.yml` on `main`](https://github.com/we-promise/sure/blob/main/compose.example.yml). The copy attached to a release only has them once that release ships PostgreSQL 18. The image is set once, near the top, and used by both services:

```yaml
x-db-image: &db_image postgres:18               # was postgres:16

  db:
    image: *db_image
    depends_on:                                 # new: the guard runs first
      db-version-check:
        condition: service_completed_successfully
    volumes:
      - postgres-data:/var/lib/postgresql       # was /var/lib/postgresql/data
```

`db-version-check` runs before the database, from the same image, and checks that the data in the volume belongs to that PostgreSQL version. If you start Sure at this point, it stops with a message rather than letting PostgreSQL 18 start on (or beside) the old data. Your data is untouched. Run the upgrade from the folder with your `compose.yml`:

```bash
curl --fail --location --silent --show-error --output sure-backup https://raw.githubusercontent.com/we-promise/sure/main/bin/sure-backup
sh sure-backup upgrade-postgres
```

Before stopping services or mounting the data volume, the command checks that PostgreSQL 18+ has a single data mount at `/var/lib/postgresql` and uses `PGDATA=/var/lib/postgresql/<major>/docker`. Keep the same volume name/source when changing the mount destination. Remove an old `PGDATA` override (or set it to the target version’s default); custom target layouts and overlapping PostgreSQL mounts (including service-level `tmpfs`) are refused. A trailing slash on the mount destination is accepted. The existing data being PostgreSQL 16 while the target image is PostgreSQL 18 is expected, not a configuration error.

It asks you to confirm that this PostgreSQL server is used only for Sure, then:

1. stops Sure and takes a full backup (kept under `backups/`, marked `pre-upgrade`, never pruned);
2. sets the PostgreSQL 16 data aside inside the same volume, in a `pg16-old` folder; nothing is deleted;
3. starts PostgreSQL 18, restores the backup into it and starts Sure.

If it fails or is interrupted before step 2, your data is unchanged but Sure stays stopped: fix the problem and run the command again, or set the image and mount back to PostgreSQL 16 and run `docker compose up -d`. If it fails during step 2 or 3, it prints the commands that put the old data back. Until recovery is complete, keep services stopped. Before rerunning `upgrade-postgres`, correct the target image, mount destination and `PGDATA` so the preflight passes, keeping the same volume name/source. Do not run `docker compose up` first. Only after the preflight passes can the command inspect an incomplete-upgrade marker and print its saved recovery instructions instead of upgrading. Follow those instructions before starting services; do not delete the marker or old data to bypass recovery.

If the restore succeeds but Sure itself does not start, the upgrade is complete: the database is on PostgreSQL 18 and running the command again does nothing. It prints the startup error; fix that and run `docker compose up -d`, or go back as described [below](#going-back-to-postgresql-16).

The command supports the setup from `compose.example.yml`:

- services named `db` and `web`, with the app connecting to `db` (`DB_HOST=db`);
- a `postgres` or `pgvector/pgvector` image;
- a database server used only for Sure;
- data where those images keep it: at the root of the volume, in `data/` under it, or in `<version>/docker`.

For anything else it stops before Sure is stopped and says why; use [Upgrading by hand](#upgrading-by-hand) then.

Only Sure's database is carried over. If the server holds other databases, the command refuses and changes nothing; move those yourself (for example with `pg_dumpall` while still on the old version) or give Sure its own database server. That check is a backstop, not a guarantee: it cannot see everything someone may have added to a server. `--yes` skips the confirmation for scripts, `--old-image` names the image that ran the old version if it can't be worked out (it handles `postgres` and `pgvector/pgvector` images), and `--skip-space-check` skips the disk space check when you know the upgrade fits.

If the Sure image doesn't ship the PostgreSQL 18 tools, or this release hasn't run on your database yet, the command says so before it stops anything.

Once you are happy with the result, free the space:

```bash
docker run --rm -v <volume>:/v alpine rm -rf /v/pg16-old   # the command prints the volume name; or see: docker volume ls
```

### Going back to PostgreSQL 16

While `pg16-old` is still there, you can put the old database back. Anything written since the upgrade is not in it; for that, restore a backup afterwards (see the table under [What a backup contains](#what-a-backup-contains)).

```bash
docker compose stop
docker run --rm -v <volume>:/v alpine sh -c 'rm -rf /v/18 && mv /v/pg16-old/* /v/pg16-old/.[!.]* /v/ 2>/dev/null; rmdir /v/pg16-old'
# In compose.yml set x-db-image back to postgres:16 AND the db mount back to /var/lib/postgresql/data
docker compose up -d
```

This is for the usual case, where the old data was at the root of the volume. If yours was in `data/` or `16/docker`, move `pg16-old` back to that path instead.

> [!WARNING]
> Change the image and the mount together. PostgreSQL 16 with the new mount, or PostgreSQL 18 with the old one, finds no database where it looks and starts an empty one.

### Upgrading by hand

`upgrade-postgres` is a backup and restore. To do the same by hand, or to carry other databases and roles as well, dump everything while still on the old image and mount, switch the `db` service, start with a fresh volume and load the dump:

```bash
# Still on PostgreSQL 16. The file holds your data, so only you can read it, and it only
# appears once the dump has succeeded.
(umask 077 && rm -f all-databases.sql all-databases.sql.partial && docker compose exec -T db pg_dumpall -U <POSTGRES_USER> > all-databases.sql.partial && mv all-databases.sql.partial all-databases.sql)
```

Continue only if that succeeded and `all-databases.sql` exists:

```bash
docker compose down
# Change the db image and mount in compose.yml, and move the old data aside as upgrade-postgres does, or use a new volume.
docker compose up -d db
docker compose exec -T db psql -U <POSTGRES_USER> -d postgres < all-databases.sql
docker compose up -d
```

The restore reports that your role and database already exist; that is expected. Keep the old volume until you have checked the result.

The Helm chart is not affected: there the PostgreSQL version comes from the CloudNativePG operator.

## Encrypting sensitive data

Sure encrypts sensitive fields in the database, such as bank and provider credentials, MFA secrets, email addresses and names. A self-hosted instance takes the keys from one of two places:

- Your own keys, set with the three `ACTIVE_RECORD_ENCRYPTION_*` variables. Set all three or none: the app refuses to start when only some of them are set.
- Otherwise, keys that Sure derives from `SECRET_KEY_BASE`. Changing `SECRET_KEY_BASE` then changes the keys as well.

> [!WARNING]
> Encrypted data can only be read with the keys it was encrypted with. On an instance with data, don't change the three keys or `SECRET_KEY_BASE` except as described below, and keep `config/.env` (which backups include) private.

Your own keys are recommended, because they don't depend on `SECRET_KEY_BASE`. If the boot log warns that `SECRET_KEY_BASE` is a publicly known value, the derived keys are public; see [Encryption key rotation](encryption.md).

### Generate the keys

Run this three times and keep the three values:

```bash
openssl rand -hex 32
```

Compose files from before this section existed don't pass the keys to the containers. If the `x-rails-env` block of your `compose.yml` has no `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY` line, copy the three `ACTIVE_RECORD_ENCRYPTION_*` lines from [`compose.example.yml`](../../compose.example.yml) into it. Until you do, keys in `.env` have no effect.

> [!IMPORTANT]
> If `.env` already holds the keys but your `compose.yml` didn't pass them on, they were never active. Passing them on changes the keys of your instance, so remove the three lines from `.env` before you update `compose.yml`, and add them back only as described in [Switching an existing instance to your own keys](#switching-an-existing-instance-to-your-own-keys).

### On a new instance

Add the keys to `.env` before the first `docker compose up`:

```txt
ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY="first value"
ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY="second value"
ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT="third value"
```

### Encrypting data stored without encryption

Older versions of Sure stored this data unencrypted when no keys were set. After an update, Sure still reads those rows and encrypts whatever it writes, but rows it hasn't written since stay unencrypted until you convert them. The conversion uses the keys the instance already has and doesn't change them.

Update Sure to a version that includes this guide first and let it start once, so its database migrations have run. Older versions convert only some of the tables. Then:

1. Take a backup and note the folder name it prints (for example `0.7.6/2026-10-27_111135-manual`):

   ```bash
   docker compose run --rm backup create
   ```

2. Stop the app, so nothing is written while the data is converted:

   ```bash
   docker compose stop web worker
   ```

3. Preview the conversion. The `1` makes it a dry run that changes nothing. Its report must show `"dry_run":true`, list every table with `"failed_count":0` and include a `session_ip_digests` entry:

   ```bash
   docker compose run --rm web bin/rails "security:backfill_encryption[100,1]"
   ```

   If rows fail, they hold data encrypted with keys the instance no longer has, for example after `SECRET_KEY_BASE` was changed. Don't convert: run `docker compose up -d`, and put the keys or `SECRET_KEY_BASE` that data was encrypted with back in place first.

4. Convert the data:

   ```bash
   docker compose run --rm web bin/rails "security:backfill_encryption[100,0]"
   ```

   The command must finish without an error, and the JSON report on its last line must show `"ok":true` and `"failed_count":0`. If it doesn't, run the command again; it is safe to repeat. The per-table `failed_samples` name rows that keep failing.

5. Start the app with `docker compose up -d`, sign in, and open **Settings > Bank Sync** to check that your connections load.

### Switching an existing instance to your own keys

Data an instance has already encrypted with the derived keys can't be read with new keys. The steps below first check whether the instance holds any such data. If it doesn't, for example because it was updated straight from a version that stored everything unencrypted, they convert it to your keys directly. If it does, step 4 moves it to your keys with the derived keys as previous keys.

> [!NOTE]
> Already added the keys without these steps? Data encrypted with the old keys then reads back as unreadable text, and provider syncs fail. Remove the three lines from `.env` and run `docker compose up -d`. Keep the three values and use the same ones when you switch: anything the app wrote while they were active is encrypted with them.

Update Sure to a version that includes this guide first and let it start once, so its database migrations have run. Don't combine the switch with a version update. Then:

1. Take a backup and note the folder name it prints (for example `0.7.6/2026-10-27_111135-manual`):

   ```bash
   docker compose run --rm backup create
   ```

2. Stop the app:

   ```bash
   docker compose stop web worker
   ```

3. Add the three keys to `.env` (and the three lines to `compose.yml` if they are missing; see above).

4. Preview the conversion with the new keys. The `1` makes it a dry run that changes nothing; its report must show `"dry_run":true`:

   ```bash
   docker compose run --rm web bin/rails "security:backfill_encryption[100,1]"
   ```

   Continue only if it lists every table with `"failed_count":0` and includes a `session_ip_digests` entry. Failed rows hold data encrypted with the derived keys. Then preview again with the keys derived from your `SECRET_KEY_BASE` as previous keys:

   ```bash
   read -rs ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE && export ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE   # paste the SECRET_KEY_BASE from .env
   docker compose run --rm -e ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE web bin/rails "security:backfill_encryption[100,1]"
   ```

   If every table now shows `"failed_count":0`, add the same `-e ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE` to the command in step 5, and run `unset ACTIVE_RECORD_ENCRYPTION_PREVIOUS_SECRET_KEY_BASE` after it. Pass the variable only to these commands, never put it into `.env` or `compose.yml`: while it is set, Rails writes deterministically encrypted values (emails, tokens, API keys) with the old keys. If rows still fail, remove the three lines from `.env` again and run `docker compose up -d`. The instance keeps working with the derived keys.

5. Convert the data:

   ```bash
   docker compose run --rm web bin/rails "security:backfill_encryption[100,0]"
   ```

   The command must finish without an error, and the JSON report on its last line must show `"ok":true` and `"failed_count":0`. If it doesn't, run the command again; it is safe to repeat. If rows keep failing (the per-table `failed_samples` name them), don't start the app: undo the change as described below.

6. Start the app with `docker compose up -d`, sign in, and open **Settings > Bank Sync** to check that your connections load.

To undo the switch, stop `web` and `worker`, restore the backup from step 1 by its name (not `latest`, which may be a newer scheduled backup taken with the keys), remove the three `ACTIVE_RECORD_ENCRYPTION_*` lines from `.env`, and run `docker compose up -d`:

```bash
docker compose stop web worker
docker compose run --rm backup restore 0.7.6/2026-10-27_111135-manual
```

## Troubleshooting

### ActiveRecord::DatabaseConnectionError

If you are trying to get Sure started for the **first time** and run into database connection issues, it is likely because Docker has already initialized the Postgres database with a _different_ default role (usually from a previous attempt to start the app).

If you run into this issue, you can optionally **reset the database**.

**PLEASE NOTE: this will delete any existing data that you have in your Sure database, so proceed with caution.**  For first-time users of the app just trying to get started, you're generally safe to run the commands below.

By running the commands below, you will delete your existing Sure database and "reset" it.

```
docker compose down
docker volume rm sure_postgres-data # this is the name of the volume the DB is mounted to
docker compose up
docker compose exec db psql -U sure_user -d sure_development -c "SELECT 1;" # This will verify that the issue is fixed
```

### Slow `.csv` import (processing rows taking longer than expected)

Importing comma-separated-value file(s) requires the `sure-worker` container to communicate with Redis. Check your worker logs for any unexpected errors, such as connection timeouts or Redis communication failures.

### Inspecting background jobs (`/sidekiq`)

Sure ships the Sidekiq Web dashboard at `/sidekiq`. The route only exists for a signed-in **super admin** — the first user created on your instance. Anyone else (including logged-out visitors) gets a 404, so there is nothing to configure to keep it safe. If you want a second layer of protection anyway, set both `SIDEKIQ_WEB_USERNAME` and `SIDEKIQ_WEB_PASSWORD` in your environment file to additionally require basic-auth credentials; there are no default credentials.

For day-to-day triage of stuck syncs, imports, and exports, prefer **Settings → Background jobs** — it maps queue state onto the actual records and offers safe recovery actions. The Sidekiq dashboard is a break-glass tool; two warnings when using it directly:

- Never manually retry `SimplefinConnectionUpdateJob` — it consumes a single-use setup token, and a retry permanently breaks that connection attempt.
- Deleting or retrying jobs does **not** update the corresponding Sure record (a deleted `ImportJob` leaves its import stuck in `importing`) — use Settings → Background jobs for record-level recovery.

