# Enable Banking shared-IBAN rollout

An older worker can assign a sibling product's session address to a linked
account if both products share the primary hash. Use a coordinated upgrade.

1. Pause scheduled syncs and authorization callbacks. Drain active jobs and
   stop all old workers and web processes before allowing new writes.
2. Take a consistent backup. Start web and worker processes on the same
   revision and verify their versions before resuming callbacks and syncs.
3. If someone pointed a collapsed account at a sibling product by editing its
   `account_id`, also replace its `identification_hashes` before resuming syncs.
   Copy the hashes of the `accounts_data` entry whose `uid` equals that
   `account_id` from the latest session response. The stored hashes decide the
   match, so stale ones move the account back to the previous product.
4. For shared IBANs, verify the product links and the first imported entries
   before resuming unattended imports.

After a split, keep syncs and callbacks paused during rollback. Do not let
old code write to the split records. Prefer a forward fix. If mixed versions
ran, review affected entries before resuming. Refreshing session addresses
does not repair transactions assigned to the wrong account.

## Identifier changes

The [API reference](https://enablebanking.com/docs/api/reference/) describes
alternative hashes as fuzzy matching hints. A different set of alternatives
can represent either a changed identifier or another product. A new setup
candidate should be reviewed before linking. Never merge histories solely
because the primary hash is unchanged.
