# Sure Zakat Feature Specification

## Output Contract
`Zakat::Calculator.new(user:, settings:, as_of:).call` returns:
- `due_amount` and its `currency`
- `nisab`: standard, grams, price, price date, value, and whether it is met
- `hawl`: rule, start date, end date, lowest balance during the lunar year and its date, and whether a full hawl has passed
- `lines[]`: per-account balance, currency, converted amount, zakat treatment, whether included, and the reason
- `deductions[]`, `warnings[]`, and `assumptions[]`
