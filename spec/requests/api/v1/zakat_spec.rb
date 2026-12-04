# frozen_string_literal: true

require "swagger_helper"
require_relative "../../../support/zakat_api_schemas"

RSpec.describe "API V1 Zakat", type: :request do
  let(:family) { Family.create!(name: "API Family", currency: "USD", locale: "en", date_format: "%m-%d-%Y") }
  let(:user) do
    family.users.create!(
      email: "zakat-api@example.com",
      password: "password123",
      password_confirmation: "password123",
      preferences: { "preview_features_enabled" => true }
    )
  end
  let(:api_key) do
    ApiKey.create!(user: user, name: "API Docs Key", key: ApiKey.generate_secure_key, scopes: %w[read], source: "web")
  end
  let(:"X-Api-Key") { api_key.plain_key }

  path "/api/v1/zakat" do
    get "Show zakat" do
      tags "Zakat"
      description "Zakat for the authenticated user, computed on request from account balances, metal prices and " \
                  "the user's madhab profile. Each line names the rule it applied. Preview feature."
      security [ { apiKeyAuth: [] } ]
      produces "application/json"
      parameter name: :as_of, in: :query, required: false, schema: { type: :string, format: :date },
                description: "Assess as of this date (default today; future dates are ignored)"
      parameter name: :madhab, in: :query, required: false,
                schema: { type: :string, enum: %w[hanafi maliki shafii hanbali contemporary] },
                description: "Preview another profile without saving it"
      parameter name: :detail, in: :query, required: false, schema: { type: :string, enum: %w[true false] },
                description: "Pass false to omit line items, events and the monthly breakdown"

      response "200", "zakat computed" do
        schema ZakatApiSchemas::RESULT
        run_test!
      end

      response "401", "unauthorized" do
        schema "$ref" => "#/components/schemas/ErrorResponse"
        let(:"X-Api-Key") { "invalid-key" }
        run_test!
      end

      response "403", "preview features disabled" do
        schema "$ref" => "#/components/schemas/ErrorResponse"
        let(:user) do
          family.users.create!(
            email: "zakat-disabled-api@example.com",
            password: "password123",
            password_confirmation: "password123",
            preferences: { "preview_features_enabled" => false }
          )
        end
        run_test!
      end
    end
  end

  path "/api/v1/zakat/lens" do
    get "Compare madhabs" do
      tags "Zakat"
      description "Runs the same records through every madhab profile and lists the rulings that differ."
      security [ { apiKeyAuth: [] } ]
      produces "application/json"
      parameter name: :as_of, in: :query, required: false, schema: { type: :string, format: :date }

      response "200", "lens computed" do
        schema ZakatApiSchemas::LENS
        run_test!
      end
    end
  end

  path "/api/v1/zakat/rules" do
    get "List zakat rules" do
      tags "Zakat"
      description "The rule catalog: every ruling the engine can apply, which schools hold it, and its sources."
      security [ { apiKeyAuth: [] } ]
      produces "application/json"

      response "200", "rules listed" do
        schema ZakatApiSchemas::RULES
        run_test!
      end
    end
  end
end
