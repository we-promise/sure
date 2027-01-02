# API keys

Create and revoke API keys under **Settings → API Keys**, and send a key in the `X-Api-Key` header. A key never reaches more than the user who owns it.

## Permissions

| Permission | Scope | Access |
| --- | --- | --- |
| Read Only | `read` | Reads every endpoint |
| Read/Write | `read_write` | Reads and writes every endpoint |
| Custom | One `area:read` or `area:write` per area | Only the chosen areas |

For a custom key, `area:write` includes `area:read`. The areas are:

| Area | Levels | Endpoints under `/api/v1` |
| --- | --- | --- |
| `accounts` | read, write | `accounts`, `balances`, `valuations`, `account_statements`, `balance_sheet` |
| `transactions` | read, write | `transactions` with their splits and attachments, `transfers`, `rejected_transfers`, `recurring_transactions` |
| `categories` | read, write | `categories`, `tags`, `merchants`, `rules`, `rule_runs` |
| `budgets` | read | `budgets`, `budget_categories` |
| `investments` | read, write | `holdings`, `trades`, `securities`, `security_prices` |
| `reports` | read, write | `cash_flow`, `spending_vs_normal`, `insights`, and the CSV export on the Reports page |
| `sync` | read, write | `syncs`, `sync` |
| `connections` | read | `provider_connections`, `family_settings` |
| `imports` | read, write | `imports`, `import_sessions` |
| `exports` | read, write | `family_exports` |
| `chats` | read, write | `chats` and their messages |

- `imports`, `exports` and `chats` reach data from every other area: an import can create any record, an export contains all of them, and the assistant can read and change them.
- `investments:write` can also record cash: a trade of type `deposit` or `withdrawal` creates a transaction, or a transfer when it names a second account.
- `sync:write` starts the same sync as the app, which applies the family's active rules and matches transfers. Both can change transactions.
- `usage` and `version` accept any valid key.
- Resetting or deleting the user, enabling AI, push subscriptions and FinanceKit need a Read Only or Read/Write key, as the method requires.
- Responses include related names. A transaction, for example, shows its account, category and merchant without those areas. Fetching an uploaded merchant logo from its `logo_url` needs `categories:read`.

A request outside the key's permissions returns `403`:

```json
{ "error": "insufficient_scope", "message": "This action requires the 'transactions:write' scope" }
```

## Expiration

New keys expire after 90 days unless another period, a date or no expiration is chosen. A key works through the end of its last day in the family's time zone, then returns `401`. Keys created before this option existed do not expire.

`GET /api/v1/usage` returns the `scopes` and `expires_at` of the key making the request.
