# Connecting bunq

[bunq](https://www.bunq.com/) is a Dutch bank with a public API. Sure reads your bunq
accounts and payments directly — no aggregator in between, so nothing expires on a
90-day consent cycle and no third party ever sees your credentials.

This connection is **read-only**. Sure never creates a payment, a draft or a request.

## 1. Create an API key in the bunq app

1. Open the bunq app and go to **Profile → Security & Settings → Developers**.
2. Choose **API keys**, then **Add an API key**.
3. Copy the key.

Two things about that key matter for a self-hosted Sure:

- **The IP is part of the credential.** bunq binds the installation and the device
  to the IP address the first API call comes from, and it cannot add another IP later
  through the API. If your server's address changes (a dynamic home IP, a new host, a
  VPN), the connection answers `403` until you fix it. Either keep the address stable,
  or turn on **Allow All IP Addresses** for that key in the bunq app before connecting —
  that wildcard can only be set in the app, never through the API.
- **The key is a bearer credential** with the same reach as your banking login. Revoke
  it in the app if it leaks; Sure stores it encrypted and never logs it.

A sandbox key needs no real account: `POST https://public-api.sandbox.bunq.com/v1/sandbox-user-person`
returns one, and `public-api.sandbox.bunq.com/v1` is the base URL to use for it.

## 2. Add bunq to Sure

1. Go to **Settings → Providers** and find the **bunq** panel.
2. Paste the API key and save.
   - **API base URL** is optional. Leave it empty for production
     (`https://api.bunq.com/v1`); set `https://public-api.sandbox.bunq.com/v1` to try a
     sandbox key.
3. The first sync registers the connection and lists your monetary accounts. Pick the
   account to link, or create a new Sure account from it.

## 3. What gets imported

bunq keeps money in **monetary accounts**, and Sure imports all three kinds:

| bunq object | Sure |
| --- | --- |
| `MonetaryAccountBank` | a current account (`checking`) |
| `MonetaryAccountSavings` | a savings account |
| `MonetaryAccountJoint` | a shared account, imported like any other |

Each becomes one Sure account: its balance, its currency, and its IBAN (as the account
number). A joint account is listed for every owner, so do not link the same one twice.

Owned accounts with a negative balance stay negative. If the account is really a
liability, link the bunq account to a loan or credit-card *Sure* account instead, which
is where Sure expects a positive debt figure.

Each sync then reads the **payments** (booked movements) of every linked account:

- `amount` arrives signed from the account's point of view — money leaving is negative
  (a payment of `-12.50`) — and Sure stores the opposite sign, so a payment is an
  expense of `12.50`.
- The payment's id is the deduplication key, so re-reading a window never duplicates an
  entry. A payment that is later amended updates the entry in place.
- The description becomes the entry name, with the counterparty's display name as the
  fallback. Counterparty name, IBAN, `type`/`sub_type`, merchant reference and
  `balance_after_mutation` are stored under the entry's `bunq` metadata.
- A payment in a currency other than the account's keeps its own currency — the amount
  is only honest in it — and records the pair (`account_currency`, `fx_from`,
  `fx_amount`, `fx_date`) alongside.

bunq's payment feed is settled-only: there is no pending or held state to map, so
nothing is badged pending. Draft payments, scheduled payments and card authorisations
that have not settled are not imported.

### Sync windows and limits

| Behaviour | Value |
| --- | --- |
| First sync | last 90 days of payments |
| Later syncs | from 7 days before the last sync, to catch amendments |
| Page size | 200 payments (bunq's maximum) |
| Requests | spaced out; bunq allows 3 `GET`s per 3 seconds per IP and reports the exact budget in a `429` |
| Rate limit | retried once after the backoff bunq asks for, then the sync fails with the message |

## 4. How the connection authenticates

bunq has no single "log in" call. An API key is activated in three steps, and Sure runs
them once per connection:

1. **Installation** — Sure generates an RSA key pair and registers the public half.
2. **Device registration** — the API key is bound to this server (and its IP).
3. **Session** — the API key is exchanged for a session token. This is the one call
   Sure signs with the RSA private key; payments would need the same signature, and
   Sure makes none.

The installation, its token, the private key and the session token are stored encrypted
on the connection. Only the session is rebuilt on its own (when bunq answers `401`);
re-running the installation is deliberately avoided, because setup endpoints allow as
few as 10 requests per day and a discarded installation leaves a device behind on your
bunq account.

### Why an API key and not OAuth

bunq asks for OAuth from *public* projects and allows API keys when the operator of the
application is the account holder. Sure is self-hosted, so every deployment is operated
by the family whose accounts it reads. OAuth is also not shippable for a self-hosted
app: registering an OAuth client needs a fixed redirect URI that a LAN or tunnel
deployment cannot promise, and third-party account access is the PSD2 path, which
carries a permit requirement. The connection therefore works exactly like the
[Fio](fio.md) one: bring your own key, revoke it in the bank's app.

## 5. When something goes wrong

| Symptom | Cause and fix |
| --- | --- |
| `403` / connection marked *needs update* | The server's IP is not whitelisted for this key. Use a stable IP or enable **Allow All IP Addresses** in the bunq app, then sync again. |
| `429` after a retry | Too many requests for this endpoint. Wait a minute; the next sync continues where this one stopped. |
| `401` twice in a row | The session was revoked, or the API key was deleted in the app. Create a new connection with a fresh key. |
| `491` | bunq is in maintenance. Nothing is lost; sync later. |
| Account list empty | The key belongs to a user without monetary accounts, or you pointed the base URL at the sandbox with a production key (or the reverse). |
