# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Transfers', type: :request do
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

  let(:api_key_without_read_scope) do
    key = ApiKey.generate_secure_key
    ApiKey.new(
      user: user,
      name: 'No Read Docs Key',
      key: key,
      display_key: key,
      scopes: [],
      source: 'mobile'
    ).tap { |api_key| api_key.save!(validate: false) }
  end

  let(:'X-Api-Key') { api_key.plain_key }
  let(:checking) { family.accounts.create!(owner: user, name: 'Checking', balance: 1000, currency: 'USD', accountable: Depository.create!) }
  let(:savings) { family.accounts.create!(owner: user, name: 'Savings', balance: 2500, currency: 'USD', accountable: Depository.create!) }
  let!(:outflow_entry) do
    checking.entries.create!(
      date: Date.current,
      amount: 100,
      name: 'Transfer to savings',
      currency: 'USD',
      entryable: Transaction.new(kind: 'funds_movement')
    )
  end
  let!(:inflow_entry) do
    savings.entries.create!(
      date: Date.current,
      amount: -100,
      name: 'Transfer from checking',
      currency: 'USD',
      entryable: Transaction.new(kind: 'funds_movement')
    )
  end
  let!(:transfer) do
    Transfer.create!(
      outflow_transaction: outflow_entry.entryable,
      inflow_transaction: inflow_entry.entryable,
      status: 'confirmed',
      notes: 'Confirmed by user'
    )
  end

  # An account another family member shares with the caller read-only.
  let(:read_only_account) do
    owner = family.users.create!(
      email: 'api-owner@example.com',
      password: 'Password123!',
      password_confirmation: 'Password123!'
    )
    family.accounts.create!(owner: owner, name: 'Shared Checking', balance: 1000, currency: 'USD', accountable: Depository.create!).tap do |account|
      account.account_shares.create!(user: user, permission: 'read_only', include_in_finances: true)
    end
  end

  path '/api/v1/transfers' do
    get 'List transfers' do
      tags 'Transfers'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'
      parameter name: :page, in: :query, type: :integer, required: false,
                description: 'Page number (default: 1)'
      parameter name: :per_page, in: :query, type: :integer, required: false, description: API_PER_PAGE_DESCRIPTION
      parameter name: :status, in: :query, required: false,
                schema: { type: :string, enum: %w[pending confirmed] },
                description: 'Filter by transfer status'
      parameter name: :account_id, in: :query, required: false,
                schema: { type: :string, format: :uuid },
                description: 'Filter transfers involving this account'
      parameter name: :start_date, in: :query, required: false,
                schema: { type: :string, format: :date },
                description: 'Filter transfers from this date'
      parameter name: :end_date, in: :query, required: false,
                schema: { type: :string, format: :date },
                description: 'Filter transfers until this date'

      response '200', 'transfers listed' do
        schema '$ref' => '#/components/schemas/TransferDecisionCollection'

        # Without it rswag sends `status=` (the integration session's own
        # #status is nil), which the API rejects as an empty filter.
        let(:status) { 'confirmed' }

        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { nil }

        run_test!
      end

      response '403', 'insufficient scope' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { api_key_without_read_scope.plain_key }

        run_test!
      end

      response '422', 'invalid filter' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:status) { 'settled' }

        run_test!
      end
    end
  end

  path '/api/v1/transfers/{id}' do
    parameter name: :id, in: :path, type: :string, required: true, description: 'Transfer ID'

    get 'Retrieve a transfer' do
      tags 'Transfers'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      let(:id) { transfer.id }

      response '200', 'transfer retrieved' do
        schema '$ref' => '#/components/schemas/TransferDecision'

        run_test! do |response|
          body = JSON.parse(response.body)
          expect(body['source_fee_amount']).to eq '0.0'
          expect(body['destination_fee_amount']).to eq '0.0'
          expect(body).to have_key('source_fee_currency')
          expect(body).to have_key('destination_fee_currency')
        end
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { nil }

        run_test!
      end

      response '403', 'insufficient scope' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { api_key_without_read_scope.plain_key }

        run_test!
      end

      response '404', 'transfer not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end
    end

    delete 'Unlink a transfer' do
      tags 'Transfers'
      description 'Unlinks the transfer. Both transactions stay. For a confirmed transfer their transfer kinds reset to ' \
                  'standard; a pending match never changed them. Unless reject is false, the pair is also recorded as a rejected transfer so auto-matching does not suggest it again. ' \
                  'Both transactions must be in accounts the caller can write to; a transfer the caller can see but not ' \
                  'change is a 403.'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      parameter name: :reject, in: :query, type: :boolean, required: false,
                description: 'Record the pair as rejected (default true)'

      let(:id) { transfer.id }

      response '204', 'transfer unlinked' do
        run_test!
      end

      response '403', 'a leg is in an account shared with you without full control' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) do
          shared_outflow = read_only_account.entries.create!(date: Date.current, amount: 30, name: 'Out', currency: 'USD',
                                                             entryable: Transaction.new)
          own_inflow = savings.entries.create!(date: Date.current, amount: -30, name: 'In', currency: 'USD', entryable: Transaction.new)
          Transfer.create!(outflow_transaction: shared_outflow.transaction, inflow_transaction: own_inflow.transaction, status: 'confirmed').id
        end

        run_test!
      end

      response '404', 'transfer not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end
    end
  end

  path '/api/v1/transfers/match' do
    post 'Mark a transaction as a transfer' do
      tags 'Transfers'
      description 'Links a transaction to an existing transaction (counterpart_transaction_id), or books the other side ' \
                  'in an account (target_account_id), as the web "Match transfer" form does. A pending auto-match of the ' \
                  'same pair is confirmed. Both sides must be in accounts the caller can write to; a transaction or account ' \
                  'the caller can see but not change is a 403. Transactions in hidden accounts are not found.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      let!(:loose_outflow) do
        checking.entries.create!(date: Date.current, amount: 40, name: 'To savings', currency: 'USD', entryable: Transaction.new)
      end
      let!(:loose_inflow) do
        savings.entries.create!(date: Date.current, amount: -40, name: 'From checking', currency: 'USD', entryable: Transaction.new)
      end

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        required: %w[transaction_id],
        properties: {
          transaction_id: { type: :string, format: :uuid, description: 'Transaction to mark as a transfer' },
          counterpart_transaction_id: { type: :string, format: :uuid, description: 'Existing transaction on the other side. Pass this or target_account_id.' },
          target_account_id: { type: :string, format: :uuid, description: 'Account to book the other side in. Pass this or counterpart_transaction_id.' }
        }
      }

      let(:body) { { transaction_id: loose_outflow.entryable.id, counterpart_transaction_id: loose_inflow.entryable.id } }

      response '201', 'transfer created' do
        schema '$ref' => '#/components/schemas/TransferDecision'

        run_test!
      end

      response '200', 'the pair was already a transfer (a pending auto-match is confirmed)' do
        schema '$ref' => '#/components/schemas/TransferDecision'

        let(:body) { { transaction_id: outflow_entry.entryable.id, counterpart_transaction_id: inflow_entry.entryable.id } }

        run_test!
      end

      response '403', 'a transaction or the target account is shared with you without full control' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) { { transaction_id: loose_outflow.entryable.id, target_account_id: read_only_account.id } }

        run_test!
      end

      response '404', 'transaction or account not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) { { transaction_id: SecureRandom.uuid, target_account_id: savings.id } }

        run_test!
      end

      response '422', 'the transactions cannot form a transfer, one is already linked, or both or neither of counterpart_transaction_id and target_account_id were passed' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) { { transaction_id: loose_outflow.entryable.id } }

        run_test!
      end
    end
  end
end
