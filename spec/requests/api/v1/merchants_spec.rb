# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Merchants', type: :request do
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

  let!(:family_merchant) { family.merchants.create!(name: 'Coffee Shop') }

  path '/api/v1/merchants' do
    get 'List merchants' do
      parameter name: :'X-Sure-Client', in: :header, required: false,
                description: 'Optional client category for daily installation telemetry. Also supported on other authenticated API v1 endpoints; not authentication.',
                schema: { type: :string, enum: %w[sure_cli flutter_android flutter_ios swift_mobile other unknown] }
      tags 'Merchants'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      response '200', 'merchants listed' do
        schema type: :array, items: { '$ref' => '#/components/schemas/MerchantDetail' }

        run_test!
      end
    end

    post 'Create a merchant or import merchants from CSV' do
      tags 'Merchants'
      description 'Send a JSON `merchant` object to create one family merchant (201 with ' \
                  'MerchantDetail; 422 if the name is taken or the color is not a hex color; ' \
                  '400 if the object is empty or malformed). Or upload a CSV `file` as ' \
                  'multipart/form-data to import several (201 with MerchantImportResult). ' \
                  'If both are sent, the file is imported; if neither is, 422 missing_file.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json', 'multipart/form-data'
      produces 'application/json'
      metadata[:operation][:requestBody] = {
        required: true,
        content: {
          'application/json' => {
            schema: {
              type: :object,
              required: %w[merchant],
              properties: {
                merchant: {
                  type: :object,
                  required: %w[name],
                  properties: {
                    name: { type: :string },
                    color: { type: :string, description: 'Hex color such as #4da568; assigned if omitted or blank' },
                    website_url: { type: :string }
                  }
                }
              }
            }
          },
          'multipart/form-data' => {
            schema: {
              type: :object,
              required: %w[file],
              properties: {
                file: {
                  type: :string,
                  format: :binary,
                  description: 'CSV file with columns: name* (required), color, website_url'
                }
              }
            }
          }
        }
      }

      parameter name: :body, in: :body, required: false

      let(:body) { { merchant: { name: 'Corner Cafe', color: '#4da568', website_url: 'cornercafe.example' } } }

      response '201', 'merchant created (JSON) or merchants imported (CSV)' do
        schema oneOf: [
          { '$ref' => '#/components/schemas/MerchantDetail' },
          { '$ref' => '#/components/schemas/MerchantImportResult' }
        ]

        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:'X-Api-Key') { nil }
        run_test!
      end

      response '400', 'merchant object empty or malformed, or a field that is not a string' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { merchant: 'Corner Cafe' } }
        run_test!
      end

      response '403', 'guest users cannot create or import merchants' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:user) do
          family.users.create!(
            email: 'api-guest@example.com',
            password: 'Password123!',
            password_confirmation: 'Password123!',
            role: 'guest'
          )
        end

        run_test!
      end

      response '422', 'name taken, invalid color, or missing/invalid CSV' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { merchant: { name: 'Coffee Shop' } } }
        run_test!
      end
    end
  end

  path '/api/v1/merchants/{id}' do
    parameter name: :id, in: :path, type: :string, required: true, description: 'Merchant ID'

    get 'Retrieve a merchant' do
      tags 'Merchants'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      response '200', 'merchant retrieved' do
        schema '$ref' => '#/components/schemas/MerchantDetail'

        let(:id) { family_merchant.id }

        run_test!
      end

      response '404', 'merchant not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end
    end

    patch 'Update a merchant' do
      tags 'Merchants'
      description 'Updates a family merchant in place. Renaming a provider (synced) merchant, ' \
                  'or changing its website, moves your transactions to a family merchant of ' \
                  'that name (reusing one you already have, with any color or website sent ' \
                  'applied to it) and the response describes it. Your recurring series on the ' \
                  'provider merchant move along, so bills keep matching; if one collides with a ' \
                  "series the family merchant already has, nothing changes (422 recurring_series_conflict). " \
                  'That needs permission to change merchants in every account whose transactions ' \
                  'use it, and write access to accounts with its series (403 otherwise). Other ' \
                  'changes, such as color, leave a provider merchant as is, as in the web UI.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        properties: {
          merchant: {
            type: :object,
            properties: {
              name: { type: :string },
              color: { type: :string, description: 'Hex color such as #4da568; blank is ignored' },
              website_url: { type: :string, description: 'Blank clears it' }
            }
          }
        },
        required: %w[merchant]
      }

      let(:id) { family_merchant.id }
      let(:body) { { merchant: { name: 'Corner Coffee', color: '#4da568' } } }

      response '200', 'merchant updated' do
        schema '$ref' => '#/components/schemas/MerchantDetail'
        run_test!
      end

      response '404', 'merchant not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:id) { SecureRandom.uuid }
        run_test!
      end

      response '400', 'merchant object missing or malformed, or a field that is not a string' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { merchant: 'Corner Coffee' } }
        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:'X-Api-Key') { nil }
        run_test!
      end

      response '403', "guest user, or the merchant is used in accounts the caller can't change" do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:user) do
          family.users.create!(
            email: 'api-guest@example.com',
            password: 'password123',
            password_confirmation: 'password123',
            role: 'guest'
          )
        end
        run_test!
      end

      response '422', 'validation failed (blank or taken name, invalid color) or a recurring series conflict' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { merchant: { name: '' } } }
        run_test!
      end
    end

    delete 'Delete a merchant' do
      tags 'Merchants'
      description 'Deletes a family merchant, clears it from transactions and deletes its ' \
                  'recurring transaction series. A provider (synced) merchant is shared across ' \
                  "families, so it is only unlinked from your family's transactions. Either way, " \
                  'the caller needs permission to change merchants in every account whose ' \
                  'transactions use it, and write access to accounts with its recurring series ' \
                  '(403 otherwise).'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      let(:id) { family_merchant.id }

      response '204', 'merchant deleted or unlinked' do
        run_test!
      end

      response '404', 'merchant not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:id) { SecureRandom.uuid }
        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:'X-Api-Key') { nil }
        run_test!
      end

      response '403', "guest user, or the merchant is used in accounts the caller can't change" do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:user) do
          family.users.create!(
            email: 'api-guest@example.com',
            password: 'password123',
            password_confirmation: 'password123',
            role: 'guest'
          )
        end
        run_test!
      end
    end
  end

  path '/api/v1/merchants/merge' do
    post 'Merge merchants' do
      tags 'Merchants'
      description "Moves the sources' transactions, recurring series and rule references " \
                  '(including split rules) to the target. Source family merchants are deleted; ' \
                  'source provider merchants are kept for other families. The target is ignored ' \
                  'if listed as a source. Needs permission to change merchants in every account ' \
                  "the sources are used in (403 otherwise). If the target already has a recurring " \
                  'series matching one being moved, nothing changes (422 recurring_series_conflict). ' \
                  'Rule splits can only name your own merchants, so a merge into a provider merchant ' \
                  'is refused while a rule splits to a source (422 split_rule_conflict). Changing ' \
                  'recurring series needs write access to their accounts.'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'

      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        properties: {
          target_id: { type: :string, format: :uuid },
          source_ids: { type: :array, items: { type: :string, format: :uuid } }
        },
        required: %w[target_id source_ids]
      }

      let!(:duplicate_merchant) { family.merchants.create!(name: 'Coffee Shop Inc') }
      let(:body) { { target_id: family_merchant.id, source_ids: [ duplicate_merchant.id ] } }

      response '200', 'merchants merged' do
        schema '$ref' => '#/components/schemas/MerchantMergeResult'
        run_test!
      end

      response '404', 'target merchant not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { target_id: SecureRandom.uuid, source_ids: [ duplicate_merchant.id ] } }
        run_test!
      end

      response '400', 'target_id is not a single id, or source_ids is not a list of ids' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { target_id: [ family_merchant.id, duplicate_merchant.id ], source_ids: [ duplicate_merchant.id ] } }
        run_test!
      end

      response '422', 'no usable source merchants, or a recurring series or split rule conflict' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:body) { { target_id: family_merchant.id, source_ids: [] } }
        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:'X-Api-Key') { nil }
        run_test!
      end

      response '403', "guest user, or the merchant is used in accounts the caller can't change" do
        schema '$ref' => '#/components/schemas/ErrorResponse'
        let(:user) do
          family.users.create!(
            email: 'api-guest@example.com',
            password: 'password123',
            password_confirmation: 'password123',
            role: 'guest'
          )
        end
        run_test!
      end
    end
  end

  path '/api/v1/merchants/{id}/logo' do
    parameter name: :id, in: :path, type: :string, required: true, description: 'Visible merchant ID'
    parameter name: :v, in: :query, type: :string, required: false, description: 'Blob checksum for stable cache identity'
    let(:id) { family_merchant.id }

    get 'Download the uploaded merchant logo' do
      tags 'Merchants'
      security [ { apiKeyAuth: [] } ]
      produces 'image/webp'
      description 'Requires read scope and merchant visibility. Returns the small WebP directly, never a storage redirect. Cache privately; third-party logos remain external URLs.'

      response '200', 'uploaded logo image' do
        # Binary responses must not be passed to rswag's JSON body validator.
        metadata[:response][:content] = {
          'image/webp' => { schema: { type: :string, format: :binary } }
        }
        before do
          family_merchant.logo.attach(io: File.open(Rails.root.join('test/fixtures/files/profile_image.png')), filename: 'logo.png', content_type: 'image/png')
        end
        run_test!
      end
      response '401', 'missing or invalid API credentials' do
        let(:'X-Api-Key') { nil }
        run_test!
      end
      response '403', 'read scope required' do
        before { api_key.update_column(:scopes, []) }
        run_test!
      end
      response '404', 'merchant not visible or uploaded logo absent' do
        run_test!
      end
      response '429', 'API rate limit exceeded' do
        run_test! skip: 'Documentation only; rate limiting covered by Minitest'
      end
    end
  end
end
