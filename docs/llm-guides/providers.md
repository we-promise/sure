# Provider integration guidance

Sure supports manual account entry and CSV or PDF imports. The provider registry still serves market data, exchange rates, property valuations and AI. See [architecture](architecture.md) and [adding a securities provider](adding-a-securities-provider.md).

## Logos

[`ProviderLogo`](../../app/components/provider_logo.rb) uses the icon or initials and color from [`Provider::Metadata`](../../app/models/provider/metadata.rb). An institution logo belongs to the account. Users can upload one or use the manual [logo picker](../../app/models/account/logo_fetcher.rb).

## Support diagnostics

When a provider sync/import path encounters a recoverable error, suspicious partial
response or other support-relevant incident, prefer
[`DebugLogEntry.capture`](../../app/models/debug_log_entry.rb) over `Rails.logger.*`
so operators can inspect it in the super-admin `/settings/debug` UI.

- Include `category`, `level`, `message`, `source`, `provider_key` and useful
  structured `metadata`.
- Attach `family` and `account_provider` whenever available so support can filter
  and trace the affected connection. Account/user associations can add context.
- Reserve raw Rails logging for low-value local noise; incidents operators need
  to investigate belong in the debug log.

## Legacy account data

The generic account-provider models remain available for reading and testing linked-account behavior. This fork has no linking adapters. Keep legacy source names on transaction metadata, enrichments and provider merchants so existing records and upstream exports can still be read. Pending flags remain available under [`Transaction::PENDING_PROVIDERS`](../../app/models/transaction.rb).
