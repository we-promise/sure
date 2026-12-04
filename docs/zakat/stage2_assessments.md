# Stage 2.7–2.9 · Assessment handoff

Based on feat/zakat at 87cd602d4. No migrations, external calls, production approvals or seeds.
The Shafii implementation is a draft. Tests verify arithmetic under configured assumptions, not religious approval.

## Entry points

Use Zakat::Calculator#call for pure calculations with trusted inputs (see calculator_test.rb).
Use Zakat::AssessmentRunner inside an authenticated Rails request with Current set.
The runner rejects impersonation. Never pass client-submitted approvals, calendar records, histories or policy versions.

    row = Zakat::AssessmentRunner.new(month_starts: verified_months,
      aggregation_policy: approved_aggregation_version).call(date: date) do |profile_id, day, currency|
      history_adapter.call(profile_id, day, currency)
    end

The two inputs and history_adapter above are server-supplied dependencies, not new fetchers.
History returns { history: observations, history_starts_at_crossing: boolean } using 2.6.
Supply complete daily totals and thresholds for this profile in one currency, including the assessment date.
No history is needed to establish a current below-threshold result. No annual arrears are reconstructed.
When past an anniversary, evaluate its date separately. No automatic payment tracking.
Never return raw evidence to clients. Authorize reads again and format decimal amounts as strings.

## Storage contract

A personal profile must exist with country, supported base currency, school and preferred policy.
Only accessible accounts are scanned. Every account needs one confirmed dated asset profile
using the explicit categories of RuleClassifier. For jewelry only, details.permissible_personal_use
must attest all required conditions. Included accounts require confirmed fractions in [0,1]
and exact-day end_balance in account currency. Gold balances are already valued fiat amounts, never grams.
Unclassified assets, including closed accounts with insufficient evidence, block a final total.
No automatic inference from Sure's generic account type. Do not sum transaction flows with balances.

Reviewers must match the deployed Rules::Shafii::VERSION and artifact_digest (SHA-256 of shafii.rb).
No status is promoted here. A single approved effective policy and one verified threshold are needed.
Periods are [effective_from, effective_to). For authority_published use published_threshold in the
profile country. For gold use price_per_gram of pure gold observed on the date with matching policy weight.
No silent substitution. Aggregating an account in a different currency needs a separately approved policy version.
Store assessment, items and audit atomically. The profile lock serializes revisions. Repeat inputs reuse the
latest row. Upstream changes should bump input_generation and trigger a fresh call. No background hooks added.

## Manual oracles (synthetic only)

| Rule | Inputs with completed anniversary unless stated | Expected |
|---|---|---|
| SH-01/02/05 | 85 × USD 100 × 3.60 | ILS 30,600 threshold, 765 due at equality, zero at 30,599 |
| SH-03/10 | 40,000 falls to 20,000 on day 4 and recovers on day 5 | restart day 5, due 0, estimate 1,000 |
| SH-04/06/08 | 40,000 cash plus 10,000 payable, personal car, house and confirmed jewelry | 40,000 × .025 = 1,000 |
| SH-07/09 | 80,000 valued investment gold, 50% owned | 40,000 × .025 = 1,000 |
| FX | USD 10,000 at 3.60 / 0.709 | USD 250 = ILS 900 = JOD 177.250 |
| Rounding | two balances of 20,000.20 | 40,000.40 × .025 = 1,000.01, half-up once |
| Missing history, unconfirmed jewelry, unknown ownership or FX | unresolved | null due, reason recorded |

Run bin/rails test test/zakat test/services/zakat in the configured development container with the Stage 1 test schema.
