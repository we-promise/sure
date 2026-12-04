# Zakat

Read [docs/zakat.md](../zakat.md) before changing the zakat estimate. It covers what
the page shows, how the amount is worked out, the assumptions, the rules R1–R27 with
their sources, permissions and what is not supported.

- Code: `app/models/zakat/`, `app/controllers/zakat_controller.rb`,
  `app/controllers/zakat/`, `app/components/zakat/`, `app/views/zakat/`.
- Rules live in `config/zakat/rules.yml`, in English and Arabic. Every rule id used in
  the code must exist there; `test/models/zakat/rules_test.rb` checks it.
- The calculation runs on read from `balances`; never store a computed amount.
- Always scope to `Current.user` through `Zakat::AccountScope`.
- `Zakat::HawlEngine` is plain Ruby: test fiqh cases with arrays, no fixtures.
