# frozen_string_literal: true

require 'swagger_helper'

# Documentation only. Behavioral coverage lives in
# test/controllers/api/v1/splits_controller_test.rb, per
# docs/llm-guides/api-endpoint-consistency.md.
RSpec.describe 'API V1 Transaction Split', type: :request do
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
      email: 'api-split-user@example.com',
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

  let!(:transaction) do
    entry = account.entries.create!(
      name: 'Marketplace order',
      date: Date.current,
      amount: 100,
      currency: 'USD',
      entryable: Transaction.new
    )
    entry.transaction
  end

  let(:transaction_id) { transaction.id }

  let(:loan_account) do
    Account.create!(
      family: family,
      name: 'Mortgage',
      balance: 100_000,
      currency: 'USD',
      accountable: Loan.create!
    )
  end

  # Splits the transaction and links its first part to a loan as a payment.
  def split_with_transferred_part
    part = transaction.entry.split!([ { name: 'Principal', amount: 60 }, { name: 'Interest', amount: 40 } ]).first
    loan_entry = loan_account.entries.create!(
      name: 'Payment',
      date: Date.current,
      amount: -60,
      currency: 'USD',
      entryable: Transaction.new
    )
    Transfer.create!(inflow_transaction: loan_entry.transaction, outflow_transaction: part.transaction, status: 'confirmed', amount: 60)
  end

  let(:split_payload) do
    {
      split: {
        splits: [
          { name: 'Groceries portion', amount: '60.0', notes: 'Organic produce and milk' },
          { name: 'Household portion', amount: '40.0' }
        ]
      }
    }
  end

  path '/api/v1/transactions/{transaction_id}/split' do
    parameter name: :transaction_id, in: :path, type: :string,
              description: 'Transaction ID. A split child resolves to its parent.'

    post 'Split a transaction' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Splits a transaction into child transactions. The child amounts must sum ' \
                  'exactly to the parent amount, using the same sign convention the ' \
                  'transaction endpoints return. The parent becomes excluded from totals. ' \
                  'A category_id, or a merchant_id other than the parent\'s, is locked on ' \
                  'the child: automatic rule runs leave it alone, but applying rules by hand ' \
                  'can still change it.'
      consumes 'application/json'
      produces 'application/json'
      parameter name: :split, in: :body, schema: { '$ref' => '#/components/schemas/SplitRequest' }

      let(:split) { split_payload }

      response '201', 'transaction split' do
        schema '$ref' => '#/components/schemas/Split'
        run_test!
      end

      response '422', 'amounts do not sum to the parent, or the transaction cannot be split' do
        let(:split) { { split: { splits: [ { name: 'Too small', amount: '1.0' } ] } } }
        run_test!
      end
    end

    get 'Retrieve a transaction split' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Returns the child transactions of a split.'
      produces 'application/json'

      response '200', 'split returned' do
        schema '$ref' => '#/components/schemas/Split'
        before { transaction.entry.split!([ { name: 'A', amount: 60 }, { name: 'B', amount: 40 } ]) }
        run_test!
      end

      response '404', 'transaction is not split' do
        run_test!
      end
    end

    patch 'Replace a transaction split' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Replaces the children of an existing split. The previous children are ' \
                  'destroyed, so anything set on them afterwards is not carried over. Send ' \
                  'each child in full, including its notes, merchant_id and tag_ids. A child without a ' \
                  'merchant_id takes the parent\'s merchant. A category_id, or a merchant_id ' \
                  'other than the parent\'s, is locked on the child: automatic rule runs ' \
                  'leave it alone, but applying rules by hand can still change it.'
      consumes 'application/json'
      produces 'application/json'
      parameter name: :split, in: :body, schema: { '$ref' => '#/components/schemas/SplitRequest' }

      let(:split) { split_payload }

      response '200', 'split replaced' do
        schema '$ref' => '#/components/schemas/Split'
        before { transaction.entry.split!([ { name: 'A', amount: 70 }, { name: 'B', amount: 30 } ]) }
        run_test!
      end

      response '422', 'a part of the split is linked as a transfer; remove that transfer first' do
        before { split_with_transferred_part }
        run_test!
      end
    end

    delete 'Remove a transaction split' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Removes the children and restores the parent transaction.'

      response '204', 'split removed' do
        before { transaction.entry.split!([ { name: 'A', amount: 60 }, { name: 'B', amount: 40 } ]) }
        run_test!
      end

      response '422', 'a part of the split is linked as a transfer; remove that transfer first' do
        before { split_with_transferred_part }
        run_test!
      end

      response '404', 'transaction is not split' do
        run_test!
      end
    end
  end
end
