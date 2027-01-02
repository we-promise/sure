# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Transaction Attachments', type: :request do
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
  let(:attachments) { [ Rack::Test::UploadedFile.new(Rails.root.join('test/fixtures/files/profile_image.png'), 'image/png') ] }

  path '/api/v1/transactions/{transaction_id}/attachments' do
    parameter name: :transaction_id, in: :path, required: true, schema: { type: :string, format: :uuid }

    post 'Attach files to an existing transaction' do
      tags 'Transactions'
      description 'Requires write access to the API, and owner, full_control or read_write account access. ' \
                  'Repeat attachments[] for up to 20 JPEG, PNG, GIF, WebP or PDF files, each up to 10 MB (10,485,760 bytes). ' \
                  'A transaction can hold 10 files after the API removes duplicates. An invalid batch adds nothing. ' \
                  'Retries reuse identical contents from this endpoint on the same transaction, even after a filename change. Older files without a stored SHA-256 digest do not match. ' \
                  'The response lists each distinct requested file once in request order.'
      security [ { apiKeyAuth: [] }, { oauth2: %w[read_write] } ]
      consumes 'multipart/form-data'
      produces 'application/json'
      parameter name: :attachments, in: :formData, required: true,
                schema: {
                  type: :object, required: [ 'attachments[]' ],
                  properties: {
                    'attachments[]' => { type: :array, minItems: 1, maxItems: 20, items: { type: :string, format: :binary } }
                  }
                }

      response '200', 'Files attached or already present' do
        schema type: :object, required: %w[attachments], properties: {
          attachments: { type: :array, items: { '$ref' => '#/components/schemas/TransactionAttachmentMetadata' } }
        }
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

      response '422', 'Missing, empty, unsupported or oversized file, or too many attachments' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:attachments) { [ Rack::Test::UploadedFile.new(Rails.root.join('test/fixtures/files/test.txt'), 'text/plain') ] }
        run_test!
      end
    end
  end

  path '/api/v1/transactions/{transaction_id}/attachments/{id}' do
    parameter name: :transaction_id, in: :path, required: true, schema: { type: :string, format: :uuid }
    parameter name: :id, in: :path, required: true, schema: { type: :string, format: :uuid }
    let(:id) { SecureRandom.uuid }

    delete 'Remove a transaction attachment' do
      tags 'Transactions'
      description 'Requires write access to the API, and owner or full_control account access. A repeat delete returns 404.'
      security [ { apiKeyAuth: [] }, { oauth2: %w[read_write] } ]
      produces 'application/json'

      response '204', 'Attachment removed' do
        let(:id) do
          transaction.attachments.attach(io: StringIO.new('%PDF-1.4'), filename: 'receipt.pdf', content_type: 'application/pdf')
          transaction.attachments.first.id
        end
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

      response '404', 'Transaction inaccessible or attachment missing from this transaction' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        run_test!
      end
    end
  end
end
