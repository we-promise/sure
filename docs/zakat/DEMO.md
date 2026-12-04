# Zakat payments in the demo data

In a fresh development database with the Phase 2 migrations applied, run the full Sure demo:

```sh
SEED=42 SKIP_CLEAR=1 bin/rails demo_data:default
```

Open **Marcus High-Yield Savings** and look for **Zakat payment**. The demo includes one payment for an earlier sample due date and two installments for a more recent one. Each has a matching family Zakat payment with the same date, amount and currency. The savings expense reduces cash once. The family payment records the amount already paid.

The demo picks example amounts of $50.00–$450.00 per payment. They illustrate what a family recorded paying. They do not establish what the family owed. Reuse the seed and the generation date to reproduce the Zakat amounts and dates. Leave out `SEED` to generate a new sample. The task prints the chosen seed.

To test without adding a demo family to the development database, run:

```sh
SEED=42 bin/rails test test/models/demo/zakat_generator_test.rb test/integration/zakat_seeded_demo_test.rb
```

The integration test fixes the generation date, seeds a family in the Rails test database, compares its Zakat expense entries with its payment records and checks the calculator against its daily savings balances.
