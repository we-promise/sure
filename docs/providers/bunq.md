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
  to the IP address the first API call comes from. A different address answers `403`
  until that IP is added to the credential: bunq has an API operation for adding a
  specific IP, which needs the installation's signature, so in practice you add it in
  the bunq app. Turning on **Allow All IP Addresses** is the app-only shortcut and
  gives up the per-IP restriction, so prefer keeping the address stable or listing the
  one IP your server uses.
- **The key is a bearer credential** with the same reach as your banking login. Revoke
  it in the app if it leaks; Sure stores it encrypted and never logs it.

A sandbox key needs no real account: `POST https://public-api.sandbox.bunq.com/v1/sandbox-user-person`
returns one, and `public-api.sandbox.bunq.com/v1` is the base URL to use for it.

## 2. Add bunq to Sure

1. Go to **Settings → Providers** and find the **bunq** panel.
2. Paste the API key and save.
   - **API endpoint** defaults to **Production** (`https://api.bunq.com/v1`). Pick
     **Sandbox** (`https://public-api.sandbox.bunq.com/v1`) to try a sandbox key.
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
liability, create the *Sure* account as a loan or credit card instead of a depository
one, and link bunq to it from that account (**Account → Add account → Loan/Credit card →
connect an existing provider account**). Sure stores a liability as a positive figure, so
the reported balance is sign-flipped on the way in. The setup dialog only creates
depository accounts, so reach a liability through that existing-account path.

Each sync then reads the **payments** (booked movements) of every linked account:

- `amount` arrives signed from the account's point of view — money leaving is negative
  (a payment of `-12.50`) — and Sure stores the opposite sign, so a payment is an
  expense of `12.50`.
- The payment's id is the deduplication key, so re-reading a window never duplicates an
  entry. A payment that is later amended updates the entry in place.
- The entry name combines the two halves: `"{counterparty} - {description}"`, the form
  SimpleFIN and Plaid also emit. Neither half is a usable title alone — an invoice
  carries bookkeeping text (`Kundennummer: … Rechnungsnummer: …`), and the counterparty
  alone would collapse every invoice from one issuer. A move between your own bunq
  accounts keeps the description alone, because bunq names that counterparty after the
  account holder. When the description does not fit the 255-character name, the
  counterparty stays whole, the description is cut with an ellipsis, and the full text
  goes into the entry's notes.
- The counterparty becomes a **merchant** (`ProviderMerchant`, source `bunq`), so the
  row shows the payee beside the account and the merchant pages and filters work. A move
  between your own accounts gets none. bunq documents no website for a payment, so these
  merchants start without a logo until one is assigned or the AI merchant detection
  resolves one.
- A move between two of your own bunq accounts is linked as one **transfer**. bunq reports
  it as an ordinary payment on each side and only the counterparty IBAN says the two legs
  belong together, so they are matched on the same day with mirrored amount and currency,
  each leg's counterparty IBAN pointing at the other, and the transfer is confirmed
  straight away rather than suggested. Both legs have to be imported first, so a pair can
  be linked on a later sync; a pair you reject or remove stays unlinked, because removing a
  link the sync owns rejects the pair instead of just dropping it.
- Counterparty name, IBAN, country, `label_user` name, avatar uuid, merchant category
  code, `is_light`, `type`/`sub_type`, merchant reference and `balance_after_mutation`
  are stored under the entry's `bunq` metadata. `type` is the payment's own type
  (`BUNQ`, `EBA_SCT`, `IDEAL`, `SWIFT`, `FIS`), not the object wrapper name.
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
| `403`, sync fails with an IP error | The server's IP is not whitelisted for this key. The connection changes to `requires_update` and stays there until a sync succeeds. Use a stable IP, add the server's address in the bunq app, or enable **Allow All IP Addresses**, then sync again. |
| `429` after a retry | Too many requests for this endpoint. Wait a minute; the next sync continues where this one stopped. |
| `401` twice in a row, connection marked *needs update* | The session was revoked, or the API key was deleted in the app. Only an authentication failure sets that status. Create a new connection with a fresh key. |
| `491` | bunq is in maintenance. Nothing is lost; sync later. |
| Account list empty | The key belongs to a user without monetary accounts, or the endpoint (Production / Sandbox) does not match the key. |

## Verifying with your own key

Sandbox steps are above; this is the production check.

1. In the bunq app, create the API key (**Profile → Security & Settings → Developers →
   API keys**). Leave **API endpoint** on **Production** in Sure so the client uses
   `https://api.bunq.com/v1`.
2. Save the connection and let the first sync run. In the debug log
   (**Settings → Debug**) the handshake appears as `installation` → `device-server` →
   `session-server`; a failure there names the endpoint in `metadata.endpoint`.
3. Create or link an account from the wizard. Verify the reported balance matches the
   bunq app to the cent, and that the IBAN shown matches the account's.
4. Open the account and check that a payment's name reads `"{counterparty} -
   {description}"`, that the row shows the counterparty as its merchant, and that
   foreign-currency payments carry the `fx_*` pair in the entry's metadata.
5. Press sync a second time: the entry count must not change. bunq's payment id is the
   deduplication key, so a re-read updates entries in place.
6. Revoke the key in the bunq app and sync once. The connection should switch to
   *needs update* and stop retrying with the dead key.

## Sources

Every non-obvious behaviour above comes from bunq's documentation:

- API keys, and "only you have access to your application" — <https://doc.bunq.com/basics/authentication/api-keys>
- OAuth as the public-project path, and the PSD2 permit warning — <https://doc.bunq.com/basics/authentication/oauth> and <https://doc.bunq.com/basics/moving-to-production>
- Installation → device registration → session (the three-step handshake) — <https://doc.bunq.com/tutorials/your-first-payment/creating-the-api-context>
- Signing is required for payments and for starting a session; `466` when missing — <https://doc.bunq.com/basics/signing>
- IP binding at installation, the wildcard only in the app — <https://doc.bunq.com/basics/whitelisting-and-updating-ip-addresses> and <https://doc.bunq.com/tutorials/your-first-payment/creating-the-api-context/device-registration>
- Pagination (`count` max 200, `older_id`/`newer_id`) — <https://doc.bunq.com/basics/pagination>
- Rate limits (3 `GET`s per 3 seconds per IP, exact budget in the `429`) — <https://doc.bunq.com/basics/rate-limits> and <https://doc.bunq.com/basics/errors>
- Payment objects and their signed amounts — <https://doc.bunq.com/basics/bunq-api-objects/payment>
- The `Payment` object's own fields, including `counterparty_alias` with its display name,
  country, `label_user`, avatar, `is_light` and `merchant_category_code` —
  <https://doc.bunq.com/payment/payment>
- Monetary account types — <https://doc.bunq.com/basics/bunq-api-objects/monetary-account>
- Sandbox user endpoint and settled-only feed — <https://doc.bunq.com/basics/environments>
- Sandbox money via a request to Sugar Daddy — <https://doc.bunq.com/tutorials/your-first-payment/setting-up-a-sandbox-user/getting-sandbox-money-on-the-user-account>
