# Zakat in Sure

Enable **Settings → Preferences → Preview features**, then open **Reports → Zakat**. Choose Arabic or English in the existing language selector. The report belongs to the signed-in person. A family member may see an account while owning only part of it.

## What the report calculates

Choose an assessment date, each account's purpose, and your ownership share. Select **Analyze savings** to review which cash completed its Hawl, which is still pending, and which needs evidence. Confirm the analysis before saving. Enter fine-metal weights and the portion of trade property that has yet to complete its Hawl.

For today's assessment, the form automatically shows indicative wholesale dealer buying prices for 24k gold and fine silver. [Standard Bullion](https://standardbullion.com/market-data) publishes bids in USD per troy ounce. Sure divides each bid by 31.1034768 and displays the price per gram in the family currency. When conversion is needed, Sure uses a recent stored USD rate or [Frankfurter](https://frankfurter.dev/), up to five calendar days back. Open **Quote details** in the saved report to see the quote time and any currency conversion details. The calculation and saved report retain the precision of the submitted quote.

Local dealer prices can differ from the wholesale benchmark. Use the manual fields for a local quote, an earlier assessment date, or when a live quote or currency rate is unavailable. Record the dated dealer buying price and its source. Live metal quotes older than 24 hours are unavailable through the automatic lookup.

| Section | Treatment and source |
| --- | --- |
| Cash, bank savings and separately received income | Cash and qualifying gold count towards the equivalent of 85 g of fine gold. Apply 2.5% to the portion whose lunar year has completed. Independent new salary savings have their own hawl. [Gold and cash](https://aliftaa.jo/fatwa/4327/), [salary](https://aliftaa.jo/fatwa/3092/). |
| Gold | Enter fine grams. For example 24 g at 18k contains 18 g fine gold. Omit customary, permitted personal adornment. Refer unusual or disputed jewellery for an individual ruling. [Jewellery](https://aliftaa.jo/fatwa/2280/). |
| Silver | A separate test uses 600 g of fine silver, as specified by the Department. The silver price converts 2.5% of the mature portion to the report currency. [Department guide, p. 49](https://www.aliftaa.jo/photos/3fee077a-9e60-4e3c-8db9-c4e83032b564.pdf#page=49). |
| Personal home and rental building | The principal contributes zero. Include collected rent remaining in cash after its hawl. Enter it in the bank balance once. A dedicated rent account can show the amount under its own heading. [Rental property](https://aliftaa.jo/fatwa/1217/). |
| Property purchased for resale | Confirm the market sale value on that date matches the valuation in Sure. Use the hawl of the trading capital. A later change of intent, inherited property and development projects require an individual review. [Trade property](https://aliftaa.jo/fatwa/2975/). |
| Borrowing | Outstanding debts are not deducted under the selected Shafi‘i position. [Debts](https://aliftaa.jo/fatwa/255/). |

## How cash Hawl is reconstructed

- Sure replays posted cash from the starting balance through the assessment date. Incoming wages, gifts and rent use the posting date as the acquisition date unless the reviewer supplies an earlier evidenced date. Pending entries, future entries, excluded duplicates and split parents are filtered out. On the same date, ordinary cash receipts are applied before spends, the ledger keeps a deterministic order within each group, and valuations are reconciled at close. The analysis tracks daily closing balances. Records with date-only postings cannot establish intraday dips or the sequence of unrecorded events.
- An opening balance may contain several acquisition dates. Enter one `YYYY-MM-DD, amount` line per known portion using the account's full amount before the ownership share. Unallocated amounts retain an unknown date. A date correction uses `entry ID, YYYY-MM-DD` and must relate to a posted receipt. Sure has no universal link from a refund to the funds it restores. Provider hints or bank descriptions flag possible refunds for review, and they need earlier acquisition evidence where applicable. Balance adjustments that the entries cannot explain remain unresolved.
- Genuine expenses reduce the remaining lots. Where an expense's source is known, enter `expense entry ID, source reference, owned amount`. The source can be a receipt ID or an opening reference shown in the account details. In the absence of evidence, Sure uses oldest-first allocation and asks for confirmation when it chooses among lots of different ages that would be partly depleted. Oldest-first is an accounting assumption.
- A confirmed transfer between included accounts with equal ownership shares carries the original lots forward, including partial amounts. Different posting dates count the funds once, keeping them with the source until both legs post. A separately posted fee consumes funds as an expense. A cross-currency pair needs a stored rate on the debit date that reconciles the amounts. Unmatched transfers, transfers to accounts outside the review and changes in beneficial ownership need review.
- The Hawl of each independent addition starts once that money is owned and the combined pool meets Nisab. A verified drop below Nisab restarts the period. The corresponding date in the next tabular Hijri year is the anniversary. If the target month has fewer days, Sure uses its last day. Near the anniversary, confirm that the displayed civil date agrees with the calendar you follow. The observed date may differ by a day. [Calendrical Calculations](https://emr.reingold.co/cc-paper.pdf).
- Historical days need dated exchange rates for foreign cash and evidence of their gold threshold. Sure uses an entered daily price or a stored XAU-to-report-currency rate divided by 31.1034768 grams per troy ounce. An evidenced maximum price for a date range can prove that the pool stayed above Nisab. A below-threshold finding requires the exact dated price and confirmation that all relevant cash, gold and trade wealth is represented. If historical gold or trade wealth is needed, supply its dated owned value in the report currency. The quote entered for the assessment day applies only to that day. Missing records can leave an older lot chronologically old but unresolved for Zakat.

An estimate covers the selected assets. If unresolved evidence could affect the result, the analysis shows the breakdown and withholds the total. Use pre-payment balances where payment and assessment fall on the same date.

## Historical changes and privacy

The report checks the reconstructed cash against native-currency account balance history and keeps the dated closing total for trade property. Linked accounts need a closing observation for the assessment date. For manually maintained accounts a prior closing observation can cover quiet days when the ledger shows no subsequent activity. A missing or failed account sync and any unexplained balance discrepancy require review.

Each saved estimate includes its inputs, rule version, original balances and total. Automatic cash analysis uses `jo-shafii-2`; existing `jo-shafii-1` reviews retain their original manual calculation. When an edit, deletion, import, transfer match, valuation or rate changes a review's inputs, the original estimate stays visible and the new one requires confirmation. Later postings only affect a historical cash analysis if they are linked to a transfer already in progress on the assessment date. Reopening a saved review checks access to every included account. A revoked share or deleted account prevents viewing the amounts. Acquisition and allocation corrections live in the private review; the transaction ledger remains the source of truth. The report records an estimate only.

## Limits for this version

This version covers cash and savings, fine-metal weights and the three property purposes above. Investment funds, individual equities, crypto, livestock, crops, receivables, business inventory beyond classified trade property, disputed jewellery and past underpayments require a separate calculation. A review assesses the selected date once.

## Five-minute demo

1. Enable preview features, open Reports, choose Zakat, and select a historical date. Show why the price has a source and why Sure asks who owns each account.
2. Use illustrative dated data in a test account. With a price of $100 per gram and continuous Nisab verified, enter an old $12,000 deposit, a recent $2,000 salary deposit and a recent $1,000 gift. Analyze the savings and open the lot breakdown. The estimate is $300 on $12,000 of mature savings, with $3,000 still pending.
3. Move $4,000 between two included same-owner accounts and confirm the transfer. Once the balance history updates, the mature base remains $12,000. Enter a $1,000 expense from a mature lot, document the spending source or confirm oldest-first, and reassess. The revised estimate is $275. The original saved estimate remains available.
4. Switch to Arabic. Open the account details on a narrow screen. Explain why a rental building contributes zero while saved rent can contribute to Zakat.
