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

  path '/api/v1/accounts' do
    post 'Create an account' do
      tags 'Accounts'
      security [ { apiKeyAuth: [] } ]
      consumes 'application/json'
      produces 'application/json'
      description 'Creates an account owned by the API key\'s user and records its opening balance. ' \
                  'Requires the read_write scope. For a loan, send `accountable_attributes.initial_balance` ' \
                  '(original principal) and `start_date` to anchor the opening balance on the day it was drawn; ' \
                  '`balance` is the current amount owed. Send each value as the type its field has: text as a string, ' \
                  'numbers as numbers or numeric strings, dates as `YYYY-MM-DD` and flags as true or false. ' \
                  'A value of the wrong type, or a number with more decimal places than the field keeps, is rejected with a ' \
                  '422 instead of being converted or rounded; null or an empty string means the field was not sent. ' \
                  'JSON numbers are read exactly as written. A field the account type does not take is rejected, as are numbers outside the bounds the web form allows (for example a loan term over 1,200 months).'
      parameter name: :body, in: :body, required: true, schema: {
        type: :object,
        properties: {
          account: {
            type: :object,
            properties: {
              name: { type: :string, description: 'Account name (required)' },
              accountable_type: {
                type: :string,
                enum: Accountable::TYPES.map(&:underscore) + Accountable::TYPES,
                description: 'Account type (required). CamelCase names such as CreditCard are also accepted.'
              },
              balance: {
                oneOf: [ { type: :number }, { type: :string } ],
                description: 'Current balance (required), as a number or a numeric string. For liabilities, the amount owed.'
              },
              currency: { type: :string, nullable: true, description: 'ISO 4217 code. Defaults to the family currency.' },
              subtype: { type: :string, nullable: true, description: 'Account subtype. Must be one of the subtypes of the accountable_type, otherwise the request is rejected.' },
              opening_balance_date: {
                type: :string, format: :date, nullable: true,
                description: 'Date of the opening balance. Defaults to two years ago; a loan\'s start_date takes precedence.'
              },
              institution_name: { type: :string, nullable: true },
              institution_domain: { type: :string, nullable: true },
              notes: { type: :string, nullable: true },
              exclude_from_reports: { type: :boolean, nullable: true },
              accountable_attributes: {
                type: :object, nullable: true,
                description: 'Type-specific attributes, the same ones the web form accepts (for a loan: ' \
                             'initial_balance, start_date, interest_rate, rate_type, term_months, ...). ' \
                             'Must be an object. A `subtype` here must match the one on the account, if both are sent.',
                additionalProperties: true
              }
            },
            required: %w[name accountable_type balance]
          }
        },
        required: %w[account]
      }

      let(:body) do
        {
          account: {
            name: 'Car Lease',
            accountable_type: 'loan',
            balance: 48_000.00,
            currency: 'USD',
            accountable_attributes: {
              initial_balance: 51_000.00,
              start_date: '2026-06-03',
              interest_rate: 6.5,
              rate_type: 'fixed',
              term_months: 36
            }
          }
        }
      end

      response '201', 'account created' do
        schema '$ref' => '#/components/schemas/AccountDetail'

        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { nil }

        run_test!
      end

      response '400', 'missing account parameter' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) { {} }

        run_test!
      end

      response '403', 'insufficient scope, or the key belongs to a guest' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { api_key_without_read_scope.plain_key }

        run_test!
      end

      response '422', 'validation error' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:body) { { account: { name: 'No type', balance: 1 } } }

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
end
