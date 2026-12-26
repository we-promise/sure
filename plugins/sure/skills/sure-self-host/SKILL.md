---
name: sure-self-host
description: >-
  Self-host the Sure personal finance app with Docker Compose: the
  compose.example.yml and .env files, SECRET_KEY_BASE and encryption keys,
  host and origin restrictions, first account and signup mode, the AI
  compose file with Pipelock, and applying config changes. Use when
  installing, upgrading or hardening a Sure instance.
---

# Self-hosting Sure

Follow [docs/hosting/docker.md](https://github.com/we-promise/sure/blob/main/docs/hosting/docker.md);
it is the source of truth, and covers upgrades, backups, HTTPS, host and
origin restrictions, and SMTP. This is the short path for a new install.

## Install

Use a new, empty directory. On an existing install keep its files and its
`SECRET_KEY_BASE`: a new key makes encrypted data unreadable.

```bash
mkdir -p ~/docker-apps/sure && cd ~/docker-apps/sure
[ -e compose.yml ] || curl --fail --location --silent --show-error --output compose.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.yml
[ -e .env ] || (umask 077 && curl --fail --location --silent --show-error --output .env https://raw.githubusercontent.com/we-promise/sure/main/.env.example)
openssl rand -hex 64
```

In `.env`, set `SECRET_KEY_BASE` to the generated value and choose a
`POSTGRES_PASSWORD`.

The example compose file publishes port 3000 on all interfaces, and the
first account becomes `super_admin`. Until you have created it, change the
`web` port to `127.0.0.1:${PORT:-3000}:3000`.

```bash
docker compose up -d
```

Open `http://localhost:3000` and create the account.

If nobody else should sign up, set **Settings > Self-Hosting > Onboarding**
to Invite-only or Closed
([step 5a](https://github.com/we-promise/sure/blob/main/docs/hosting/docker.md#step-5a-restrict-future-signups-optional)).
Then change the port back if other devices need to reach the instance.

## AI features

See [Using the AI compose file](https://github.com/we-promise/sure/blob/main/docs/hosting/docker.md#using-the-ai-compose-file),
[docs/hosting/ai.md](https://github.com/we-promise/sure/blob/main/docs/hosting/ai.md) and
[docs/hosting/pipelock.md](https://github.com/we-promise/sure/blob/main/docs/hosting/pipelock.md).
The `local-ai` profile publishes Open WebUI (port 8080) and Ollama (port
11434) without authentication: restrict both before starting it on a host
others can reach.

## Connecting your agent

Once the instance is up and the first account exists, connect an assistant
with the shared starting-point instructions in
[starting-point.md](../sure-get-started/starting-point.md)
(`sure-get-started` skill), using your instance URL. Follow the
[`sure-mcp` skill](../sure-mcp/SKILL.md#connect) to set the MCP URL for your
client.

## Applying changes

Run `docker compose up -d` after editing `compose.yml` or `.env`
(add `-f compose.ai.yml` and your active `--profile` for the AI stack).
`docker compose restart` keeps the old settings.
