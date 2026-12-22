# Accounting end-to-end regression candidates

These deterministic tests reproduce known open issues using synthetic households,
real transaction creation, real persistence and materialization, and independently
calculated expectations across accounting surfaces. They do not call live
providers or use an LLM. They document failures rather than alter the underlying
accounting decisions or fix application code.

Run the accounting regressions alone (they currently **fail** by design):

```sh
bin/rails test test/e2e/accounting
```

These tests are mandatory in the ordinary Rails suite; no opt-in flag is needed.
Keep this test-only PR unmerged until the corresponding fixes land on `main`,
then update the branch and verify that both regressions and the full suite pass.
Do not change the expected accounting result just to make a test pass.

| Issue | Expected invariant |
| --- | --- |
| [#3360](https://github.com/we-promise/sure/issues/3360) | Export, restore and rematerialize preserves the original daily balance series without invented opening balances or cash adjustments. |
| [#5878](https://github.com/we-promise/sure/issues/5878) | A loan payment decreases the liability but not net worth, and the existing spending convention yields the same independently calculated category total in the budget, income statement and transaction summary. |

The first scenario uses an observed $900 closing balance and a $100 purchase,
so the earlier balance must be $1,000; the second uses a $500 loan payment and
$100 fee, so spending is $600 but net worth falls by only $100. In both cases,
the expected results are independent of the production calculators.
