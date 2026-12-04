# Shafi'i rules — draft v0.1.0
Scope: ILS, JOD, USD; classification and rule configuration only. Not a fatwa or a complete assessment engine.

| ID | Rule | Implementation |
|---|---|---|
| SH-01 | Lunar-year rate 2.5% | rate |
| SH-02 | Gold benchmark 85 g pure gold | configurable policy assumption; not a universal Shafi'i currency rule |
| SH-03 | Complete lunar year | calendar flag only; calculation pending |
| SH-04 | Payable debt does not reduce zakatable wealth under the adopted Shafi'i position | debt_deductible? |
| SH-05 | Cash and bank savings potentially zakatable | classification only |
| SH-06 | Personal-use house/car exempt | explicit categories only |
| SH-07 | Investment gold potentially zakatable | classification only |
| SH-08 | Permissible customary personal jewelry exempt | requires explicit confirmation of permissibility and customary use; otherwise review |
| SH-09 | Assess beneficial ownership share | pending |
| SH-10 | Falling below nisab interrupts cash hawl under adopted policy | flag only; historical calculation pending |

## References to verify before production
- Al-Nawawi, Al-Majmu' Sharh al-Muhadhdhab, Kitab al-Zakah: chapters on gold/silver, jewelry, debt and hawl.
- International Islamic Fiqh Academy, Resolution 21 (9/3), paper currencies: contemporary treatment of currency as money.
These are reference leads, not independently verified citations in this package. Obtain qualified review of the gold benchmark, cross-currency aggregation, jewelry conditions, and newly acquired wealth before release.

Stocks, crypto, receivables and ambiguous assets require review. No automatic exemption. Currency conversion, historical nisab, hawl, ownership and final calculation are not implemented in this package. Sure model mapping must be verified against the actual checkout.
