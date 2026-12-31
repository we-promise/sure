# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Transactions', type: :request do
  user_modified_schema = API_STRICT_FLAG_SCHEMA.merge(description: 'Whether provider syncs should preserve user-supplied transaction changes: true or false (also 1 or 0, any case); null is the same as leaving it out. Any other value returns 422 and writes nothing.')

  let(:family) do
    Family.create!(
      name: 'API Family',
      currency: 'USD',
      locale: 'en',
      date_format: '%m-%d-%Y'
    )
  end

  let(:user) do
    family.users.create!(
      email: 'api-user@example.com',
      password: 'Password123!',
      password_confirmation: 'Password123!'
    )
  end

  let(:api_key) do
    key = ApiKey.generate_secure_key
    ApiKey.create!(
      user: user,
      name: 'API Docs Key',
      key: key,
      scopes: %w[read_write],
      source: 'web'
    )
  end

  let(:'X-Api-Key') { api_key.plain_key }

  let(:read_only_transaction) do
    owner = family.users.create!(
      email: 'api-owner@example.com',
      password: 'Password123!',
      password_confirmation: 'Password123!'
    )
    shared_account = Account.create!(
      family: family,
      owner: owner,
      name: 'Shared Checking',
      balance: 1000,
      currency: 'USD',
      accountable: Depository.new
    )
    shared_account.account_shares.create!(user: user, permission: 'read_only', include_in_finances: true)
    shared_account.entries.create!(
      name: 'Shared transaction', amount: 10, currency: 'USD', date: Date.current, entryable: Transaction.new
    ).transaction
  end

  let(:account) do
    Account.create!(
      family: family,
      owner: user,
      name: 'Checking Account',
      balance: 1000,
      currency: 'USD',
      accountable: Depository.create!
    )
  end

  let(:category) do
    family.categories.create!(
      name: 'Groceries',
      color: '#4CAF50',
      lucide_icon: 'shopping-cart'
    )
  end

  let(:merchant) do
    family.merchants.create!(name: 'Whole Foods')
  end

  let(:tag) do
    family.tags.create!(name: 'Essential', color: '#2196F3')
  end

  let!(:transaction) do
    entry = account.entries.create!(
      name: 'Grocery shopping',
      date: Date.current,
      amount: 75.50,
      currency: 'USD',
      entryable: Transaction.new(
        category: category,
        merchant: merchant
      )
    )
    entry.transaction.tags << tag
    entry.transaction
  end

  # An imported EUR dividend in the USD account, so the documented
  # investment_activity_label, provider_type, security_id, exchange_rate and
  # amount_currency fields are populated.
  let!(:dividend_transaction) do
    security = Security.create!(ticker: 'VTI', name: 'Vanguard Total Stock Market ETF', country_code: 'US')
    entry = account.entries.create!(
      name: 'Dividend VTI',
      date: Date.current - 2.days,
      amount: -12.40,
      currency: 'EUR',
      source: 'ibkr',
      external_id: 'ibkr_cash_docs_1',
      entryable: Transaction.new(
        investment_activity_label: 'Dividend',
        extra: {
          'exchange_rate' => 1.08,
          'security_id' => security.id,
          'ibkr' => { 'type' => 'Dividends' }
        }
      )
    )
    entry.transaction
  end

  let!(:another_transaction) do
    entry = account.entries.create!(
      name: 'Coffee',
      date: Date.current - 1.day,
      amount: 5.00,
      currency: 'USD',
      entryable: Transaction.new
    )
    entry.transaction
  end

  path '/api/v1/transactions' do
    get 'List transactions' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Returns global ledger history for accessible accounts, including disabled accounts but excluding accounts pending deletion.'
      produces 'application/json'
      parameter name: :page, in: :query, type: :integer, required: false,
                description: 'Page number (default: 1)'
      parameter name: :per_page, in: :query, type: :integer, required: false, description: API_PER_PAGE_DESCRIPTION
      parameter name: :account_id, in: :query, required: false,
                description: 'Filter by account ID. With account_ids, only ids in both match.',
                schema: { type: :string, format: :uuid }
      parameter name: :category_id, in: :query, required: false,
                description: 'Filter by category ID (subcategories are not included). With category_ids, only ids in both match.',
                schema: { type: :string, format: :uuid }
      parameter name: :merchant_id, in: :query, required: false,
                description: 'Filter by merchant ID. With merchant_ids, only ids in both match.',
                schema: { type: :string, format: :uuid }
      parameter name: :start_date, in: :query, required: false,
                description: 'Filter transactions from this date (inclusive)',
                schema: { type: :string, format: :date }
      parameter name: :end_date, in: :query, required: false,
                description: 'Filter transactions until this date (inclusive)',
                schema: { type: :string, format: :date }
      parameter name: :min_amount, in: :query, type: :number, required: false,
                description: 'Minimum signed amount, inclusive (inflows are negative); at most 20 digits written out, or 422'
      parameter name: :max_amount, in: :query, type: :number, required: false,
                description: 'Maximum signed amount, inclusive; at most 20 digits written out, or 422'
      parameter name: :type, in: :query, required: false,
                description: 'income lists negative amounts and expense positive ones, transfers included; case is ignored',
                schema: { type: :string, enum: %w[income expense] }
      parameter name: :search, in: :query, type: :string, required: false,
                description: 'Search by name, notes, or merchant name; surrounding spaces are ignored'
      parameter name: :account_ids, in: :query, required: false,
                description: 'Filter by multiple account IDs',
                schema: { type: :array, items: { type: :string, format: :uuid } }
      parameter name: :category_ids, in: :query, required: false,
                description: 'Filter by multiple category IDs',
                schema: { type: :array, items: { type: :string, format: :uuid } }
      parameter name: :merchant_ids, in: :query, required: false,
                description: 'Filter by multiple merchant IDs',
                schema: { type: :array, items: { type: :string, format: :uuid } }
      parameter name: :tag_ids, in: :query, required: false,
                description: 'Transactions carrying any of these tags',
                schema: { type: :array, items: { type: :string, format: :uuid } }
      parameter name: :budget_id, in: :query, required: false,
                description: "Only rows the budget's category drill-down on the web lists: transactions in the budget period, " \
                             "on the accounts its spending is computed from (the owner's report accounts for a personal budget, " \
                             "the caller's for the household budget), using the totals' rules for posted, non-future, non-excluded transactions, tax-advantaged accounts and internal investment movements, " \
                             'and limited to accounts the caller can access. Must be a budget the caller can see; returns 404 otherwise.',
                schema: { type: :string, format: :uuid }
      parameter name: :exclude_split_parents, in: :query, required: false,
                description: 'When true, leave out transactions that have been split (their split children are still listed).',
                schema: { type: :boolean }
      parameter name: :excluded, in: :query, required: false,
                description: 'Filters on the entry excluded flag only. false lists entries not flagged excluded; true lists only flagged ones, ' \
                             'split parents included. Without budget_id, omit to list both. With budget_id, reporting rules already exclude flagged entries.',
                schema: { type: :boolean }

      response '200', 'transactions listed' do
        schema '$ref' => '#/components/schemas/TransactionCollection'

        run_test!
      end

      response '200', 'transactions filtered by account' do
        schema '$ref' => '#/components/schemas/TransactionCollection'

        let(:account_id) { account.id }

        run_test!
      end

      response '200', 'transactions filtered by date range' do
        schema '$ref' => '#/components/schemas/TransactionCollection'

        let(:start_date) { (Date.current - 7.days).to_s }
        let(:end_date) { Date.current.to_s }

        run_test!
      end

      response '404', 'budget not found or not visible to the caller' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:budget_id) { SecureRandom.uuid }

        run_test!
      end

      response '422', 'invalid filter: a present parameter that is empty or not of its documented type' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:excluded) { 'maybe' }

        run_test!
      end

      response '422', 'invalid filter: a date that is not YYYY-MM-DD' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:start_date) { '2024/01/05' }

        run_test!
      end
    end

    post 'Create transaction' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'
      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        properties: {
          transaction: {
            type: :object,
            properties: {
              account_id: { type: :string, format: :uuid, description: 'Account ID (required)' },
              date: { type: :string, format: :date, description: 'Transaction date' },
              amount: { type: :number, description: 'Transaction amount' },
              name: { type: :string, description: 'Transaction name/description' },
              description: { type: :string, description: 'Alternative to name field' },
              notes: { type: :string, description: 'Additional notes' },
              currency: { type: :string, description: 'Currency code (defaults to family currency)' },
              category_id: { type: :string, format: :uuid, description: 'Category ID' },
              merchant_id: { type: :string, format: :uuid, description: 'Merchant ID' },
              nature: { type: :string, enum: %w[income expense inflow outflow], description: 'Transaction nature (determines sign)' },
              external_id: { type: :string, description: 'Optional external idempotency key scoped to account and source' },
              source: { type: :string, description: 'Optional source namespace for external_id. Requires external_id and defaults to api when external_id is provided' },
              user_modified: user_modified_schema,
              tag_ids: { type: :array, items: { type: :string, format: :uuid }, description: 'Array of tag IDs' }
            },
            required: %w[account_id date amount name]
          }
        },
        required: %w[transaction]
      }

      let(:body) do
        {
          transaction: {
            account_id: account.id,
            date: Date.current.to_s,
            amount: 50.00,
            name: 'Test purchase',
            nature: 'expense',
            category_id: category.id,
            merchant_id: merchant.id
          }
        }
      end

      response '201', 'transaction created' do
        schema '$ref' => '#/components/schemas/Transaction'

        run_test!
      end

      response '200', 'transaction already exists for external idempotency key' do
        schema '$ref' => '#/components/schemas/Transaction'

        let(:body) do
          {
            transaction: {
              account_id: account.id,
              date: Date.current.to_s,
              amount: 50.00,
              name: 'Test purchase',
              nature: 'expense',
              external_id: 'docs-import-transaction-1',
              source: 'external_import'
            }
          }
        end

        before do
          account.entries.create!(
            name: 'Test purchase',
            date: Date.current,
            amount: 50.00,
            currency: 'USD',
            external_id: 'docs-import-transaction-1',
            source: 'external_import',
            entryable: Transaction.new
          )
        end

        run_test!
      end

      response '403', 'account is shared with you without full control' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) do
          {
            transaction: {
              account_id: read_only_transaction.entry.account_id,
              date: Date.current.to_s,
              amount: 50.00,
              name: 'Test purchase'
            }
          }
        end

        run_test!
      end

      response '404', 'account not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) do
          {
            transaction: {
              account_id: SecureRandom.uuid,
              date: Date.current.to_s,
              amount: 50.00,
              name: 'Test purchase'
            }
          }
        end

        run_test!
      end

      response '422', 'validation error - missing account_id' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) do
          {
            transaction: {
              date: Date.current.to_s,
              amount: 50.00,
              name: 'Test purchase'
            }
          }
        end

        run_test!
      end

      response '422', 'validation error - missing required fields, malformed tag_ids, or a tag, category or merchant id the family cannot use' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) do
          {
            transaction: {
              account_id: account.id
            }
          }
        end

        run_test!
      end
    end
  end

  path '/api/v1/transactions/{id}' do
    parameter name: :id, in: :path, schema: { type: :string, format: :uuid }, required: true, description: 'Transaction ID'

    get 'Retrieve a transaction' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      let(:id) { transaction.id }

      response '200', 'transfer whose other account the caller cannot open' do
        schema '$ref' => '#/components/schemas/Transaction'

        # A transfer from an account shared with the caller to one they cannot
        # open, so the null other_account is checked against the schema.
        let(:id) do
          owner = family.users.create!(
            email: 'api-transfer-owner@example.com',
            password: 'Password123!',
            password_confirmation: 'Password123!'
          )
          shared_account = Account.create!(
            family: family, owner: owner, name: 'Shared Checking', balance: 1000,
            currency: 'USD', accountable: Depository.new
          )
          shared_account.account_shares.create!(user: user, permission: 'read_only', include_in_finances: true)
          hidden_account = Account.create!(
            family: family, owner: owner, name: 'Hidden Savings', balance: 0,
            currency: 'USD', accountable: Depository.new
          )
          Transfer::Creator.new(
            family: family, source_account_id: shared_account.id, destination_account_id: hidden_account.id,
            date: Date.current, amount: 100
          ).create.outflow_transaction_id
        end

        run_test! do |response|
          transfer = JSON.parse(response.body)['transfer']
          expect(transfer).to have_key('other_account')
          expect(transfer['other_account']).to be_nil
        end
      end

      response '200', 'transaction retrieved' do
        schema '$ref' => '#/components/schemas/Transaction'

        # The dividend, so the populated exchange_rate and amount_currency are
        # checked against the schema too.
        let(:id) { dividend_transaction.id }

        run_test! do |response|
          data = JSON.parse(response.body)
          expect(data['exchange_rate']).to eq(1.08)
          expect(data['amount_currency']).to eq('EUR')
        end
      end

      response '404', 'transaction not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end
    end

    patch 'Update a transaction' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      let(:id) { transaction.id }

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        properties: {
          transaction: {
            type: :object,
            properties: {
              date: { type: :string, format: :date },
              amount: { type: :number },
              name: { type: :string },
              description: { type: :string, description: 'Alternative to name field' },
              notes: { type: :string },
              currency: { type: :string, description: 'Currency code' },
              category_id: { type: :string, format: :uuid },
              merchant_id: { type: :string, format: :uuid },
              nature: { type: :string, enum: %w[income expense inflow outflow], description: 'Sign of the amount. Without amount, applies to the stored amount.' },
              tag_ids: {
                type: :array,
                items: { type: :string, format: :uuid },
                description: 'Array of tag IDs to assign. Omit to preserve existing tags; use [] to clear all tags. Setting tags, or clearing existing ones, locks them so rules leave them alone; [] on a transaction without tags does not.'
              },
              user_modified: user_modified_schema
            }
          }
        }
      }

      let(:body) do
        {
          transaction: {
            name: 'Updated grocery shopping',
            notes: 'Weekly groceries'
          }
        }
      end

      response '200', 'transaction updated' do
        schema '$ref' => '#/components/schemas/Transaction'

        run_test!
      end

      response '403', 'account is shared with you without permission to change this transaction' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { read_only_transaction.id }

        run_test!
      end

      response '404', 'transaction not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end

      response '422', "validation error - unknown nature, an amount or nature change on a transfer, malformed tag_ids, a tag, category or merchant id the family cannot use, " \
                      "or a change to the amount, date or nature of a vest's income or tax (a transaction with a vest_entry_id), which change only with the vest" do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        example 'application/json', :vest_part, {
          error: 'validation_failed',
          message: 'Transaction could not be updated',
          errors: [ 'This entry is part of a vest. Edit it from the vest instead.' ]
        }, "A vest's tax", 'PATCH with an amount on a transaction whose vest_entry_id is set.'

        let(:body) { { transaction: { tag_ids: [ SecureRandom.uuid ] } } }

        run_test!
      end
    end

    delete 'Delete a transaction' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      let(:id) { another_transaction.id }

      response '200', 'transaction deleted' do
        schema '$ref' => '#/components/schemas/DeleteResponse'

        run_test!
      end

      response '403', 'account is shared with you without full control' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { read_only_transaction.id }

        run_test!
      end

      response '404', 'transaction not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end

      response '422', "the transaction is split and a part is linked as a transfer (remove that transfer first), or it is a vest's income or tax " \
                      '(a transaction with a vest_entry_id), which is deleted only with its vest: DELETE /api/v1/trades/{id} on the vest' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        example 'application/json', :vest_part, {
          error: 'validation_failed',
          message: "This transaction is a tax on a vest. Remove its line on the vest's screen, or delete the vest."
        }, "A vest's tax", 'DELETE on a transaction whose vest_entry_id is set.'

        before do
          part = another_transaction.entry.split!([ { name: 'Principal', amount: 3 }, { name: 'Interest', amount: 2 } ]).first
          loan_account = Account.create!(family: family, name: 'Mortgage', balance: 100_000, currency: 'USD', accountable: Loan.create!)
          loan_entry = loan_account.entries.create!(name: 'Payment', date: part.date, amount: -3, currency: 'USD', entryable: Transaction.new)
          Transfer.create!(inflow_transaction: loan_entry.transaction, outflow_transaction: part.transaction, status: 'confirmed', amount: 3)
        end

        run_test!
      end
    end
  end
end
