# Rails `Provider` Generator Guide

This guide explains how to use the `Provider` generators, which make it easy to add new
integrations with either **global** or **per-family** scope credentials.

## Table of Contents
1. [Quick Start](#quick-start)
2. [Global vs Per-Family: Which to Use?](#global-vs-per-family-which-to-use)
3. [Provider:Family Generator](#providerfamily-generator)
4. [Provider:Global Generator](#providerglobal-generator)
5. [Comparison Table](#comparison-table)
6. [Examples](#examples)

---

## Quick Start

### Two Generators Available

```bash
# Per-Family Provider (each family has separate credentials)
rails g provider:family <PROVIDER_NAME> field:type[:secret] ...

# Global Provider (all families share site-wide credentials)
rails g provider:global <PROVIDER_NAME> field:type[:secret] ...
```

### Quick Examples

```bash
# Per-family: Each family has their own Lunchflow API key
rails g provider:family lunchflow api_key:text:secret base_url:string

# Global: All families share the same Plaid credentials
rails g provider:global plaid \
  client_id:string:secret \
  secret:string:secret \
  environment:string:default=sandbox
```

---

## Global vs Per-Family: Which to Use?

### Use `provider:global` When:
- ✅ One set of credentials serves the entire application
- ✅ Provider charges per-application (not per-customer)
- ✅ You control the API account (self-hosted or managed mode)
- ✅ All families can safely share access
- ✅ Examples: Plaid, OpenAI, exchange rate services

### Use `provider:family` When:
- ✅ Each family/customer needs their own credentials
- ✅ Provider charges per-customer
- ✅ Users bring their own API keys
- ✅ Data isolation required between families
- ✅ Examples: Lunch Flow, SimpleFIN, YNAB, personal bank APIs

---

## Provider:Family Generator

### Usage

```bash
rails g provider:family <PROVIDER_NAME> field:type[:secret][:default=value] ...
```

### Example: Adding a MyBank Provider

```bash
rails g provider:family my_bank \
  api_key:text:secret \
  base_url:string:default=https://api.mybank.com \
  refresh_token:text:secret \
  --type=banking
```

`--type` is `banking` (transactions) or `investment` (holdings and activities, the default).

### What Gets Generated

The generated provider is built on the **provider kit**: shared base classes, controller,
route concern and view components that own the connection lifecycle. The provider supplies
its API client, importer, processors, adapter declaration and a few hooks.

This single command generates:
- ✅ Migration for `my_bank_items` and `my_bank_accounts` tables **with credential fields**
- ✅ Models: `MyBankItem < ProviderItem`, `MyBankAccount < ProviderAccount`, the `Provided`
  concern, a stubbed `MyBankItem::AccountFlow`, the importer and processors
- ✅ Adapter with its `declares_connection` declaration
- ✅ `MyBankItemsController < ProviderItemsController`, naming only its permitted params
- ✅ Routes through the `provider_items` route concern
- ✅ Views that render the kit's components, a `MyBankItemsHelper`, and a locale file
- ✅ `Family::MyBankConnectable`, jobs and processor tests

The generated provider does not run until its TODOs are written: the adapter's
`build_provider` and each of the five private `AccountFlow` hooks raise
`NotImplementedError` until then (see [Customization](#customization)).

The kit's card renders the provider's logo with `ProviderLogo`. That reads the
provider's `Provider::Metadata::REGISTRY` entry, which comes from the adapter's
`declares_connection metadata:`. The generator writes placeholder metadata (region
"Global", maturity `:alpha`, and a two-letter `logo_text`); set the real values there. See
[provider logos](../llm-guides/providers.md#provider-logos) for the fields it reads
(`domain`, `logo_text`, `logo_color`, `logo_icon`) and which are used when Brandfetch has no
icon or is not configured.

### Key Characteristics
- **Credentials**: Stored in `my_bank_items` table (encrypted)
- **Isolation**: Each family has completely separate credentials
- **UI**: The kit's settings panel at `/settings/providers`, listing each connection with an
  add form
- **Configuration**: Per-family, self-service; a family can hold several connections

---

## Provider:Global Generator

### Usage

```bash
rails g provider:global <PROVIDER_NAME> field:type[:secret][:default=value] ...
```

### Example: Adding a Plaid Provider

```bash
rails g provider:global plaid \
  client_id:string:secret \
  secret:string:secret \
  environment:string:default=sandbox
```

### What Gets Generated

This single command generates:
- ✅ Migration for `plaid_items` and `plaid_accounts` tables **without credential fields**
- ✅ Models: `PlaidItem`, `PlaidAccount`, and `PlaidItem::Provided` concern
- ✅ `Family::PlaidConnectable`, included in `Family`, for the family's `plaid_items`
- ✅ Adapter with `Provider::Configurable` and its `declares_connection` declaration,
  without a settings panel (credentials are instance-wide settings) and, until an
  `/accounts` section renders its items, `lists: { accounts_index: nil }`
- ❌ No controller (credentials managed globally)
- ❌ No view (UI auto-generated by `Provider::Configurable`)
- ❌ No routes (no CRUD needed)

### Key Characteristics
- **Credentials**: Stored in `settings` table (global, not encrypted)
- **Sharing**: All families use the same credentials
- **UI**: Auto-generated at `/settings/providers` (self-hosted mode only)
- **Configuration**: ENV variables or admin settings

### Important Notes
- Credentials are shared by **all families** - use only for trusted services
- Only available in **self-hosted mode** (admin-only access)
- No per-family credential management needed
- Simpler implementation (fewer files generated)
- The connection has no family settings panel, so add the provider to the panel
  exemptions (`declared - %w[...]`) in `test/controllers/settings/providers_controller_test.rb`,
  and, while it is off `/accounts`, to the `- %w[financekit]` exemptions in
  `test/controllers/accounts_controller_test.rb`

---

## Comparison Table

| Aspect | `provider:family` | `provider:global` |
|--------|------------------|------------------|
| **Credentials storage** | `provider_items` table (per-family) | `settings` table (global) |
| **Credential encryption** | ✅ Yes (ActiveRecord encryption) | ❌ No (plaintext in settings) |
| **Family isolation** | ✅ Complete (each family has own credentials) | ❌ None (all families share) |
| **Files generated** | 9+ files | 6 files |
| **Migration includes credentials** | ✅ Yes | ❌ No |
| **Controller** | ✅ Thin `ProviderItemsController` subclass | ❌ No |
| **View** | ✅ Provider kit components | ❌ Auto-generated |
| **Routes** | ✅ Yes (`provider_items` concern) | ❌ No |
| **UI location** | `/settings/providers` (always) | `/settings/providers` (self-hosted only) |
| **ENV variable support** | ❌ No (per-family can't use ENV) | ✅ Yes (fallback) |
| **Use case** | User brings own API key | Platform provides API access |
| **Examples** | Lunch Flow, SimpleFIN, YNAB | Plaid, OpenAI, TwelveData |

---

## What Gets Generated (Detailed)

### 1. Migration

**File:** `db/migrate/xxx_create_my_bank_tables_and_accounts.rb`

Creates two complete tables with all necessary fields. The generator writes the
Rails version in use when it runs, from `Rails::VERSION::MAJOR` and
`Rails::VERSION::MINOR` joined by a dot, so a provider generated on a later
Rails will show that version here instead of `[8.1]`. The
version in any generated migration is then fixed — it pins the semantics the
migration was written against and is not rewritten by later upgrades.

```ruby
class CreateMyBankTablesAndAccounts < ActiveRecord::Migration[8.1]
  def change
    # Create provider items table (stores per-family connection credentials)
    create_table :my_bank_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name

      # Institution metadata
      t.string :institution_id
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color

      # Status and lifecycle
      t.string :status, default: "good"
      t.boolean :scheduled_for_deletion, default: false
      t.boolean :pending_account_setup, default: false

      # Sync settings
      t.datetime :sync_start_date

      # Raw data storage
      t.jsonb :raw_payload
      t.jsonb :raw_institution_payload

      # Provider-specific credential fields
      t.text :api_key
      t.string :base_url
      t.text :refresh_token

      t.timestamps
    end

    add_index :my_bank_items, :status

    # Create provider accounts table (stores individual account data from provider)
    create_table :my_bank_accounts, id: :uuid do |t|
      t.references :my_bank_item, null: false, foreign_key: true, type: :uuid

      # Account identification
      t.string :name
      t.string :account_id

      # Account details
      t.string :currency
      t.decimal :current_balance, precision: 19, scale: 4
      t.string :account_status
      t.string :account_type
      t.string :provider

      # Metadata and raw data
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload

      t.timestamps
    end

    # Unique per item: two connections can see the same provider account.
    add_index :my_bank_accounts,
              [ :my_bank_item_id, :account_id ],
              unique: true,
              name: "index_my_bank_accounts_on_item_and_account_id"
  end
end
```

### 2. Models

**File:** `app/models/my_bank_item.rb`

The connection model inherits `ProviderItem`, which supplies `Syncable` (syncing through
`ProviderItem::Syncer`) and `ProviderItem::Unlinking`. The generated file keeps what is
provider-specific (abridged):

```ruby
class MyBankItem < ProviderItem
  include Provided, Encryptable, DestroyableLater, ProviderDisconnectable

  self.supports_discard = false

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :api_key, deterministic: true
    encrypts :refresh_token, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  validates :name, presence: true
  validates :api_key, presence: true, on: :create
  validates :refresh_token, presence: true, on: :create

  belongs_to :family
  has_many :my_bank_accounts, dependent: :destroy
  has_many :accounts, through: :my_bank_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :ordered, -> { order(created_at: :desc) }
  scope :syncable, -> { active }
  # The connections the account flow can list accounts from.
  scope :with_credentials, -> { where.not(api_key: [ nil, *BLANK_TOKEN_SENTINELS ]).where.not(refresh_token: [ nil, *BLANK_TOKEN_SENTINELS ]) }

  # Called by ProviderItem::Syncer, with #process_accounts and #schedule_account_syncs.
  def import_latest_my_bank_data(sync_start_date: nil)
    provider = my_bank_provider
    # (raises when the provider is not configured)

    # TODO: Pass sync_start_date to the importer if the API can limit how far back it reads.
    MyBankItem::Importer.new(self, my_bank_provider: provider).import
  end

  # ...
end
```

A provider with no secret field gets `scope :with_credentials, -> { all }`.

**File:** `app/models/my_bank_account.rb`

The account model inherits `ProviderAccount`, which defines the `account_provider` and
`account` associations and `#current_account`. It also answers the questions the account
flow asks of an API account payload (abridged):

```ruby
class MyBankAccount < ProviderAccount
  belongs_to :my_bank_item

  # TODO: Match the field names MyBank's API uses.
  def self.name_for(account_data)
    account_data.with_indifferent_access[:name]
  end

  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currency].presence || "USD"
  end

  def self.default_accountable_attributes(_accountable_type)
    {}
  end

  # ...
end
```

**File:** `app/models/my_bank_item/account_flow.rb`

`ProviderItem::AccountFlow` lists, links and sets up accounts. The generated subclass
defines each hook it needs. `.cache_sensitive_params` returns the fields given to the
generator; each other hook is a stub that raises `NotImplementedError` naming itself, under
a TODO saying what it must return:

| Hook | What it returns |
|------|-----------------|
| `.cache_sensitive_params` | the item params whose change makes the cached account list stale; generated as the declared fields |
| `#fetch_accounts` | the API's account payloads for the connection, as hashes with at least an id; raises `NoApiTokenError` without usable credentials |
| `#resolve_item(item_id)` | the family's credentialed connection with that id, or its only one when no id is given |
| `#provider_error_class` | the error class the API client raises |
| `#upsert_provider_account!(account_id, account_data)` | the created or updated `MyBankAccount` |
| `#provider_account_snapshot_changed?(provider_account, account_data)` | whether the stored account differs from the payload, so setup refreshes it |

`.cache_sensitive_params` is read on **every** edit of a connection, so the generated
version lets editing work before the stubs are written. See `BrexItem::AccountFlow` for a
complete example.

**File:** `app/models/my_bank_item/provided.rb`

The Provided concern connects the item to its provider SDK:

```ruby
module MyBankItem::Provided
  extend ActiveSupport::Concern

  def my_bank_provider
    return nil unless credentials_configured?

    Provider::MyBank.new(
      api_key: api_key,
      refresh_token: refresh_token,
      base_url: effective_base_url
    )
  end
end
```

### 3. Adapter

**File:** `app/models/provider/my_bank_adapter.rb`

The declaration is what the kit reads: the provider key, its settings panel, its Bank sync
metadata and the queries that load its connections (abridged):

```ruby
class Provider::MyBankAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("MyBankAccount", self)
  # TODO: Set the region and maturity Bank sync shows for this provider.
  declares_connection key: "my_bank", name: "My Bank", panel: true,
                      metadata: { region: "Global", kinds: %w[Bank], maturity: :alpha, logo_text: "MY" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: ->(items) { items.active.ordered.includes(:syncs, :my_bank_accounts) }
                      }

  def self.build_provider(family: nil)
    return nil unless family.present?

    my_bank_item = family.my_bank_items.where.not(api_key: nil).first
    return nil unless my_bank_item&.credentials_configured?

    # TODO: Implement provider initialization
    raise NotImplementedError, "Implement Provider::MyBank.new in #{__FILE__}"
  end

  # supported_account_types, connection_configs, sync_path and the institution_* readers
  # ...
end
```

### 4. Views

The settings panel and the credential fields are always written; the other views, and the
`MyBankItemsHelper` they use, are skipped with `--skip-view`. Each view renders a provider kit
component from `app/components/provider_item/`.

| File | Renders |
|------|---------|
| `settings/providers/_my_bank_panel.html.erb` | `ProviderItem::PanelComponent` in its list shape: each connection with sync, disconnect and edit, then an add form. The setup steps fill its `setup_steps` slot from the locale |
| `my_bank_items/_credential_fields.html.erb` | the declared fields, rendered by the panel inside each form (locals `form:`, `item:`, `editing:`) |
| `my_bank_items/_my_bank_item.html.erb` | `ProviderItem::CardComponent`, the `/accounts` card |
| `my_bank_items/select_accounts.html.erb`, `select_existing_account.html.erb` | `ProviderItem::AccountSelectionComponent` |
| `my_bank_items/setup_accounts.html.erb` | `ProviderItem::AccountSetupComponent` |
| `my_bank_items/_api_error.html.erb`, `_setup_required.html.erb` | `ProviderItem::ApiErrorComponent`, `ProviderItem::SetupRequiredComponent` |

In the credential fields, a secret is a password field rendered with `value: nil`, so the
stored value never reaches the HTML; on an edit its placeholder says a blank one keeps the
current value. Integer fields get a number field, boolean fields a toggle.

**File:** `app/helpers/my_bank_items_helper.rb`

Turns API payloads into what the selection and setup components take, each under a TODO:
`my_bank_account_options` (each account's id, `name_for` and `currency_for`) and
`my_bank_account_setup_defaults` (every account starts on "Skip").

### 5. Controller

**File:** `app/controllers/my_bank_items_controller.rb`

`ProviderItemsController` serves the CRUD, sync, selection, linking and setup actions. The
generated subclass only names its permitted params, and drops a blank secret on an edit so
the stored one is kept:

```ruby
class MyBankItemsController < ProviderItemsController
  private

    def item_params
      permitted = params.require(:my_bank_item).permit(:name, :sync_start_date, :api_key, :base_url, :refresh_token)
      # A blank secret on an edit keeps the stored one.
      permitted.delete(:api_key) if @my_bank_item&.persisted? && permitted[:api_key].blank?
      # A blank secret on an edit keeps the stored one.
      permitted.delete(:refresh_token) if @my_bank_item&.persisted? && permitted[:refresh_token].blank?
      permitted
    end
end
```

A new connection starts a sync and redirects to `/accounts`. Updates and errors re-render the
panel in place through `render_provider_panel`.

### 6. Routes

**File:** `config/routes.rb` (updated)

One line, inserted straight after the `provider_items` concern's definition:

```ruby
resources :my_bank_items, only: %i[create update destroy], concerns: :provider_items
```

The concern adds the selection and linking collection routes and the `sync` and setup member
routes. If `config/routes.rb` has no `provider_items` concern, the generator adds nothing and
prints the line to add.

### 7. Settings Updates

No change to `app/controllers/settings/providers_controller.rb` or
`app/helpers/settings_helper.rb`; Bank sync derives everything from the adapter:
- `FAMILY_PANELS` lists My Bank because the adapter declares `name: "My Bank", panel: true`,
  so Bank sync shows it and opens its panel in the drawer. `FAMILY_PANEL_KEYS` also keeps
  it out of the global provider forms.
- The adapter's `lists:` load the family's active connections for the settings page and the
  panel; change them to load connections differently.
- The same `panel:` declaration gives its connection row a sync status and a working
  Sync button (`family_panel_items` and `PANEL_SYNCABLE_TYPES` are derived from it), and
  `provider_summary` lists a connected My Bank under Your connections.

The generator also adds `include Family::MyBankConnectable` to `Family`, a sync stats map to
`AccountsController#build_sync_stats_maps`, the `/accounts` section that renders the card
(not with `--skip-view`), and `my_bank` to the `source` enums of `ProviderMerchant` and
`DataEnrichment`.

### What the kit replaced

Generated providers no longer get their own syncer (`my_bank_item/syncer.rb`) or unlinking
concern (`my_bank_item/unlinking.rb`); those templates are deleted. The controller, panel,
card, setup and select templates now render the kit instead of hand-built code. Compared with
the old output, a generated provider:
- collects transaction stats only on sync; the old syncer also counted trades and holdings
  for `--type=investment`. Override `collect_processing_warnings` or subclass the syncer for more;
- does not set `status: :requires_update` on an authentication error. A
  `MyBankItem::Syncer < ProviderItem::Syncer` that answers `credentials_error?` stores a
  translated `credentials_invalid` message instead, as Brex and Mercury do;
- keeps the importer's counters (`api_requests`, `holdings_found`, `accounts_skipped`) on the
  item's raw payload only, not on the sync. `Importer#import` returns
  `{ success:, accounts_failed:, transactions_failed: }`, which the syncer turns into errors;
- has `unlink_all!(dry_run:)` with no `disposition:` argument; unlinking always retains.

---

## Customization

After generation, implement the TODOs in these files:

### 1. Implement the Adapter and SDK

Write `Provider::MyBank` in `app/models/provider/my_bank.rb`, then replace the
`NotImplementedError` in `build_provider` in `app/models/provider/my_bank_adapter.rb`:

```ruby
def self.build_provider(family: nil)
  return nil unless family.present?

  my_bank_item = family.my_bank_items.where.not(api_key: nil).first
  return nil unless my_bank_item&.credentials_configured?

  my_bank_item.my_bank_provider
end
```

`MyBankItem#my_bank_provider` (in `Provided`) builds the SDK from the connection's fields.

### 2. Implement the Account Flow

Write each stubbed hook in `app/models/my_bank_item/account_flow.rb` (see the table above).
Match `name_for` and `currency_for` in `MyBankAccount`, and the helper in
`app/helpers/my_bank_items_helper.rb`, to the API's fields.

### 3. Update the Model

Add validations and business logic in `app/models/my_bank_item.rb`:

```ruby
class MyBankItem < ProviderItem
  # ... (generated setup)

  validates :base_url, format: { with: URI::DEFAULT_PARSER.make_regexp }, allow_blank: true
end
```

### 4. Customize the Views

Edit `app/views/my_bank_items/_credential_fields.html.erb` to change the credential form, and
the `my_bank_items.provider_panel.*` keys in `config/locales/views/my_bank_items/en.yml` for
the setup steps and field labels. The panel, card and dialogs are the kit's components; a
change there applies to every kit provider.

---

## Examples

### Example 1: Simple API Key Provider

```bash
rails g provider:family coinbase api_key:text:secret
```

Result: Basic provider with just an API key field.

### Example 2: OAuth Provider

```bash
rails g provider:family stripe \
  client_id:string:secret \
  client_secret:string:secret \
  access_token:text:secret \
  refresh_token:text:secret
```

Then customize the adapter to implement OAuth flow.

### Example 3: Complex Provider

```bash
rails g provider:family enterprise_bank \
  api_key:text:secret \
  environment:string \
  base_url:string \
  webhook_secret:text:secret \
  rate_limit:integer
```

Then add custom validations and logic in the model:

```ruby
class EnterpriseBankItem < ProviderItem
  # ... (basic setup)

  validates :environment, inclusion: { in: %w[sandbox production] }
  validates :rate_limit, numericality: { greater_than: 0 }, allow_nil: true

  def effective_rate_limit
    rate_limit || 100  # Default to 100 requests/minute
  end
end
```

---

## Tips & Best Practices

### 1. Always Run Migrations

```bash
rails db:migrate
```

### 2. Test in Console

```ruby
# Check if adapter is registered
Provider::Factory.adapters
# => { ... "MyBankAccount" => Provider::MyBankAdapter, ... }

# Test provider building
family = Family.first
item = family.my_bank_items.create!(name: "Test", api_key: "test_key", refresh_token: "test_refresh")
provider = Provider::MyBankAdapter.build_provider(family: family)
```

### 3. Use Proper Encryption

Always check that encryption is set up:

```ruby
# In your model
if Rails.application.credentials.active_record_encryption.present?
  encrypts :api_key, :refresh_token, deterministic: true
else
  Rails.logger.warn "ActiveRecord encryption not configured for #{self.name}"
end
```

### 4. Implement Proper Error Handling

```ruby
def self.build_provider(family:)
  return nil unless family.present?

  item = family.my_bank_items.where.not(api_key: nil).first
  return nil unless item&.credentials_configured?

  begin
    Provider::MyBank.new(item.api_key)
  rescue Provider::MyBank::ConfigurationError => e
    Rails.logger.error("MyBank provider configuration error: #{e.message}")
    nil
  end
end
```

### 5. Add Integration Tests

```ruby
# test/models/provider/my_bank_adapter_test.rb
class Provider::MyBankAdapterTest < ActiveSupport::TestCase
  test "builds provider with valid credentials" do
    family = families(:family_one)
    item = family.my_bank_items.create!(
      name: "Test Bank",
      api_key: "test_key"
    )

    provider = Provider::MyBankAdapter.build_provider(family: family)
    assert_not_nil provider
    assert_instance_of Provider::MyBank, provider
  end

  test "returns nil without credentials" do
    family = families(:family_one)
    provider = Provider::MyBankAdapter.build_provider(family: family)
    assert_nil provider
  end
end
```

---

## Troubleshooting

### Panel Not Showing

1. Check that the adapter declares its panel, which puts it in `FAMILY_PANELS`:
   ```ruby
   declares_connection key: "my_bank", name: "My Bank", panel: true,
                       metadata: { region: "Global", kinds: %w[Bank], maturity: :alpha, logo_text: "MY" }
   ```
   The generator writes this declaration only into an adapter it creates. When the adapter
   already existed or `--skip-adapter` was passed, it prints the declaration to add instead.

2. Check that `Family` has the `my_bank_items` association. Bank sync and `/accounts`
   load the items through it, with the adapter's `lists:` queries or their defaults
   (`Provider::Base::ITEM_LISTS`, and for `/accounts` `ordered.with_attached_logo`
   preloading the accounts association).

### Form Not Submitting

1. Check routes are properly added:
   ```bash
   rails routes | grep my_bank
   ```

2. Check the panel root ID matches: `ProviderItem::PanelComponent` renders the root as
   `<turbo_id>-providers-panel`, and `render_provider_panel` replaces the same id. The
   panel's `turbo_id` defaults to the key, so here it is `my_bank-providers-panel`.

### Encryption Not Working

1. Check credentials are configured:
   ```bash
   rails credentials:edit
   ```

2. Add encryption keys if missing:
   ```yaml
   active_record_encryption:
     primary_key: (generate with: rails db:encryption:init)
     deterministic_key: (generate with: rails db:encryption:init)
     key_derivation_salt: (generate with: rails db:encryption:init)
   ```

3. Or use environment variables:
   ```bash
   export ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY="..."
   export ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY="..."
   export ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT="..."
   ```

---

## Advanced: Creating a Provider SDK

For complex providers, consider creating a separate SDK class:

```ruby
# app/models/provider/my_bank.rb
class Provider::MyBank
  class AuthenticationError < StandardError; end
  class RateLimitError < StandardError; end

  def initialize(api_key, base_url: "https://api.mybank.com")
    @api_key = api_key
    @base_url = base_url
    @client = HTTP.headers(
      "Authorization" => "Bearer #{api_key}",
      "User-Agent" => "MyApp/1.0"
    )
  end

  def get_accounts
    response = @client.get("#{@base_url}/accounts")
    handle_response(response)
  end

  def get_transactions(account_id, start_date: nil, end_date: nil)
    params = { account_id: account_id }
    params[:start_date] = start_date.iso8601 if start_date
    params[:end_date] = end_date.iso8601 if end_date

    response = @client.get("#{@base_url}/transactions", params: params)
    handle_response(response)
  end

  private

  def handle_response(response)
    case response.code
    when 200...300
      JSON.parse(response.body, symbolize_names: true)
    when 401, 403
      raise AuthenticationError, "Invalid API key"
    when 429
      raise RateLimitError, "Rate limit exceeded"
    else
      raise StandardError, "API error: #{response.code} #{response.body}"
    end
  end
end
```

---

## Summary

The per-family `Provider` Rails generator system provides:
  - ✅ **Fast development** - Generate in seconds, not hour
  - ✅ **Consistency** - All providers follow the same pattern
  - ✅ **Maintainability** - Clear structure and conventions
  - ✅ **Flexibility** - Easy to customize for complex needs
  - ✅ **Security** - Built-in encryption for sensitive fields
  - ✅ **Documentation** - Self-documenting with descriptions

Use it whenever you need to add a new provider where each family needs their own credentials.
