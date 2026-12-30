# Sentry

Sure can send its errors to [Sentry](https://sentry.io) so you find out when something breaks. It's optional: without a DSN, nothing is sent.

You can use Sentry's hosted service or [run Sentry yourself](https://develop.sentry.dev/self-hosted/). Self-hosting is free but heavy: Sentry asks for at least 16 GB of RAM plus 16 GB of swap.

## Before you start: what leaves your server

Sure sends Sentry more than error reports:

- **Errors** from web requests and background jobs.
- **Who was signed in.** Reports for signed-in users include their user ID, email address, display name and IP address.
- **App logs.** Some lines contain users' email addresses. For example, each API request logs the email of the user who made it.
- **Performance data** for 25% of requests and jobs, with profiles for some of those.

If you use the hosted service, this personal data goes to Sentry. Check that this fits your privacy obligations first.

## Setup

1. In Sentry, create a project for Rails and copy its DSN, under **Settings > Projects > your project > Client Keys (DSN)**.
2. Set it for both the web and worker services:

   ```bash
   SENTRY_DSN=https://your-key@your-sentry-host/1
   ```

3. Restart both services.
4. As a super admin, open the System Health page and check that Sentry shows as configured. This checks the settings only and sends no test event.

Sure only sends from the production environment.

## Controlling volume

Sure limits Redis errors itself, because an outage can raise one on nearly every request. Each process sends at most one event a minute for each kind of Redis error, so the event count in Sentry doesn't show how many requests were affected. App logs aren't limited this way.

Sentry has its own controls for everything else:

| Control | Hosted | Self-hosted |
|---|---|---|
| [Spike Protection](https://docs.sentry.io/pricing/quotas/spike-protection/) | On by default | Not available |
| [Rate limit per client key](https://docs.sentry.io/pricing/quotas/manage-event-stream-guide/) | Business and Enterprise plans | Check your version |

A rate limit applies to every error sent with that key, so a flood of one error can hide others.

The share of performance data is set in `config/initializers/sentry.rb` and has no environment variable.
