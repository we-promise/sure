# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Transaction Attachment Links', type: :request do
  let(:family) { Family.create!(name: 'API Family', currency: 'USD', locale: 'en', date_format: '%m-%d-%Y') }
  let(:user) { family.users.create!(email: 'api-user@example.com', password: 'Password123!', password_confirmation: 'Password123!') }
  let(:scope) { 'read_write' }
  let(:api_key) do
    key = ApiKey.generate_secure_key
    ApiKey.create!(user: user, name: 'API Docs Key', key: key, scopes: [ scope ], source: 'web')
  end
  let(:'X-Api-Key') { api_key.plain_key }
  let(:account) { Account.create!(family: family, owner: user, name: 'Checking', balance: 100, currency: 'USD', accountable: Depository.new) }
  let(:transaction) do
    account.entries.create!(name: 'Lunch', amount: 10, currency: 'USD', date: Date.current, entryable: Transaction.new).transaction
  end
  let(:transaction_id) { transaction.id }
  let(:body) { { url: 'https://docs.example.com/documents/42', title: 'Invoice 42' } }

  path '/api/v1/transactions/{transaction_id}/attachment_links' do
    parameter name: :transaction_id, in: :path, required: true, schema: { type: :string, format: :uuid }

    post 'Attach a link to an existing transaction' do
      tags 'Transactions'
      description 'For a receipt kept outside Sure, such as in a document archive. Sure stores the address and never requests it. ' \
                  'Requires read_write scope and owner, full_control or read_write account access. ' \
                  'A transaction can hold 10 links, counted apart from files. ' \
                  'Sending an address the transaction already has returns the existing link unchanged.'
      security [ { apiKeyAuth: [] }, { oauth2: %w[read_write] } ]
      consumes 'application/json'
      produces 'application/json'
      parameter name: :body, in: :body, required: true, schema: {
        type: :object, required: %w[url],
        properties: {
          url: { type: :string, format: :uri, maxLength: 2048, description: 'Full http or https address' },
          title: { type: :string, maxLength: 255, nullable: true }
        }
      }

      response '200', 'Link attached or already present' do
        schema '$ref' => '#/components/schemas/TransactionAttachmentLink'
        run_test!
      end

      response '401', 'Missing or invalid credentials' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:'X-Api-Key') { '' }
        run_test!
      end

      response '403', 'Insufficient scope or account permission' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:scope) { 'read' }
        run_test!
      end

      response '404', 'Transaction missing or inaccessible' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:transaction_id) { SecureRandom.uuid }
        run_test!
      end

      response '422', 'Missing or unsupported address, title too long, or too many links' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { url: 'documents/42' } }
        run_test!
      end
    end
  end

  path '/api/v1/transactions/{transaction_id}/attachment_links/{id}' do
    parameter name: :transaction_id, in: :path, required: true, schema: { type: :string, format: :uuid }
    parameter name: :id, in: :path, required: true, schema: { type: :string, format: :uuid }
    let(:id) { SecureRandom.uuid }

    delete 'Remove a link from a transaction' do
      tags 'Transactions'
      description 'Removes the link only; the document it points to is untouched. Requires read_write scope and owner or full_control account access. A repeat delete returns 404.'
      security [ { apiKeyAuth: [] }, { oauth2: %w[read_write] } ]
      produces 'application/json'

      response '204', 'Link removed' do
        let(:id) { transaction.attach_link(url: 'https://docs.example.com/documents/42').id }
        run_test!
      end

      response '401', 'Missing or invalid credentials' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:'X-Api-Key') { '' }
        run_test!
      end

      response '403', 'Insufficient scope or account permission' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:scope) { 'read' }
        run_test!
      end

      response '404', 'Transaction inaccessible or link missing from this transaction' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        run_test!
      end
    end
  end
end
