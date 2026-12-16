# Verified investment snapshots

Some SimpleFIN connections provide transaction activity but do not provide a reliable investment portfolio. A self-hosted operator can publish a complete dated brokerage observation without unlinking the account or re-entering its ledger. Use this only when the brokerage, not the feed, is authoritative for holdings, cash and total market value.

## What changes

- The account's holdings, cash and total are shown **as of the observation date**. They will not track later market moves or portfolio activity until another complete observation is published.
- SimpleFIN can still fetch and process activity. It does not replace the selected positions or cash, and Sure does not rebuild the investment balance history while a verified snapshot is active.
- Older holdings and balances stay in history. A later observation represents the full portfolio: omission closes the position in the current view without deleting historical rows. Reported zero cost basis and unknown cost basis are distinct.
- The holdings history API is date-based, not a current-position endpoint. For an all-cash observation, request its date to distinguish the empty position set from earlier holdings.
- An observation states value, not complete cash flows. Periods containing a verified close do not qualify for money-weighted returns. The gains chart uses only the positions and known costs from that close until the next observation.

Performance calculations stop including this account after its latest close or an earlier account cutoff. When the selected period overlaps a gap between observations, Sure withholds portfolio returns, index, volatility and drawdown rather than treating deposits as losses. Ledger contributions still include activity through the requested end date. Account values remain visible as of the published date. Clearing the data cache retains the entire history of verified accounts.

## Deployment and recovery

Migrate before activating this feature. Drain old jobs and upgrade every web process, scheduler and worker before publishing. Older writers do not honor the snapshot date. Finish household syncs before first publication. If caches were cleared, verify the rebuild succeeded and reconcile the reconstructed history before proceeding. Pause writes and capture a restorable backup immediately before first publication.

After activation, do not run an older release against the activated database. To roll back, stop all writers, preserve the current database and source exports, and restore the pre-publication backup in isolation with its matching release. Reconcile intervening activity before switching over. If an old worker ran after publication, compare holdings, balances and cached totals against the source exports and a known-good backup; restarting or clearing the cache cannot recover overwritten data.

## Publishing

Back up the database and rehearse with an isolated restore. Work as a trusted operator and confirm the account belongs to the intended household, currency, and sole SimpleFIN link. An observation must contain real security IDs, quantities, values and posted cash in that account's currency. Include settlement cash once; do not count it as both a holding and cash. Do not infer missing basis from the amount invested. Preserve the source export separately.

From the Rails console, pass decimal strings. `cost_basis` means **cost per unit**, not the total paid for the position. Use `nil` for an unreported cost basis. Use the actual observation date, not the upload date:

```ruby
account = Account.find("<confirmed account id>")
security = Security.find("<confirmed security id>")
Account::VerifiedInvestmentSnapshot.new(account).publish!(
  date: "2026-11-25",
  total: "1000.00",
  cash: "100.00",
  positions: [
    { security_id: security.id, qty: "2", amount: "900.00", price: "450.00", cost_basis: nil }
  ]
)
```

Publication is atomic and refuses inconsistent totals, duplicate securities, future dates, revisions on the same date, or existing holding/balance observations on or after that date. Do not work around a collision by deleting history or attributing the snapshot to the feed. Investigate the conflict before publishing.

For an account already synced through today, wait for a newer brokerage close and publish it before the next sync materializes that date. There is no automatic expiry or switch back to provider valuations. Unlinking the provider does not release the snapshot. Keep the SimpleFIN link and account currency intact and retain a backup for recovery.
