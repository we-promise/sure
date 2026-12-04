# R04 — Dynamic Nisab System

This Stage 1 design uses the global Zakat for Sure plan. It supports a selected assessment currency and historical dates. The R03 converter on `origin/feat/zakat` at `20a03e65d` uses a directed, exact-date Sure exchange rate and decimal arithmetic. R04 consumes that interface for currency conversion.

## Basis and source selection

| Source | What it supports | Role in Sure |
| --- | --- | --- |
| [International Islamic Fiqh Academy, Resolution 21 (3/9), first clause](https://iifa-aifi.org/1679.html) | Paper currency falls under the monetary-zakat rules | Jurisprudential basis for assessing fiat; the choice of benchmark needs its own policy |
| [Malik, al-Muwatta, Zakat on Gold and Silver](https://islamweb.net/ar/library/content/7/593/), [al-Shafi'i, al-Umm, Zakat of Gold](https://islamweb.net/ar/library/content/31/859/) and [Ibn Qudamah, al-Mughni, Nisab of Silver](https://islamweb.net/ar/library/content/15/1508/) | Classical metal thresholds and their conditions | School research inputs. Review the [R02 matrix](rules/comparison_matrix.md) before selecting a fiat policy |
| [Palestinian Higher Fatwa Council, decision 1-235, page 2](https://www.darifta.ps/majles2014/showfile/show.php?id=481#page=2) | Published 2026 local threshold of 7,000 JOD, using 85 g of 24-karat gold and a local price average | Example of a dated authority-published amount; document applicable dates and jurisdiction before enabling |
| [LBMA daily auction prices](https://www.lbma.org.uk/prices-and-data/about-lbma-dauly-auction-prices) and [market conventions](https://www.lbma.org.uk/publications/the-code/annex-4-precious-metals-market-conventions) | Benchmark quotes, pricing units and publication timing | Candidate source for dated gold and silver market observations. Verify historical coverage, access and rights before selecting a feed |

An assessment selects one reviewed, versioned policy effective on its assessment date. A market-based policy names the metal, fine weight, source, fixing/session and date policy. An authority-published policy names the issuing body, jurisdiction, value, currency and effective interval. Decide the fiat benchmark by school with R02. A missing or unreviewed policy yields an incomplete assessment.

## Resolution

1. Resolve the requested date, currency and policy version. For a published threshold, select the record covering that date. For a metal-based threshold, select the approved observation for the date and fixing, normalize price to the approved fine-weight unit and multiply by the configured weight.
2. Convert the result to the assessment currency through R03 with the assessment date. Record the direction, rate, actual date and provenance available from Sure. Same-currency conversion uses identity. Validate positive, finite inputs and preserve decimal precision through comparisons.
3. Return the amount and currency with the assessment date, policy version, reference and source observation or publication. On a missing policy, quote, effective record or required FX rate, return an explicit reason and an unknown amount. Downstream hawl and Recalculation use that dated result.
4. Treat weekends, holidays, publication delays and corrected observations as explicit policy decisions. Until a prior-fixing rule is approved, an unavailable fixing leaves the result incomplete. Historical replay uses the recorded policy and source inputs so corrections can trigger intentional recalculation.

R08 defines storage and uniqueness for policy versions, observations and corrections. R10 agrees the public field names and decimal representation. No threshold amount or provider is selected globally by this design.

## Acceptance scenarios

| Scenario | Expected |
| --- | --- |
| Two dates, with different eligible quotations or published values | Each resolves its own threshold and retains source metadata |
| Assessment in a different currency | R03 applies the exact-date directed rate; the result reports that rate |
| Missing historical quote, FX rate or policy | Amount remains unknown with a specific missing-data reason |
| Holiday or assessment before the same-day fixing is published | Incomplete until a reviewed source/date policy supplies an eligible observation |
| Corrected observation or policy version | An earlier result remains reproducible from its recorded inputs, and affected assessments can be recalculated |
| Value exactly at the resolved threshold | The downstream comparison has enough precision to decide the boundary |

Open decisions for R04 are the approved benchmark per assessment policy, market data access, fixing and holiday rules, and reviewed effective dates for any published authority. Implementation follows architecture and shared-contract approval.