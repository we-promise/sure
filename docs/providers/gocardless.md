# GoCardless Bank Account Data

GoCardless imports bank balances and transactions using existing Bank Account Data
credentials. Availability depends on the institution and country returned by the API.
The provider has been exercised against NatWest in the UK; other institutions need
verification. This is an alpha integration.

The main use case is migration from Actual Budget: users who already sync banks
through GoCardless can reuse their existing Bank Account Data credentials in Sure.
This preserves a route to bank sync for grandfathered credential holders. It does
not import the Actual Budget ledger, categories or account-linking state.

## Configure and connect

1. In Settings > Bank Sync, select GoCardless under Available and enter your Bank
   Account Data Secret ID and Secret Key. Configured connections appear under Your
   connections. A GoCardless merchant account is a separate product.
2. Add a bank account, select GoCardless, choose a country and institution, and
   authorise read-only access on the bank's consent page.
3. Return to Sure, wait for the background import, then select account types in
   the account setup dialog. Existing Sure accounts can also be linked.

Only family administrators can configure credentials, start consent or link accounts.
Credentials follow Sure's optional Active Record encryption configuration. Without
configured encryption, the database stores credentials in plaintext.

This integration needs existing Bank Account Data access. Do not assume a new account
can obtain API credentials; check availability with GoCardless before deployment.

![GoCardless bank picker with synthetic test institutions](images/gocardless-bank-picker.png)

## Sync behavior

- Access tokens are cached by a digest of both credentials. A 401 triggers one token
  refresh and retry; repeated 401s and 403s mark a connection as requiring an update.
- Account endpoint quotas are small. A 429 leaves existing accounts intact and the
  next sync can retry. An account fetch failure never treats that account as removed
  from the requisition.
- Transaction amounts are negated to match Sure's outflow-positive convention.
  ISO 20022 card/loan balances are normalised once to positive debt; overpaid cards
  remain negative liabilities.
- Default history is 90 days. A configured sync start date overrides this. Subsequent
  imports overlap the previous sync by seven days and deduplicate stable bank IDs.
- Booked and pending transactions carry metadata under `extra["gocardless"]`.

## Renewing consent

Bank consent lasts for the access window the bank allows, often 90 days. Sure records
the expiry and shows a **Reconnect** button on the connection from 14 days before it,
or as soon as the requisition expires or sync reports an authentication failure.
Reconnecting creates a fresh agreement for the same bank and, once the bank confirms,
swaps it in and revokes the old requisition. Accounts stay linked: if the bank issues
new account IDs, existing records are matched by IBAN rather than recreated.

## Current limitations

- Pending-to-booked reconciliation needs verification for banks that omit stable
  transaction IDs. Surrogate IDs can leave a pending copy alongside a booked entry.
- Country selection currently lists 15 countries rather than discovering all supported
  countries dynamically.
- Deleting a connection revokes its requisition. Consents abandoned before the bank
  redirect are not swept and lapse on their own at GoCardless.
- Accounts without an IBAN (some cards) cannot be matched if a bank reissues their
  IDs on reconnect; they reappear as new accounts to set up.

## Database changes

Additive migrations create `gocardless_items` and `gocardless_accounts`, with UUID
keys, family ownership and foreign keys, and add `gocardless_items.consent_expires_at`. Existing providers and account data are retained.
Rolling back drops these provider tables. Unlink or export affected accounts before
removing an integration in use.

## Provider-kit integration

The adapter declares its connection, settings panel, and metadata through
`declares_connection`. Account selection and setup use `ProviderItemsController`
and `GocardlessItem::AccountFlow`; sync orchestration and unlinking use the shared
`ProviderItem` kit. Bank consent, reconnect, IBAN remapping, and the GoCardless API
client remain provider-specific.

For installations already running this PR, the additional migration renames
`gocardless_accounts.gocardless_account_id` to `account_id` without recreating
records. The old Ruby accessor remains an alias; provider links and transaction
identities are unchanged. Back up before upgrading, as with any database migration.

The account picker reads snapshots already fetched by sync, avoiding extra bank
quota consumption. With several banks, choose a connection before linking an
existing account. Setup preserves known cash/card types and rejects incompatible
types. A partial import processes successful snapshots, then fails the sync so its
last-successful-sync cursor does not advance.
