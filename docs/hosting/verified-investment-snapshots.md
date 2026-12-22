# Verified investment snapshots

Some SimpleFIN connections provide transaction activity but do not provide a reliable investment portfolio. A self-hosted operator can publish a complete dated brokerage observation without unlinking the account or re-entering its ledger. Use this only when the brokerage, not the feed, is authoritative for holdings, cash and total market value.

## What changes

- The account's holdings, cash and total are shown **as of the observation date**. They will not track later market moves or portfolio activity until another complete observation is published.
- SimpleFIN can still fetch and process activity. It does not replace the selected positions or cash, and Sure does not rebuild the investment balance history while a verified snapshot is active.
- Older holdings and balances stay in history. A later observation represents the full portfolio: omission closes the position in the current view without deleting historical rows. Reported zero cost basis and unknown cost basis are distinct.
- The holdings history API is date-based, not a current-position endpoint. For an all-cash observation, request its date to distinguish the empty position set from earlier holdings.
- A close is not a trade or a complete history of cash flows. Do not rely on performance estimates between sparse observations. Clearing the data cache retains the history of verified accounts.

## Deployment and recovery

The migration records two facts that holdings alone cannot provide:

- `accounts.verified_investment_snapshot_date` identifies the current close and tells sync and cache rebuilds to preserve it. A null date keeps the default behavior.
- `balances.verified_investment_snapshot` marks each imported close in history. An all-cash close has no holding rows, and the account date moves forward on the next import. Without the historical marker, Gains could carry an earlier position or cost basis across that close. Existing balances default to false.

For rejected imports, a super-admin can filter `/settings/debug` by `simplefin` and `HoldingsController`. The entry identifies the account, link when available, action and error class without copying statement contents or exception messages.

Migrate before activating this feature. Drain old jobs and upgrade every web process, scheduler and worker before publishing. Older writers do not honor the snapshot date. Finish household syncs before first publication. If caches were cleared, verify the rebuild succeeded and reconcile the reconstructed history before proceeding. Pause writes and capture a restorable backup immediately before first publication.

After activation, do not run an older release against the activated database. To roll back, stop all writers, preserve the current database and source exports, and restore the pre-publication backup in isolation with its matching release. Reconcile intervening activity before switching over. If an old worker ran after publication, compare holdings, balances and cached totals against the source exports and a known-good backup; restarting or clearing the cache cannot recover overwritten data.

## Publishing

As an administrator with write access, open **Holdings → Import a brokerage close** on an investment linked only to SimpleFIN. Enter the statement date, total and posted cash (not available credit or buying power). Include settlement cash once. For example, with a total of 1,000 and cash of 100, upload:

```csv
ticker,mic,qty,price,amount,cost_basis
EXMP,XNAS,2,450.00,900.00,375.00
```

Use one row per existing security. Match the ticker and operating exchange MIC in Sure, leaving MIC blank only for a security without one. Use decimal points without thousands separators. Prices, values and per-unit basis accept up to four decimal places; leave unknown basis blank. A header alone means all cash. The limit is 5,000 positions and 1 MiB. Keep the source export separately.

Publication is atomic and refuses inconsistent totals, duplicate securities, future dates, revisions on the same date, or existing holding/balance observations on or after that date. Do not work around a collision by deleting history or attributing the snapshot to the feed. Investigate the conflict before publishing.

For an account already synced through today, wait for a newer brokerage close and publish it before the next sync materializes that date. There is no automatic expiry or switch back to provider valuations. Unlinking the provider does not release the snapshot. Keep the SimpleFIN link and account currency intact and retain a backup for recovery.
