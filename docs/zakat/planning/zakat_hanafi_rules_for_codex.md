# Hanafi Zakat — executable rule specification for Codex

Status: Stage 2 proposed implementation contract; not a fatwa or approved final religious specification. Source of religious rules: `zakat_hanafi_en.md` (sections referenced below). Product constraints: `stage_1_product_user_flow_zakat.md`. Technical constraints: Partner 3 Stage 1 Research Output. Read the originals alongside this specification. Example amounts/prices are hypothetical. Do not silently choose a disputed ruling. Keep rule version and provenance in outputs and docs. Do not represent contemporary financial policies as statements of Abu Hanifa.

## 0. Policy gates and global invariants

- FIX `madhhab = hanafi`; do not implement other schools.
- REQUIRE a team-approved fiat Nisab basis (`gold`, `silver`, or `lower_of_both`); require dated prices and weight convention. 85g gold and 595g silver are common approximate standards from the research, not automatic universal constants. Without an approved policy return `needs_review`.
- REQUIRE a documented monetary aggregation method for mixed cash, gold/silver, trade assets and receivables. Do not independently check each bank account against Nisab. Do not assume the monetary grouping is applicable to agriculture/livestock.
- REQUIRE a team-approved debt policy (including long-term principal/installments, essential needs and allocation), metal/alloy policy, investment policy, and any other policy needed for a supported category. Unapproved cases must be marked `needs_review`, not implemented by guesswork. A user-entered amount is an explicitly confirmed input, not proof of a religious ruling.
- REQUIRE assessment date, reporting currency, actual beneficial ownership, individual eligibility (including legal capacity), historical coverage and source timestamps where applicable. Read only accounts authorized for the current user and relevant to their ownership. Shared visibility is not ownership.
- USE decimal money arithmetic; apply explicit rounding once at presentation/payment boundary; never float. Reject invalid dates, percentages, quantities, nonpositive rates and impossible deductions. Do not silently coerce missing to zero. Record known subtotal separately from incomplete overall assessment.
- USE unique underlying source identities and component identities so one asset, liability or payment cannot be counted twice. Never add account totals to their component holdings, annual income to remaining cash, goals to balances, or settled payments to debts.
- USE as-of balances/holdings/FX, not current values for historical dates; exclude future financial events from past/current assessments. Stale/missing prices, missing historical balances, uncertain ownership or pending sync must be visible; never assert a complete result when material inputs are unknown.
- RETURN per-item amount, currency, date, classification, inclusion/exclusion/needs-review reason code, source reference, warnings, applicable rule and policy version. Keep calculations for distinct asset groups separate.
- Distinguish `estimated` (projection), `below_nisab`, `hawl_in_progress`, `due`, `overdue`, `paid`, `needs_review`. Prefer explicit completeness/eligibility/payment states internally rather than one mutually exclusive enum hiding facts. Missing critical inputs takes precedence over a definitive due/zero result. Keep confirmed obligations and actual payments separate from live estimates.

## R01 — Cash & bank accounts [P0; source §1]

- INCLUDE cash, checking, savings and remaining lawful owned funds, including foreign currencies.
- EXCLUDE funds belonging to others, entrusted funds and remaining prohibited interest. Do not exclude historical interest already removed, nor deduct disposal twice. Obtain confirmed attributable amount as of the assessment date; do not infer from merchant/category names.
- COMPUTE eligible owned cash from balance, ownership share, and confirmed excluded amounts attributable to that share; validate bounds and review ambiguity. Convert via existing dated FX.
- INCLUDE savings allocated to goals when otherwise eligible; goals are not separate assets. A report `Exclude` or `One-time Expense` flag is not a Zakat rule.
- DO NOT sum inflows or count internal transfers as new wealth. Combine qualifying cash in the approved monetary group; apply group-level debt/Nisab/Hawl and 2.5% once.
- TEST: 2,000 + 7,000 + 3,000 = 12,000; due 300 if all group conditions met. 12,000 including 2,000 remaining prohibited interest → lawful base 10,000 → 250 if eligible. Move 4,000 between owned accounts → total unchanged.
- Data: source account ID, dated balance, currency, ownership share, excluded owned amounts, historical coverage; transfer identity only when needed to resolve duplication/history.

## R02 — Nisab & Hawl [P0; source §2]

- CALCULATE metal threshold = approved grams × dated price per gram, converted to common currency on that date. For lower-of-both require both thresholds. Do not subtract Nisab from the base.
- For the supported Hanafi monetary group, evaluate net eligible wealth using approved debt/essential-needs policy at the start and end of the lunar Hawl. Use actual applicable threshold at each date, not today's price for both dates.
- When eligible wealth first reaches Nisab, start a Hawl if there is no active Hawl and history/ownership facts are verified. A temporary dip below Nisab alone does not reset an active Hawl. Confirmed complete depletion of the relevant wealth interrupts it; do not equate a net-after-debt zero, missing balance, account closure or transfer with depletion. If evidence is ambiguous return `needs_review`.
- At the lunar anniversary, assess the end threshold and Hawl conditions. If below Nisab, no new obligation for that period under the supported rule; resolve next Hawl from supported evidence/policy, not by erasing previous obligations. If endpoint policy, debt effect or asset changes are unclear, flag review.
- Determine anniversary using a verified Hijri calendar approach (354 or 355 days), or accept a user-confirmed lunar anniversary represented as a Gregorian date. Never use 365 days, hardcode all years to 354, or infer the start from first transaction/opening balance. In P0 allow user-confirmed start/anniversary and continuity with clear provenance; if historical evidence contradicts it, flag review. Do not claim automatic full history verification.
- Before due date show a projection and Hawl-in-progress status, not payable due. At/after due date use data from that anniversary, not current wealth to rewrite previous years.
- TEST: hypothetical fixed Nisab 8,000; 10,000 → 6,000 → 10,000 over a complete lunar year, without depletion → 250 if other conditions met. 12,000 with Nisab 8,500 → 300, not 87.50. Test exact boundary, zero/depletion vs missing, insufficient history, due date, multiple years, backdated threshold changes.
- P1: automated Hawl detection/replay using complete verified daily aggregate history, dated prices/FX and dated eligibility/classification facts. No daily queries per account per day; batch reads. If history insufficient, fall back to user-confirmed facts or review. Never overwrite earlier payments or erase an assessed obligation automatically.

## R03 — Gold & silver [P1 conditional; source §3]

- INCLUDE bullion and permissible personal gold/silver jewelry (Hanafi), subject to conditions. Jewelry held for resale is trade goods; personal diamonds/gemstones excluded as stones; resale diamonds are trade goods.
- REQUIRE metal, weight/unit, purity/alloy information, purpose, ownership, valuation date, price and approved aggregation/alloy policy. Do not count stone weight as metal. Mixed metals and predominant-gold alloys require approved handling.
- ONLY under a confirmed applicable purity valuation policy: pure grams = eligible metal grams × purity; value = pure grams × dated price. Example 120g 21K × 21/24 = 105g × 100 = 10,500 → 262.50 if aggregate conditions met. This is not a universal alloy ruling.
- Include a confirmed eligible value once (existing asset link or standalone Zakat-only record, never both). Combine gold/silver as prescribed by approved grouping policy; do not calculate independent Nisab thresholds per jewelry item.
- If method or metal info missing, show `needs_review`, not zero. TEST personal jewelry inclusion, stones exclusion, resale classification and duplicate linked asset prevention.

## R04 — Property & vehicles [P0 classification; P1 resale; source §4]

- REQUIRE confirmed purpose at acquisition, any purpose changes and ownership. Never infer intent solely from account type/name or sale listing.
- Personal home/car and operating/production equipment: exclude asset value. Rental property: exclude building/vehicle value; eligible rent remaining in owned cash enters cash group once. Unreceived rent/ownership timing requires approved policy/review.
- Trading/resale assets: include as-of commercial market value only if valid trade intent/Hawl requirements confirmed; original active trade Hawl may continue when bought with eligible trade funds. Merely selling a personal home does not establish trade inventory. Ambiguous purpose changes require review.
- TEST: personal home 100,000 → no asset-value contribution; eligible retained rent 12,000 → 300 if group conditions met; qualifying resale property 100,000 → 2,500 if group conditions met. Do not add rent receipts to balance again.

## R05 — Newly acquired wealth [P0; source §5]

- Add same-kind salary/gift/cash inheritance and ordinary trade profit to existing eligible active Hawl; no separate 354/355-day timer per paycheck. If no active Hawl, start when qualifying wealth reaches Nisab with reliable evidence.
- Transfer within same beneficial ownership does not create new wealth or a new Hawl; do not reset for normal cash-to-eligible-trade changes without checking rules. Uncertain source/spending allocation needs review when material.
- TEST: 8,000 at start plus retained 2,000 and 2,000 → end 12,000 → 300 if eligible. Trade capital 10,000 plus retained profit 3,000 → 325 if eligible; do not add profit again if embedded in asset value.

## R06 — Debts & receivables [P0 qualifying deductions; P2 receivable detail; source §6]

- Separate debts owed by user and debts owed to user. Do not treat a Bill forecast/budget as an actual debt. Use matched payment/remaining principal as evidence when available; no automatic whole-loan deduction.
- Subtract only confirmed qualifying outstanding amount as of the assessment date under approved policy. Reject interest, already repaid debt, unestablished future obligations and duplicate loan/installment/bill IDs. A deduction cannot exceed the supported attributable remaining principal. If long-term policy not approved, mark review; do not assume full principal or next month or 12 months.
- Monetary group net = max(0, eligible gross − eligible deductions), subject to approved allocation. Never double-deduct between asset groups. Below threshold means zero new obligation only when inputs and conditions are complete.
- TEST: 20,000 − 5,000 with Nisab 8,000 → 375; 12,000 − 5,000 → below Nisab. Settled debt cannot be deducted twice. A 300 loan installment matched to the same bill cannot become two deductions.
- Receivables: strong debts (cash loans/trade proceeds) may generate past-year Zakat with payment deferred until collection; intermediate debts (personal asset sale) and weak debts (dowry) have separate rules. Require origin, recoverability, receipt/partial repayment dates, prior obligations and policy. Do not apply one formula to all receivables. Recovery becomes cash, not simultaneous receivable plus bank balance.
- 10,000 recovered after three completed years → illustrative ~750 only if every annual base remains 10,000 and all conditions hold; prior Zakat may alter bases. Defer automatic receivable/arrears rules until approved and tested.

## R07 — Stocks & investments [P1 conditional; source §7]

- Separate investment-account cash from holdings. Use dated quantity × market price or trusted dated valuation. Never add holdings on top of full account balance. Cost basis and unrealized profit are not the trading Zakat base.
- Require purpose (trading / long-term income / unknown), policy ID and ownership. For approved trading-share policy include full eligible market value. For approved long-term policy include verified investor share of company Zakatable assets; if unknown, require an approved informed estimation method or mark review. Never universally assume 25% of market value.
- Company-paid valid Zakat on behalf of shareholder must not be duplicated; require evidence and approved treatment. Dividends already in cash must not be added again.
- ETF/fund, sukuk, bonds, retirement/restricted funds and crypto: separate policy required; mark review by default. For bonds do not mix prohibited interest with principal. Company with no zakatable assets: review received income under adopted contemporary policy.
- TEST: account 15,000 = cash 3,000 + holdings 12,000, never 27,000; trading 20,000 → 500; verified long-term eligible share 6,000 → 150 under grouping conditions. Stale prices/unknown intent → review.
- Source policy candidates in original file: IIFA resolutions 28 and 121. Team must approve before claiming supported contemporary policy.

## R08 — Business / trade goods [P1/P2 conditional; source §8]

- Include owned business cash, trade inventory at commercial due-date value, raw materials incorporated into products, finished goods and eligible receivables. Exclude operating premises, furniture, machinery, delivery vehicles as operating assets.
- Require valid trade intention/acquisition, trader type, history and dated market value; waiting for favorable price does not itself remove annual obligation if conditions met. Apply approved monetary group and debt allocation; no duplicate cash/inventory/receivables represented elsewhere.
- TEST: 10,000 cash + 30,000 stock + 5,000 qualifying receivable − 5,000 qualifying debt = 40,000 → 1,000; equipment 20,000 excluded. Receivable policy must be approved for this full example; otherwise review that part.

## R09 — Agricultural crops & fruits [P2 separate calculator; source §9]

- Do not apply monetary 2.5% or annual Hawl. Choose explicitly Abu Hanifa's opinion (no five-wasq minimum for covered intentionally cultivated crops) or the disciples' opinion (five wasqs and crop eligibility rules). Require approved crop exceptions and policy; do not assume school name resolves it.
- Under supported approved cases: natural/no significant cost irrigation = 10%; costly irrigation = 5%; equal mixed irrigation = 7.5% where applicable. Unequal mixtures require policy/review. Five wasqs = 300 sa' volume; no universal kg conversion.
- Require crop type, harvest quantity and unit, ownership, maturity/harvest date, irrigation method. Do not automatically subtract farming expenses or debts. Assess liability at applicable maturity, payment at harvest/readiness. Agricultural land not Zakatable merely because farmed. Later retained sale proceeds follow cash rules without confusing obligations.
- Return separate in-kind obligation (quantity/unit) unless approved monetary substitution policy and valuation provided. TEST 1,000kg wheat → 100kg / 50kg / 75kg; 100kg tomatoes → 10kg under Abu Hanifa opinion when eligible. Otherwise mark review.

## R10 — Livestock [P2 separate calculator; source §10]

- Require category, count history, grazing for most of Hawl, feeding method, purpose (milk/breeding vs work/trade), ownership, schedule and age/sex requirements. No cross-category Nisab and no 2.5% of herd value for in-kind livestock. Trade animals follow approved trade rules without overlapping duplication.
- Purchased fodder throughout year generally excludes livestock obligation; special horses, shared herds, deaths/births and count changes require approved Hanafi-specific rules. Do not reuse cash Hawl rules blindly.
- Conditional common schedules from research (not complete Hanafi schedule): sheep/goats <40 none; 40–120 one sheep; 121–200 two; 201–399 three; >=400 one per 100. Cattle <30 none; 30–39 one yearling; common schedule 40–59 one musinnah but Hanafi internal differences in 40–60 MUST flag review until approved; 60–69 two yearlings, 70–79 one each, 80–89 two musinnahs, 90–99 three yearlings, 100–109 two yearlings + one musinnah; thereafter 30/40 schedule only with approved exact rules. Camels <5 none; 5–9 one sheep; 10–14 two; 15–19 three; 20–24 four; 25–35 bint makhad; 36–45 bint labun; 46–60 hiqqah; 61–75 jadha'ah; 76–90 two bint labun; 91–120 two hiqqah; >120 needs Hanafi-specific review, no majority schedule fallback.
- Age definitions in research: bint makhad completed 1 year; bint labun 2; hiqqah 3; jadha'ah 4; tabi' 1; musinnah 2, subject to approved school-specific details. Do not auto-pay cash equivalent without approved conversion policy.
- TEST qualifying 100 sheep → one sheep; cattle disputed threshold and >120 camels → review. All thresholds need boundary tests before claiming support.

## R11 — Payments, eligibility and revisions [P0 state separation; P1 recording; source additional rules]

- Cash Zakat generally not due on minors/persons lacking legal capacity under this research; do not infer from app user age or apply to crops/livestock automatically. Unknown or special eligibility → review.
- Prior obligations remain distinct from live estimates. Preserve assessment version, due date, inputs and calculation reasons. Historical correction creates a revision/review, not automatic deletion of arrears or payments.
- Only confirmed actual Zakat payments with intention and assessment allocation reduce remaining amount. Ordinary charity, savings reservation or budget is not payment. Advance payment after Nisab can be allowed under conditions; require policy and allocation. Monetary substitution for in-kind generally permitted in Hanafi but require approved method before implementing.
- remaining = max(0, confirmed assessed obligation − valid linked payment allocations); overpayment/advance amounts tracked separately if implemented, not negative due. No duplicate transaction link or allocation beyond payment amount. If transaction later edited/deleted, flag reconciliation; preserve audit history. Payment recording is optional for hackathon; if absent, do not display paid=0 as verified fact.

## R12 — Recalculation & monthly estimates [P0 refresh; P1 monthly chart]

- Create a read-only Zakat calculation on fresh synchronized source data; do not mutate existing finance records. Add/edit/delete/import (including backdated records) must update affected live estimates after Sure's existing sync. Pending sync → show stale/updating/incomplete state, refresh through verified existing pattern. Test actual paths, not only calculator mocks.
- For past assessments re-read affected dates and version/review changes; preserve payment evidence. Do not overwrite confirmed inputs, payments or classifications silently.
- Monthly chart: independent annual estimates as of each month-end using historical balances, FX, prices, ownership, intent and deductions applicable then. Missing facts → gap/review, not zero. If using fixed illustrative assumptions, label projections. Never sum monthly annual estimates as cumulative due. Separate monthly saving suggestion (annual estimate / 12) from actual obligation.

## Implementation scope rule

P0 is the first release target, not proof of support. P1/P2 are conditional increments after P0 acceptance and policy approval. Expose all researched but unsupported categories as review/unsupported with reason; do not claim all Hanafi Zakat is supported. See `zakat_hanafi_en.md` for the complete research reference URLs and limitations. Copy applicable direct links and rule-to-source mapping into final `docs/zakat` documentation; distinguish source claims, team policies and unsupported cases. No external source was independently revalidated in this conversion.
