# Demo case — Internal transfer versus new money

Use the same 1,000 ILS deposit in both examples. A confirmed same-day
transfer between two eligible cash accounts in the assessment, with
matching amounts and the same confirmed ownership share, leaves the
member's total unchanged before fees. The assessment uses the stored
end-of-day balances, including any reflected fees. Keep the existing Hawl
start if the rest of the daily history supports it.

A separately verified new acquisition during the Hawl requires review.
A deposit without verified acquisition evidence is unknown. A pending
or unmatched transfer, a counterparty outside the authorized eligible
scope, and transfers posted on different dates or in different currencies
require review in this MVP. The runner does not infer a separate asset
lot or infer external income from an unpaired deposit.

The runner annotates the existing trusted daily history input using Sure
transactions. Daily balance/Nisab history and official Hijri calendar
records still come from their trusted callers. This change does not
generate historical balances or import calendar records.

Run standalone from the repository root:

```sh
ruby test/services/zakat/hawl_transfer_review_test.rb
```
