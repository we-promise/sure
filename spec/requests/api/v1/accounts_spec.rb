# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Accounts', type: :request do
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
    # Valid persisted API keys can only be read/read_write; this intentionally
    # bypasses validations to document the runtime insufficient-scope response.
    ApiKey.new(
      user: user,
      name: 'No Read Docs Key',
      key: key,
      display_key: key,
      scopes: %w[write],
      source: 'web'
    ).tap { |api_key| api_key.save!(validate: false) }
  end

  let(:'X-Api-Key') { api_key.plain_key }

  let!(:checking_account) do
    Account.create!(
      family: family,
      owner: user,
      name: 'Checking Account',
      balance: 1500.50,
      currency: 'USD',
      accountable: Depository.create!
    )
  end

  let!(:savings_account) do
    Account.create!(
      family: family,
      owner: user,
      name: 'Savings Account',
      balance: 10000.00,
      currency: 'USD',
      accountable: Depository.create!
    )
  end

  let!(:credit_card) do
    Account.create!(
      family: family,
      owner: user,
      name: 'Credit Card',
      balance: -500.00,
      currency: 'USD',
      accountable: CreditCard.create!
    )
  end

  path '/api/v1/accounts' do
    get 'List accounts' do
      tags 'Accounts'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'
      parameter name: :page, in: :query, type: :integer, required: false,
                description: 'Page number (default: 1)'
      parameter name: :per_page, in: :query, type: :integer, required: false, description: API_PER_PAGE_DESCRIPTION
      parameter name: :include_disabled, in: :query, type: :boolean, required: false,
                description: 'Include disabled accounts in the response: true or false (also 1 or 0, any case). Defaults to false; any other value returns 422.'

      response '200', 'accounts listed' do
        schema '$ref' => '#/components/schemas/AccountCollection'

        run_test!
      end

      response '200', 'accounts paginated' do
        schema '$ref' => '#/components/schemas/AccountCollection'

        let(:page) { 1 }
        let(:per_page) { 2 }

        run_test!
      end

      response '422', 'invalid include_disabled' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:include_disabled) { 'yes' }

        run_test!
      end
    end
  end

  path '/api/v1/accounts/{id}' do
    parameter name: :id, in: :path, required: true, description: 'Account ID',
              schema: { type: :string, format: :uuid }

    get 'Retrieve an account' do
      tags 'Accounts'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'
      parameter name: :include_disabled, in: :query, type: :boolean, required: false,
                description: 'Allow retrieving a disabled account: true or false (also 1 or 0, any case). Defaults to false; any other value returns 422.'

      let(:id) { checking_account.id }

      response '200', 'account retrieved' do
        schema '$ref' => '#/components/schemas/AccountDetail'

        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { checking_account.id }
        let(:'X-Api-Key') { nil }

        run_test!
      end

      response '403', 'insufficient scope' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { checking_account.id }
        let(:'X-Api-Key') { api_key_without_read_scope.plain_key }

        run_test!
      end

      response '404', 'account not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end

      response '422', 'invalid include_disabled' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:include_disabled) { 'yes' }

        run_test!
      end
    end

    patch 'Update an account' do
      tags 'Accounts'
      security [ { apiKeyAuth: [] } ]
      description 'Updates the account details the account form edits: name, institution, report exclusion and icon. ' \
                  'Balance, currency and account type are not changed through this endpoint. ' \
                  'Setting institution_domain fetches the institution\'s icon unless a logo is uploaded in the same request. ' \
                  'To upload a logo (PNG, JPEG, GIF, WebP or ICO, at most 1 MB), send the request as multipart/form-data with the file in account[logo]. ' \
                  'Edited fields are locked, so a provider sync does not overwrite them. Requires the read_write scope and full access to the account.'
      consumes 'application/json', 'multipart/form-data'
      produces 'application/json'

      account_fields = {
        name: { type: :string },
        institution_name: { type: :string, nullable: true },
        institution_domain: { type: :string, nullable: true, description: 'Host of the institution\'s website; a URL is reduced to its host.' },
        exclude_from_reports: { type: :boolean }
      }

      # Form fields are named individually, which is how Rails reads nested params.
      multipart_fields = account_fields.transform_keys { |field| "account[#{field}]" }.merge(
        'account[logo]' => { type: :string, format: :binary, description: 'PNG, JPEG, GIF, WebP or ICO, at most 1 MB.' }
      )
      # The endpoint rejects a request that sets none of the editable fields.
      any_field_required = ->(fields) { fields.keys.map { |field| { required: [ field.to_s ] } } }

      metadata[:operation][:requestBody] = {
        required: true,
        content: {
          'application/json' => {
            schema: {
              type: :object,
              required: %w[account],
              properties: {
                account: { type: :object, properties: account_fields, anyOf: any_field_required.call(account_fields) }
              }
            }
          },
          'multipart/form-data' => {
            schema: {
              type: :object,
              properties: multipart_fields,
              anyOf: any_field_required.call(multipart_fields)
            }
          }
        }
      }

      let(:id) { checking_account.id }

      parameter name: :body, in: :body, required: false

      let(:body) do
        {
          account: {
            name: 'Everyday Checking',
            institution_name: 'Example Bank',
            institution_domain: 'example.com'
          }
        }
      end

      response '200', 'account updated' do
        schema '$ref' => '#/components/schemas/AccountDetail'

        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { nil }

        run_test!
      end

      response '403', 'insufficient scope' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') do
          ApiKey.create!(
            user: user,
            name: 'Read Only Docs Key',
            key: ApiKey.generate_secure_key,
            scopes: %w[read],
            source: 'mobile'
          ).plain_key
        end

        run_test!
      end

      response '404', 'account not found' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:id) { SecureRandom.uuid }

        run_test!
      end

      response '422', 'validation failed' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) { { account: { name: '' } } }

        run_test!
      end
    end
  end

  path '/api/v1/accounts/{id}/logo' do
    parameter name: :id, in: :path, required: true, description: 'Account ID',
              schema: { type: :string, format: :uuid }
    parameter name: :v, in: :query, type: :string, required: false,
              description: 'Checksum from the account logo URL. When supplied, it must match the current logo.'

    get 'Download the stored account logo' do
      tags 'Accounts'
      security [ { apiKeyAuth: [] } ]
      produces(*Account::LOGO_CONTENT_TYPES)
      description 'Returns the stored image directly, never a storage redirect. It is at most 1 MB. ' \
                  'Requires read scope and access to the account. Cache privately; third-party logos remain external URLs.'

      let(:id) { checking_account.id }

      response '200', 'stored logo image' do
        # Binary responses must not be passed to rswag's JSON body validator.
        metadata[:response][:content] = Account::LOGO_CONTENT_TYPES.index_with do
          { schema: { type: :string, format: :binary } }
        end

        before do
          checking_account.logo.attach(io: File.open(Rails.root.join('test/fixtures/files/square-placeholder.png')), filename: 'logo.png', content_type: 'image/png')
        end

        run_test!
      end

      response '401', 'missing or invalid API credentials' do
        let(:'X-Api-Key') { nil }

        run_test!
      end

      response '403', 'read scope required' do
        let(:'X-Api-Key') { api_key_without_read_scope.plain_key }

        run_test!
      end

      response '404', 'account not accessible, logo missing, or checksum stale' do
        run_test!
      end

      response '429', 'API rate limit exceeded' do
        run_test! skip: 'Documentation only; rate limiting covered by Minitest'
      end
    end
  end
end
