# frozen_string_literal: true

require 'swagger_helper'

# Documentation only. Behavioral coverage lives in
# test/controllers/api/v1/refunds_controller_test.rb, per
# docs/llm-guides/api-endpoint-consistency.md.
RSpec.describe 'API V1 Transaction Refund', type: :request do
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
      email: 'api-refund-user@example.com',
      password: 'Password123!',
      password_confirmation: 'Password123!',
      preferences: { 'preview_features_enabled' => true }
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

  let!(:purchase) { create_transaction('Shoes', 100, 10.days.ago.to_date) }
  let!(:transaction) { create_transaction('Shoe shop refund', -40, 2.days.ago.to_date) }
  let(:transaction_id) { transaction.id }

  def create_transaction(name, amount, date)
    account.entries.create!(name: name, date: date, amount: amount, currency: 'USD', entryable: Transaction.new).transaction
  end

  path '/api/v1/transactions/{transaction_id}/refund' do
    parameter name: :transaction_id, in: :path, type: :string,
              description: 'Transaction ID of the refund, the money coming in.'

    post 'Link a refund to its purchase' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Marks money coming in as a refund, in full or in part, of an earlier purchase. The refund ' \
                  'then counts as neither income nor spending, takes the category of the purchase, and the ' \
                  'purchase counts at its net cost. A refund larger than what is left of the purchase is ' \
                  'refused only when both are in the same currency: one in another currency is linked even when ' \
                  'it comes to more at the exchange rate of its date, or when there is no rate to compare it at. ' \
                  'Requires write access to both accounts and Preview features enabled for the user.'
      consumes 'application/json'
      produces 'application/json'
      parameter name: :refund, in: :body, schema: { '$ref' => '#/components/schemas/RefundLinkRequest' }

      let(:refund) { { refund: { purchase_transaction_id: purchase.id } } }

      response '201', 'refund linked' do
        schema '$ref' => '#/components/schemas/Transaction'
        run_test!
      end

      response '403', 'no write access to one of the accounts, a read-only key, or Preview features are off' do
        before { user.update!(preferences: {}) }
        run_test!
      end

      response '404', 'transaction or purchase not found' do
        let(:refund) { { refund: { purchase_transaction_id: SecureRandom.uuid } } }
        run_test!
      end

      response '422', 'the pair cannot be linked: the refund is larger than what is left of the purchase in the same currency, ' \
                      'dated before it, already linked, or one side is a transfer, split, pending or excluded' do
        let!(:purchase) { create_transaction('Socks', 10, 10.days.ago.to_date) }
        run_test!
      end
    end

    delete 'Unlink a refund' do
      tags 'Transactions'
      security [ { apiKeyAuth: [] } ]
      description 'Removes the link. The transaction stays a refund and keeps its category, and lowers expenses on its own row. ' \
                  'PATCH the transaction with refund: false to count it as income again. Requires write access to both accounts.'
      produces 'application/json'

      response '200', 'refund unlinked' do
        schema '$ref' => '#/components/schemas/Transaction'
        before { Refund.link!(refund: transaction, purchase: purchase) }
        run_test!
      end

      response '404', 'transaction not found, or not linked as a refund' do
        run_test!
      end
    end
  end
end
