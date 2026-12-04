# R05 and R10 classification handoff

The [comparison matrix](rules/comparison_matrix.md) records supported cases and open jurisprudential requirements. The Ruby interface below is the standalone classifier proposal. The [shared specification](spec.md#6-shared-data-contract) supplies the four output groups. Confirm snapshot mapping and serialization before connecting this interface to the shared pipeline.

```ruby
Zakat::AssetClassifier.new(assets: assets, currency: "EUR", madhhab: "maliki").call
```

The backend prepares the authorized snapshot for one person and one date. Use the same date for balances, ownership and FX valuation. Sure account shares encode access and optional financial visibility. The backend must separately establish economic ownership.

| Snapshot input | Meaning |
| --- | --- |
| `currency:` | Assessment currency, supplied by the caller |
| `madhhab:` | `hanafi`, `shafii`, `maliki` or `hanbali`. A missing or unsupported selection leaves the rows unresolved |
| `id`, `kind`, `subtype`, `purpose` | Stable asset ID, normalized kind, confirmed product subtype, and acquisition purpose where relevant. Map ordinary available fiat to `cash` and confirmed ordinary current accounts to `depository` with `subtype: "checking"`. Encode restricted or differently held money separately |
| `balance`, `currency` | Total dated balance in the asset's currency. An omitted currency means the balance is already in the assessment currency |
| `converted_balance` | Total balance converted by the FX component into the assessment currency, before ownership attribution |
| `ownership_fraction` | Backend-confirmed economic fraction from 0 through 1 inclusive. Send 1 for wholly owned cash |
| `attributed_balance` | Dated amount already attributed to the person **in the assessment currency**. If supplied, it takes precedence over the total and fraction. An invalid supplied amount leaves the row unresolved |

Use decimal strings or Ruby decimals for amounts and fractions. A known zero is valid. An unknown amount is `nil`. Every group entry has `id`, `amount` and `reason`. Included amounts are Ruby `BigDecimal` values in the assessment currency. Unresolved rows carry `nil` and may add a diagnostic to `missing_data`. The `excluded` group is reserved for verified exclusions. Agree on decimal serialization and whether diagnostics need structured identifiers before wiring the frontend.

The engine owns nisab, pooled assessment, any debt adjustment and zakat due. The hawl component owns historical continuity and acquired wealth. For a joint account, pass any pool-level information those components need separately.

## Test examples

A joint current account with a total balance of USD 200 and a dated conversion of EUR 180. The backend confirms a one-quarter share.

```ruby
asset = { id: "joint", kind: "depository", subtype: "checking",
  currency: "USD", balance: "200", converted_balance: "180", ownership_fraction: "0.25" }

Zakat::AssetClassifier.new(assets: [ asset ], currency: "EUR", madhhab: "maliki").call
# => { included: [{ id: "joint", amount: BigDecimal("45"), reason: "Confirmed owned monetary balance" }],
#      excluded: [], unresolved: [], missing_data: [] }
```

If the user can view the same account but the backend has neither a confirmed share nor an attributed amount:

```ruby
Zakat::AssetClassifier.new(
  assets: [ asset.except(:ownership_fraction) ], currency: "EUR", madhhab: "maliki"
).call
# => { included: [], excluded: [],
#      unresolved: [{ id: "joint", amount: nil, reason: "Financial ownership share is unconfirmed" }],
#      missing_data: ["Provide an ownership fraction or attributed balance for asset joint"] }
```


## R05 P0 classification requirements

This scope follows the new global plan. Use the verified cases in the matrix for each selected school. The remote `AccountClassifier` is an empty skeleton at `20a03e65d`. Integrate the existing local `AssetClassifier` once the team chooses the public class and agrees on R10. The authorized snapshot builder maps R06 ownership, R03 conversion and account evidence. The calculation engine and hawl use the classified amounts alongside the dated threshold resolved by R04.

| Case | Acceptance criterion |
| --- | --- |
| Ordinary fiat and confirmed ordinary current accounts | A supported madhhab and confirmed dated ownership produce the monetary amount in the selected currency |
| Shared cash with confirmed fraction or attributed balance | Include only the owner's amount and apply attribution once |
| Unknown ownership, required conversion or balance | Return `unresolved` and the missing input; preserve explicit zero |
| Unverified product, acquisition purpose or school rule | Return `unresolved` with a reason; use the comparison matrix for the evidence still needed |
| Output integrity | Every authorized snapshot row appears in exactly one group with a stable ID and reason; unresolved amounts remain unknown |

R05 leaves savings and restricted products, property, jewelry, gold, shares and liabilities for rule-specific review. R02 records the evidence and open questions. R10 decides serialization, diagnostics and class naming before wiring production callers.
