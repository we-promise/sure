# frozen_string_literal: true

# OpenAPI schemas for the zakat endpoints, kept beside their spec instead of
# in spec/swagger_helper.rb so that original file stays unchanged. They are
# the schemas the edited project declared in swagger_helper, used inline.
module ZakatApiSchemas
  RESULT = {
            type: :object,
            description: 'Zakat computed on request from balances for one madhab profile. Amounts are in `currency`.',
            required: %w[currency as_of status madhab zakatable_wealth rate zakat_due outstanding projected_zakat warnings],
            properties: {
              currency: { type: :string },
              as_of: { type: :string, format: :date },
              status: { type: :string, enum: %w[no_accounts no_prices below_nisab hawl_in_progress due paid] },
              madhab: { type: :string, enum: %w[hanafi maliki shafii hanbali contemporary] },
              madhab_label: { type: :string },
              assessment_date: { type: :string, format: :date, nullable: true },
              zakatable_wealth: { type: :number },
              gross_assets: { type: :number },
              deductions: { type: :number },
              rate: { type: :number, description: '0.025 on a lunar year, 0.025775 on a solar year' },
              nisab: {
                type: :object, nullable: true,
                properties: {
                  value: { type: :number }, metal: { type: :string }, grams: { type: :number },
                  price_per_gram: { type: :number }, source: { type: :string },
                  priced_on: { type: :string, format: :date }, stale: { type: :boolean }
                }
              },
              zakat_due: { type: :number },
              paid_toward_due: { type: :number },
              outstanding: { type: :number },
              projected_zakat: { type: :number },
              paid_in_current_hawl: { type: :number },
              current_hawl: { type: :object, nullable: true },
              last_completed_hawl: { type: :object, nullable: true },
              days_until_due: { type: :integer, nullable: true },
              missed_years: { type: :array, items: { type: :object } },
              history_starts_on: { type: :string, format: :date, nullable: true },
              syncing: { type: :boolean },
              warnings: { type: :array, items: { type: :object } },
              profile: { type: :object },
              line_items: {
                type: :array,
                items: {
                  type: :object,
                  properties: {
                    account_id: { type: :string, format: :uuid },
                    account_name: { type: :string },
                    treatment: { type: :string },
                    rule_id: { type: :string },
                    rule_title: { type: :string },
                    value: { type: :number, nullable: true },
                    weight: { type: :number },
                    ownership: { type: :number },
                    zakatable: { type: :number },
                    zakat: { type: :number },
                    warnings: { type: :array, items: { type: :object } }
                  }
                }
              },
              events: { type: :array, items: { type: :object } },
              monthly: { type: :array, items: { type: :object } },
              in_kind: {
                type: :object,
                properties: {
                  harvests: { type: :array, items: { type: :object } },
                  herds: { type: :array, items: { type: :object } }
                }
              }
            }
          }.freeze

  LENS = {
            type: :object,
            required: %w[currency spread columns differences],
            properties: {
              currency: { type: :string },
              spread: { type: :number, description: 'Largest minus smallest headline amount across the profiles' },
              columns: {
                type: :array,
                items: {
                  type: :object,
                  properties: {
                    madhab: { type: :string }, label: { type: :string },
                    result: RESULT
                  }
                }
              },
              differences: { type: :array, items: { type: :object } }
            }
          }.freeze

  RULES = {
            type: :object,
            required: %w[topics profiles contested_topics],
            properties: {
              topics: {
                type: :array,
                items: {
                  type: :object,
                  properties: {
                    topic: { type: :string },
                    label: { type: :string },
                    options: {
                      type: :array,
                      items: {
                        type: :object,
                        properties: {
                          id: { type: :string }, topic: { type: :string }, option: { type: :string },
                          title: { type: :string }, ruling: { type: :string },
                          held_by: { type: :array, items: { type: :string } },
                          verified: { type: :boolean },
                          sources: { type: :array, items: { type: :object, properties: { title: { type: :string }, url: { type: :string } } } }
                        }
                      }
                    }
                  }
                }
              },
              profiles: { type: :array, items: { type: :object } },
              contested_topics: { type: :array, items: { type: :string } }
            }
          }.freeze
end
