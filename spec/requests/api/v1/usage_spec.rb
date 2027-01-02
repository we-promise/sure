# frozen_string_literal: true

require 'swagger_helper'

RSpec.describe 'API V1 Usage', type: :request do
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

  path '/api/v1/usage' do
    get 'Show API key usage' do
      tags 'Usage'
      description 'Returns the scopes, expiration and rate limit of the API key making the request. ' \
                  'Any valid API key can call it, whatever its scopes.'
      security [ { apiKeyAuth: [] } ]
      produces 'application/json'

      response '200', 'usage returned' do
        schema '$ref' => '#/components/schemas/ApiKeyUsage'

        run_test!
      end

      response '401', 'unauthorized' do
        schema '$ref' => '#/components/schemas/ErrorResponse'

        let(:'X-Api-Key') { 'invalid-key' }

        run_test!
      end
    end
  end
end
