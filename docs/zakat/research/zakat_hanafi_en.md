# Zakat Calculation Guide — Hanafi School

Research reference for the Sure team. Covers ten topics, with examples in US dollars. This is not a personal fatwa or a final religious specification. All example prices and monetary Nisab thresholds are hypothetical. A lunar year is 354 or 355 days. Contemporary rulings must not be attributed directly to the classical imam.

## 1. Cash & Bank Accounts

| Included | Excluded |
|---|---|
| Cash, checking accounts, savings accounts, different currencies, remaining lawful funds | Funds belonging to others, entrusted funds, and prohibited interest |

- Convert currencies using the exchange rate on the valuation date; aggregate the owner's share without double-counting transfers.
- Do not add annual gross income to the account balance: salary and rental income already deposited in the bank are included in that balance.
- Check Nisab and Hawl, then calculate `zakat = eligible_cash × 0.025` after applying the rules for debt and newly acquired wealth.
- Example: cash $2,000 + bank $7,000 + savings $3,000 = $12,000; Zakat is $300 if all conditions are met. If a $12,000 balance contains $2,000 of remaining prohibited interest, the lawful base is $10,000 and Zakat is $250, subject to the conditions. Disposal of interest is separate.

**Required data:** owner_share, balance, currency, historical_balances, non_halal_remaining, transfer_id.

## 2. Nisab & Hawl

| Rule | Hanafi school |
|---|---|
| Gold Nisab | 20 mithqals, approximately 85 grams under a common standard |
| Silver Nisab | 200 dirhams, approximately 595 grams under a common standard |
| Fiat currency Nisab | An approved contemporary policy: gold value, silver value, or the lower of the two; do not infer this from the school name alone |
| Cash Hawl | Nisab is considered at the beginning and end of the Hawl. A temporary decrease during the year does not by itself interrupt the Hawl unless the wealth is entirely depleted. Essential needs and qualifying debts must be considered. |
| Rate | 2.5% per lunar year |

`nisab = approved_weight × metal_price_at_date`

Example: 85 × 100 = $8,500. If eligible wealth is $12,000, Zakat is $300, not $87.50: Nisab is not deducted from the base. Another example: with a fixed Nisab of $8,000, wealth starts at $10,000, falls to $6,000, and recovers to $10,000. The original Hawl continues if wealth was not entirely depleted and Nisab is met at the end.

Do not use the first transaction date as a confirmed Hawl start date; the history may be incomplete. Reassess from the affected date when a backdated transaction is entered, preserving previous payments and not automatically erasing obligations. If historical prices or balances are missing, use `needs_review`, not zero.

**Required data:** nisab_policy, historical_metal_price, historical_fx, hijri_due_date, hawl_start, history_complete.

## 3. Gold & Silver

Gold and silver jewelry is Zakatable even for permissible personal use. Gold and silver are combined to complete Nisab; valuation versus proportional aggregation requires further detail. Alloys in which gold predominates have special rules, so do not rely on purity alone without review.

| Type | Treatment |
|---|---|
| Bullion and gold or silver held for savings | Included subject to conditions |
| Ordinary permissible personal jewelry | Included subject to conditions |
| Jewelry held for resale | Trade goods |
| Personal diamonds | No Zakat on the stones themselves |
| Diamonds held for sale | Trade goods |

Illustrative purity-based calculation: 120 grams of 21K gold × 21/24 = 105 grams of pure gold; × $100 = $10,500; × 2.5% = $262.50 if Nisab and Hawl are satisfied. Personal jewelry is also included, using the school’s approved alloy method. Do not count gemstones as gold or treat the purity method as a definitive ruling for every alloy.

**Required data:** metal, weight, purity, purpose, valuation, acquisition_date, grouping_policy.

## 4. Properties & Vehicles

| Purpose | Zakat base | Example |
|---|---|---|
| Personal residence or use | Zero from the asset itself | $100,000 home → $0 |
| Rental | Eligible rent, not the asset value | $12,000 eligible saved rent → $300 |
| Trading and resale | Commercial value on the due date | $100,000 property → $2,500 subject to conditions |
| Operating or production equipment | No Zakat on the asset itself | Delivery vehicle → $0 |

Rent: the date ownership arises and the date rent is received may differ depending on the contract and school. The contemporary International Islamic Fiqh Academy resolution uses a Hawl from receipt; do not attribute that policy to all schools. Assume monthly ownership and receipt of $1,000, no other savings, and a Nisab of $8,000. The Hawl begins in month 8. In month 20, the entire $20,000 is included → $500. The rental property's value does not count toward Nisab.

Nisab is considered at the beginning and end of the trade Hawl. A trader waiting for a favorable price pays annually if the conditions are met. Merely selling a personal home does not automatically make it trade inventory. If an asset is purchased with trade funds that already have an active Hawl, that Hawl may continue; review acquisition and intention requirements.

**Required data:** asset_type, purpose_at_acquisition, purpose_changes, market_value, rent_received, rent_ownership_date, trader_type, sale_date.

## 5. Newly Acquired Wealth (New Income)

Salary, gifts and cash inheritance of the same kind as the existing Nisab are added to the original active Hawl. If Nisab has not yet been reached, the Hawl starts when it is reached.

| Source | Hawl rule |
|---|---|
| Salary / gift / cash inheritance | Original Hawl if an eligible active Nisab exists |
| Trade profit derived from original capital | Follows the original Hawl in the ordinary case |
| Transfer between the person's accounts | Does not itself start a new Hawl |

Example: $8,000 at the beginning of the Hawl, then $2,000 the next month and $2,000 the following month. At the end of the original Hawl: $12,000 × 2.5% = $300.

Profit example: $10,000 trade capital + $3,000 retained profit = $13,000 × 2.5% = $325 in the ordinary case. Do not count profit twice if it is already included in asset values.

Tracking a separate Hawl for each salary payment is not normally necessary; preserve the aggregate historical balance.

**Required data:** income_source, acquisition_date, remaining_amount, capital_link, spending_allocation_policy.

## 6. Debts & Loans (Liabilities & Receivables)

### A. Debts owed by the user

A qualifying debt may be deducted to the extent that it prevents Zakat under the school’s conditions. Do not automatically deduct interest or unestablished future obligations.

Example: wealth $20,000, qualifying debt $5,000, Nisab $8,000: ($20,000 − $5,000) × 2.5% = $375. If wealth is $12,000 and debt is $5,000, Zakat is zero in this example because the remaining $7,000 is below Nisab. Do not deduct an already repaid debt a second time. For long-term loans, deducting all principal, the currently due installment, or installments over a defined period represents different policies requiring approval, not arbitrary choices.

### B. Debts owed to the user

Cash loans and proceeds from trade goods are strong debts: Zakat for the eligible past years is due, with payment potentially deferred until receipt. Proceeds from the sale of personal assets are intermediate debts, and dowry is a weak debt; each has specific receipt, Nisab and Hawl rules.

Example: a collectible $10,000 loan is recovered after three complete lunar years, with no previous Zakat paid. Approximately $750 if the Zakat base is constant each year ($10,000 × 2.5% × 3). Check the effect of previous Zakat obligations, partial repayment, and Nisab. Do not generalize this example to unpaid salaries, deferred dowries, or distressed debt. Upon repayment, move the asset into the bank balance without double-counting it.

**Required data:** direction, debt_origin, principal, interest, due_amount, installments, recoverability, repayment_history, eligible_deduction, prior_zakat.

## 7. Stocks & Investments

This is a contemporary topic; selecting a school alone is insufficient. Adopt a documented policy (for example, International Islamic Fiqh Academy resolutions 28 and 121).

| Type | Calculation if conditions are met |
|---|---|
| Trading shares | Market value × 2.5%, following the school's trade rules |
| Long-term income-producing shares | Investor's share of the company's Zakatable assets × 2.5%; make an informed estimate if the share cannot be determined |
| Company with no Zakatable assets | Examine Zakat on received income under the contemporary resolution |
| ETF / fund | Depends on underlying assets, ownership, and investment purpose |
| Sukuk | Depends on the assets and rights represented |
| Interest-bearing bonds | Separate principal and prohibited interest under an approved religious policy |
| Retirement / restricted funds / crypto | Review the contract, ownership, and religious classification; no automatic result |

Example: trading shares worth $20,000 → $500; long-term shares with a verified Zakatable asset share of $6,000 → $150 if Nisab is satisfied under the grouping rules. Do not use 25% of market value as a universal estimation ratio. Apply the school-specific trade Hawl requirements. Do not add dividends already included in bank balances again, or duplicate valid Zakat paid by the company on behalf of the shareholder.

**Required data:** investment_type, intent, quantity, market_price, zakatable_share, dividends, company_zakat_paid, policy_id.

## 8. Business Zakat (Trade Goods)

Nisab is considered at the beginning and end of the trade Hawl. A trader waiting for a favorable price pays annually if the conditions are met.

| Included | Excluded |
|---|---|
| Cash, inventory for sale, raw materials incorporated into products, finished goods, eligible receivables | Production machinery, operating premises, office furniture, delivery vehicles |

Base = cash + commercial value of inventory on the due date + eligible receivables − qualifying deductible debts. Check Nisab, then multiply by 2.5%.

Example: cash $10,000 + inventory $30,000 + eligible receivables $5,000; production equipment worth $20,000 excluded; qualifying debt $5,000. Base $40,000 → **$1,000**. Assume receivables actually qualify and all trade and Nisab conditions are satisfied. 

**Required data:** inventory_market_value, business_cash, receivables, liabilities, fixed_assets, trade_intent, trader_type.

## 9. Agricultural Zakat (Crops & Fruits)

Under Abu Hanifa’s opinion, five wasqs are not required. Most crops intentionally cultivated to benefit from land are covered, including vegetables, wheat and dates, with exceptions. His two disciples require five wasqs and have additional rules on eligible crops.

| Irrigation | Rate |
|---|---|
| Without significant cost, such as rain | 10% |
| With cost, such as pumps | 5% |
| Equal combination | 7.5% in the applicable case; other combinations require further detail |

No annual Hawl is required. Liability is linked to crop maturity under the school's rules, and payment is made at harvest or when ready for distribution. Five wasqs = 300 sa' (a measure of volume, not a universal weight for every crop). Do not automatically deduct farming expenses or debts; special rules apply.

Example: 1,000 kg of eligible wheat → 100 kg with natural irrigation, 50 kg with costly irrigation, or 75 kg with equal mixed irrigation. For 100 kg of tomatoes with natural irrigation, 10 kg is due under Abu Hanifa’s opinion if other conditions are met. Agricultural land is not subject to Zakat merely because it is farmed. Remaining proceeds from crop sales are subsequently treated under cash rules without confusing harvest Zakat with wealth Zakat.

**Required data:** crop_type, harvest_quantity, unit, approved_nisab_conversion, irrigation_method, harvest_date, ownership_share.

## 10. Livestock Zakat

Grazing for most of the Hawl is required, along with the applicable rules on keeping animals for milk and breeding rather than work. Assessing the count at the two ends of the Hawl has further details; do not simply reuse cash rules. Abu Hanifa has special rules for grazing horses.

Livestock includes camels, cattle, sheep and goats. Nisab is assessed by animal category; do not combine different categories to complete Nisab. Do not use 2.5% of herd value for in-kind livestock Zakat. Animals held for trade follow trade rules, taking account of overlapping grounds of liability without duplication. The tables below represent common basic schedules, not every school-specific detail.

### Sheep and goats

| Count | Required payment |
|---|---|
| Below 40 | None |
| 40–120 | One sheep |
| 121–200 | Two sheep |
| 201–399 | Three sheep |
| 400 or more | One sheep per 100 |

### Cattle

| Count | Basic required payment |
|---|---|
| Below 30 | None |
| 30–39 | One tabi' or tabi'ah (yearling) |
| 40–59 | One musinnah (two-year-old, subject to school-specific details) |
| 60–69 | Two yearlings |
| 70–79 | One yearling and one musinnah |
| 80–89 | Two musinnahs |
| 90–99 | Three yearlings |
| 100–109 | Two yearlings and one musinnah |
| Thereafter | One yearling per 30 and one musinnah per 40 under the applicable schedule |

### Camels

| Count | Basic required payment |
|---|---|
| Below 5 | None |
| 5–9 | One sheep |
| 10–14 | Two sheep |
| 15–19 | Three sheep |
| 20–24 | Four sheep |
| 25–35 | One bint makhad |
| 36–45 | One bint labun |
| 46–60 | One hiqqah |
| 61–75 | One jadha'ah |
| 76–90 | Two bint labun |
| 91–120 | Two hiqqah |

Above 120 camels, do not automatically apply the majority schedule: the Hanafi school restarts parts of the schedule with further details. For cattle between 40 and 60, Abu Hanifa differs from his two disciples; flag the case for review before automatic calculation.

Common age definitions: bint makhad has completed one year, bint labun two years, hiqqah three, and jadha'ah four. A tabi' has completed one year and a musinnah two under common definitions, with school-specific age and sex differences. Example: 100 sheep kept for milk and breeding for a full Hawl → one sheep if conditions are met. If they are fed purchased fodder throughout the year, livestock Zakat is generally not due. If the herd changes in number, animals die, offspring are born, or ownership is shared, review Hawl and joint-herd rules before calculating.

**Required data:** livestock_type, count_history, feeding_method, grazing_duration, purpose, hawl, ownership_share, animal_age, school_schedule.

## Additional Implementation Rules

- Early Zakat: Advance payment for one year or more is permitted after acquiring Nisab, subject to conditions.
- Minors' wealth: Cash Zakat is generally not due on the wealth of minors or persons lacking legal capacity.
- Previous Zakat is not erased simply because payment is late; calculate each Hawl using its own data and subtract only valid payments linked to it.
- Intention is required; ordinary charity does not automatically count as Zakat. Paying monetary value instead of the required asset is generally permitted in the Hanafi school.
- Do not confuse Net Worth with the Zakat base. Return a monetary amount or an in-kind obligation as appropriate, with inclusion/exclusion reasons and a due date.
- Result statuses: `below_nisab`, `hawl_in_progress`, `due`, `paid`, `overdue`, `needs_review`, `estimated`.

## Research and Review References

- [Kuwaiti Fiqh Encyclopedia, Volume 23: Zakat](https://muslim-library.com/keoj/volume/23/)
- [Combining gold and silver — Kuwaiti Fiqh Encyclopedia](https://muslim-library.com/keoj/volume/23/15228/)
- [Newly acquired wealth — Kuwaiti Fiqh Encyclopedia](https://project.kholasah.com/book/الفقه-116?ctype=الموسوعات-25145&t=المال-المستفاد-56475)
- [Salary Zakat in the Maliki school](https://islamweb.net/ar/fatwa/print.php?id=246004)
- [Debt deductions — Egypt's Dar al-Ifta](https://dar-alifta.org/ar/fatwa/details/15928/مذاهب-الفقهاء-في-خصم-الدين-عند-حساب-الزكاة)
- [Al-Durar al-Saniyyah — Fiqh Encyclopedia: Nisab, trade, agriculture and livestock](https://dorar.net/feqhia/)
- [Reaching trade Nisab](https://dorar.net/feqhia/2178/)
- [Grazing livestock](https://dorar.net/feqhia/2244/)
- [International Islamic Fiqh Academy: rental properties](https://iifa-aifi.org/ar/1560.html)
- [International Islamic Fiqh Academy: Zakat on shares](https://iifa-aifi.org/1707.html)
- [International Islamic Fiqh Academy: income-producing shares](https://iifa-aifi.org/ar/2093.html)
- [International Islamic Fiqh Academy: frozen funds](https://iifa-aifi.org/ar/2171.html)

## Limitations

This guide summarizes the commonly cited or relied-upon positions where possible, rather than every narrated opinion. The original research checked major comparative references, not every branch in the school's primary texts. Specialist approval is required for fiat currency Nisab, gold alloys, loan deductions, spending allocation, rent and receivable rules, livestock ages and disputed numerical thresholds, and modern financial products. The proposed fields are not confirmed to exist in Sure. Zakat al-Fitr, minerals and buried treasure are outside the ten requested topics in this file.
