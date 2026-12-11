# Fidelity dividends delivered by SimpleFIN

Sure stores negative transaction amounts as inflows. The ordinary SimpleFIN conversion negates the raw amount. This correction is intentionally limited to an anchored `DIVIDEND RECEIVED` description identifying a Fidelity dividend: it stores `-raw.abs`, independent of the raw sign. Payee and memo never select a direction.

## Public evidence and its limits

- [mrvruj's report](https://github.com/we-promise/sure/pull/3302#issuecomment-7228622881) identifies brokerage/IRA protocol-v2 organizations with `name: "Fidelity Investments"`, `url: "https://www.fidelity.com"` and no `domain`. The contributor reports positive raw signs for `DIVIDEND RECEIVED <fund> (CASH)`. Those positive amounts already become inflows with Sure's normal negation; the report's statement that blind negation makes them expenses does not follow Sure's stored-sign convention. This change preserves that working direction.
- [jjmata's counterexample](https://github.com/we-promise/sure/pull/3302#issuecomment-7212190190) describes a negative raw dividend on a TAX-FREE fund; [dgilperez's counterexamples](https://github.com/we-promise/sure/pull/3302#issuecomment-7226979520) extend this to TAX-EXEMPT and STRATEGIC REAL RETURN funds. They motivate allowing security-name terminology without a fund-name catalogue.
- These are attributable public contributor/reviewer reports, **not independently verified raw fixtures**. Tests use artificial IDs, amounts and rows. No private payload is reproduced. A maintainer requiring independently verified redacted raw account/amount/description fixtures still has an unmet evidence requirement; synthetic tests do not close it.

The proposed upstream change retains **one** direction rule. Direct debits/deposits, EFTs, checks, wires, cash advances, fees, rebates, interest, cash-in-lieu and bare `DIVIDEND PAYMENT` are not normalized by this contribution: their per-rule raw-sign evidence is not established here. In particular, the reported positive EFT-received rows already convert to inflows and do not justify another sign override.

## Boundaries

- Accept only trimmed, case-insensitive `fidelity.com` and `www.fidelity.com` domains. An absent, null or blank domain permits an exact trimmed `Fidelity Investments` name fallback, including the reported v2 shape. A malformed or unsupported explicit domain cannot gain admission through the name. No URL inference, wildcard subdomains or NetBenefits aliases.
- TAX-FREE, TAX-EXEMPT, TOTAL RETURN and STRATEGIC REAL RETURN security names are not withholding or returned-dividend actions. Tax/withholding/withheld, reversal, refund, return-of-capital and terminal returned-dividend qualifiers retain upstream signs. This is not a promise to disambiguate arbitrary fund names and transaction prose.
- Core purchases/redemptions, trades, reinvestments and IRA contributions remain unchanged. Skipping internal movements needs its own holdings/cash accounting contract and is not bundled here.
- After posted-date, pending and transaction-date precedence, an equal-ranked version from the later request wins. Each stored transaction records when the request that served it was made, so a delayed response cannot undo a newer correction, and a request for one date range or for balances only does not affect other rows. The existing ID-rotation and locked remerge paths remain in place.
- SimpleFIN replaces its complete owned metadata namespace, clearing stale optional FX fields and applied-rule markers on ordinary imports while preserving unrelated namespaces and top-level exchange rates. This is a deliberate metadata change on all SimpleFIN accounts, not a blanket non-Fidelity no-change claim.
- Protected financial attributes remain protected. The opt-in `amount_extra_keys` contract keeps the stored applied-rule marker, explicit null, or absence with a protected amount/currency. Import-locked and excluded entries keep the existing skip behavior. User-modified and attribute-locked names retain the opted-in payee/description/memo sources, including non-Fidelity rows. Other providers do not opt into amount-provenance preservation by default.

This change introduces no dependency, configuration or database migration. That statement applies only to this PR delta, not to upgrades between Sure releases.
