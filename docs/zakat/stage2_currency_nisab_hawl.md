# Stage 2.4–2.6 handoff

Base: team feat/zakat at 9019dd7. The services below are callable from Rails and covered by standalone Ruby tests. The application assessment entry point and writes to Zakat tables belong to tasks 2.7 and 2.9.

| Task | Entry point | Integration contract |
| --- | --- | --- |
| 2.4 FX | `Zakat::CurrencyConverter#convert` | The default reads the exact directed pair and date from Sure's ExchangeRate table. Use `result.evidence` to snapshot the decimal rate string, date, pair and source for a later assessment write. Sure's stored table doesn't identify the original provider for each row. Use only an independently sourced quote to name a provider. |
| 2.5 Nisab | `Zakat::NisabCalculator#calculate` | Inject the selected rules and a sourced quote for pure gold per gram on the same date. Multiply the configured gold weight by the quote and convert to the assessment currency. The returned gold and FX evidence can be persisted by 2.9. |
| 2.6 Hawl | `Zakat::HawlCalculator#calculate` | Supply contiguous, verified daily totals and dated nisab values in the same currency, ending on the assessment date. Supply the verified country month starts through `OfficialHijriCalendar`. |

## Policy inputs

- The three display precisions are ILS 2, JOD 3 and USD 2. The converter keeps intermediate decimals exact. The caller explicitly selects the final rounding mode.
- Cross-currency aggregation requires the trusted caller to supply the version of an approved aggregation policy. A display conversion or gold valuation does not grant approval to aggregate holdings. Never pass a policy value received directly from user input.
- The first day above or at nisab starts a Hawl only if a preceding below-nisab day is present or the caller explicitly attests that the history starts at the verified crossing. The approved Shafi'i reset flag controls whether this continuity implementation can be used. A later shortfall resets the tracked start.
- Each day in the active Hawl after its start requires acquisition classification. Set `acquisition: :none` only when the source history establishes that no separate new acquisition requires review. Unknown or identified acquisitions after the start require review pending a separate-lot policy. Daily observations are the MVP evidence resolution.
- The official calendar requires verified, country-specific records for the start and anniversary months and their following month boundaries. Missing records or an unresolved day-30 anniversary cannot confirm completion. The service accepts trusted records only. It does not retrieve announcements or persist them.
- The source reference of a quote or calendar record is supplied by the corresponding adapter. The unit-test source `TEST_ONLY` is synthetic. It must not be seeded as official data.

## Manual verification

The fixtures use USD 100 per gram and FX of ILS 3.60 or JOD 0.709 per USD. The 85 g threshold is USD 8,500, ILS 30,600 or JOD 6,026.500. The Hawl fixture sets its official anniversary 355 days after the synthetic crossing and verifies tracking on the preceding day, completion on the anniversary, and a one-day reset after a shortfall.

Run from the repository root:

```sh
ruby -Itest -e 'ARGV.each { |file| require_relative file }' test/zakat/currency_converter_test.rb test/zakat/foundation_services_test.rb test/services/zakat/stage2_rules_test.rb test/services/zakat/stage2_currency_nisab_hawl_test.rb
```
