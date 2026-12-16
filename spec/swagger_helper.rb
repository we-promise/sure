# frozen_string_literal: true

require 'rails_helper'

API_PER_PAGE_DESCRIPTION = 'Items per page (default: 25, max: 100; larger values are capped at 100)'

# A write flag read by Api::V1::BaseController#boolean_filter_param: a JSON
# boolean or null (read as absent), 1 or 0, or one of those four spelled as a
# string in any case with surrounding spaces. Merge in the flag's description.
API_STRICT_FLAG_SCHEMA = {
  anyOf: [
    { type: :boolean, nullable: true },
    { type: :integer, enum: [ 0, 1 ] },
    { type: :string, pattern: '^\s*([Tt][Rr][Uu][Ee]|[Ff][Aa][Ll][Ss][Ee]|[01])\s*$' }
  ]
}.freeze

RSpec.configure do |config|
  config.openapi_root = Rails.root.join('docs', 'api').to_s
  reset_count_keys = Family::FinancialDataReset::STATUS_COUNT_KEYS.map(&:to_s)
  budget_owner_schema = {
    type: :object,
    nullable: true,
    description: 'Null for the household budget. For a personal budget, the family member it belongs to: ' \
                 'the caller, or a member who shared their budget with the caller.',
    required: %w[id name],
    properties: {
      id: { type: :string, format: :uuid },
      name: { type: :string }
    }
  }

  config.openapi_specs = {
    'openapi.yaml' => {
      openapi: '3.0.3',
      info: {
        title: 'Sure API',
        version: 'v1',
        description: 'OpenAPI documentation generated from executable request specs.'
      },
      servers: [
        {
          url: 'https://app.sure.am',
          description: 'Production'
        },
        {
          url: 'http://localhost:3000',
          description: 'Local development'
        }
      ],
      components: {
        securitySchemes: {
          apiKeyAuth: {
            type: :apiKey,
            name: 'X-Api-Key',
            in: :header,
            description: 'API key for authentication. Generate one from your account settings.'
          },
          financekitPublisher: {
            type: :http,
            scheme: :bearer,
            bearerFormat: 'opaque publisher credential',
            description: 'Revocable credential restricted to one FinanceKit publisher upload URL.'
          },
          oauth2: {
            type: :oauth2,
            flows: {
              authorizationCode: {
                authorizationUrl: '/oauth/authorize',
                tokenUrl: '/oauth/token',
                scopes: {
                  read: 'Read access',
                  read_write: 'Read and write access'
                }
              }
            }
          }
        },
        schemas: {
          Version: {
            type: :object,
            additionalProperties: false,
            required: %w[version commit_sha],
            properties: {
              version: { type: :string, description: 'Running Sure version, without a v prefix.' },
              commit_sha: { type: :string, nullable: true, description: 'Build commit SHA, or null when unavailable.' }
            }
          },
          SplitRequest: {
            type: :object,
            required: %w[split],
            properties: {
              split: {
                type: :object,
                required: %w[splits],
                properties: {
                  splits: {
                    type: :array,
                    minItems: 1,
                    description: 'Child transactions. Amounts must sum exactly to the parent amount.',
                    items: {
                      type: :object,
                      required: %w[amount],
                      properties: {
                        name: { type: :string, nullable: true, description: 'Defaults to the parent name when omitted' },
                        amount: { type: :string, description: 'Same sign convention as the transaction amount' },
                        notes: { type: :string, nullable: true, description: 'Optional notes for this child transaction' },
                        category_id: { type: :string, nullable: true },
                        merchant_id: { type: :string, nullable: true, description: "Omitted or null, the child takes the parent's merchant" },
                        tag_ids: { type: :array, items: { type: :string }, nullable: true, description: 'No tags when omitted' },
                        excluded: { type: :boolean, nullable: true }
                      }
                    }
                  }
                }
              }
            }
          },
          Split: {
            type: :object,
            required: %w[transaction_id amount amount_decimal amount_cents currency children],
            properties: {
              transaction_id: { type: :string },
              amount: { type: :string, description: 'Formatted parent amount, rounded for display' },
              amount_decimal: { type: :string, description: 'Exact stored amount; children must sum to this' },
              amount_cents: { type: :integer, description: 'Absolute amount in minor units' },
              currency: { type: :string },
              children: { type: :array, items: { '$ref' => '#/components/schemas/SplitChild' } }
            }
          },
          SplitChild: {
            allOf: [
              { '$ref' => '#/components/schemas/Transaction' },
              {
                type: :object,
                required: %w[amount_decimal excluded],
                properties: {
                  amount_decimal: { type: :string, description: 'Exact stored amount; send this back when replacing the split' },
                  excluded: { type: :boolean, description: 'Whether this child is excluded from totals' }
                }
              }
            ]
          },
          Pagination: {
            type: :object,
            required: %w[page per_page total_count total_pages],
            properties: {
              page: { type: :integer, minimum: 1 },
              per_page: { type: :integer, minimum: 1 },
              total_count: { type: :integer, minimum: 0 },
              total_pages: { type: :integer, minimum: 0 }
            }
          },
          AccountStatementAccount: {
            type: :object,
            required: %w[id name currency],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              currency: { type: :string }
            }
          },
          AccountStatement: {
            type: :object,
            required: %w[id filename content_type byte_size content_sha256 review_status created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              filename: { type: :string },
              content_type: { type: :string },
              byte_size: { type: :integer, minimum: 1 },
              content_sha256: { type: :string, description: 'SHA-256 of the file (lowercase hex); the vault stores each file once per family' },
              review_status: { type: :string, enum: %w[unmatched linked rejected] },
              period_start_on: { type: :string, format: :date, nullable: true },
              period_end_on: { type: :string, format: :date, nullable: true },
              currency: { type: :string, nullable: true },
              opening_balance: { type: :string, nullable: true },
              closing_balance: { type: :string, nullable: true },
              institution_name_hint: { type: :string, nullable: true },
              account_last4_hint: { type: :string, nullable: true },
              account: {
                allOf: [ { '$ref' => '#/components/schemas/AccountStatementAccount' } ],
                nullable: true,
                description: 'Account the statement is linked to'
              },
              suggested_account: {
                allOf: [ { '$ref' => '#/components/schemas/AccountStatementAccount' } ],
                nullable: true,
                description: 'Account the vault suggests for an unlinked statement; linking it is confirmed in the app'
              },
              match_confidence: { type: :number, nullable: true, minimum: 0, maximum: 1 },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          AccountStatementResponse: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: { '$ref' => '#/components/schemas/AccountStatement' },
              meta: {
                type: :object,
                required: %w[duplicate],
                properties: {
                  duplicate: { type: :boolean, description: 'True when the uploaded file was already in the vault; the existing statement is returned and nothing is created' }
                }
              }
            }
          },
          AccountStatementCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                maxItems: 100,
                items: { '$ref' => '#/components/schemas/AccountStatement' }
              },
              meta: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          FamilyExportFile: {
            type: :object,
            required: %w[attached],
            properties: {
              attached: { type: :boolean },
              byte_size: { type: :integer, nullable: true, minimum: 0 },
              content_type: { type: :string, nullable: true }
            }
          },
          FamilyExport: {
            type: :object,
            required: %w[id status filename downloadable file created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              status: { type: :string, enum: %w[pending processing completed failed] },
              filename: { type: :string },
              downloadable: { type: :boolean },
              download_path: { type: :string, nullable: true },
              file: { '$ref' => '#/components/schemas/FamilyExportFile' },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          FamilyExportResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { '$ref' => '#/components/schemas/FamilyExport' }
            }
          },
          FamilyExportCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                maxItems: 100,
                items: { '$ref' => '#/components/schemas/FamilyExport' }
              },
              meta: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          ErrorResponse: {
            type: :object,
            required: %w[error],
            properties: {
              error: { type: :string },
              message: { type: :string, nullable: true },
              details: {
                oneOf: [
                  { type: :array, items: { type: :string } },
                  { type: :object }
                ],
                nullable: true
              },
              errors: {
                type: :array,
                items: { type: :string },
                nullable: true,
                description: 'Validation error messages (alternative to details used by trades, valuations, etc.)'
              }
            }
          },
          ErrorResponseWithImportId: {
            type: :object,
            required: %w[error import_id],
            properties: {
              error: { type: :string },
              message: { type: :string, nullable: true },
              import_id: {
                type: :string,
                format: :uuid,
                description: 'Import ID preserved for retry or inspection after upload succeeds but publish fails'
              }
            }
          },
          MfaRequiredResponse: {
            type: :object,
            required: %w[error mfa_required],
            properties: {
              error: { type: :string },
              mfa_required: { type: :boolean }
            }
          },
          ToolCall: {
            type: :object,
            required: %w[id function_name function_arguments created_at],
            properties: {
              id: { type: :string, format: :uuid },
              function_name: { type: :string },
              function_arguments: { type: :object, additionalProperties: true },
              function_result: { type: :object, additionalProperties: true, nullable: true },
              created_at: { type: :string, format: :'date-time' }
            }
          },
          Message: {
            type: :object,
            required: %w[id type role content created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              type: { type: :string, enum: %w[user_message assistant_message] },
              role: { type: :string, enum: %w[user assistant] },
              content: { type: :string },
              model: { type: :string, nullable: true },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' },
              tool_calls: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ToolCall' },
                nullable: true
              }
            }
          },
          MessageResponse: {
            allOf: [
              { '$ref' => '#/components/schemas/Message' },
              {
                type: :object,
                required: %w[chat_id],
                properties: {
                  chat_id: { type: :string, format: :uuid },
                  ai_response_status: { type: :string, enum: %w[pending complete failed], nullable: true },
                  ai_response_message: { type: :string, nullable: true }
                }
              }
            ]
          },
          ChatResource: {
            type: :object,
            required: %w[id title created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              title: { type: :string },
              error: { type: :string, nullable: true },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          ChatSummary: {
            allOf: [
              { '$ref' => '#/components/schemas/ChatResource' },
              {
                type: :object,
                required: %w[message_count],
                properties: {
                  message_count: { type: :integer, minimum: 0 },
                  last_message_at: { type: :string, format: :'date-time', nullable: true }
                }
              }
            ]
          },
          ChatDetail: {
            allOf: [
              { '$ref' => '#/components/schemas/ChatResource' },
              {
                type: :object,
                required: %w[messages],
                properties: {
                  messages: {
                    type: :array,
                    items: { '$ref' => '#/components/schemas/Message' }
                  },
                  pagination: {
                    '$ref' => '#/components/schemas/Pagination',
                    nullable: true
                  }
                }
              }
            ]
          },
          ChatCollection: {
            type: :object,
            required: %w[chats pagination],
            properties: {
              chats: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ChatSummary' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Insight: {
            type: :object,
            required: %w[id type title body priority status],
            properties: {
              id: { type: :string, format: :uuid },
              type: { type: :string },
              title: { type: :string },
              body: { type: :string },
              priority: { type: :string, enum: %w[high medium low] },
              status: { type: :string, enum: %w[active read] },
              generated_at: { type: :string, format: :'date-time', nullable: true }
            }
          },
          InsightCollection: {
            type: :object,
            required: %w[insights],
            properties: {
              insights: { type: :array, items: { '$ref' => '#/components/schemas/Insight' } }
            }
          },
          PushSubscriptionRegistration: {
            type: :object, required: %w[token environment platform],
            properties: {
              token: { type: :string, maxLength: 2048, pattern: "^(?:[0-9a-fA-F]{2})+$" },
              environment: { type: :string, enum: %w[sandbox production] },
              platform: { type: :string, enum: %w[ios] },
              device_key: { type: :string, pattern: '^[0-9a-f]{64}$', description: 'Optional 256-bit installation secret, unique per server and kept in device secure storage. Required proof to replace another user’s registration for this device. Never returned.' }
            }
          },
          PushSubscription: {
            type: :object,
            required: %w[id environment platform last_registered_at],
            properties: {
              id: { type: :string, format: :uuid },
              environment: { type: :string, enum: %w[sandbox production] },
              platform: { type: :string, enum: %w[ios] },
              last_registered_at: { type: :string, format: :'date-time' }
            }
          },
          RetryResponse: {
            type: :object,
            required: %w[message message_id],
            properties: {
              message: { type: :string },
              message_id: { type: :string, format: :uuid }
            }
          },
          Account: {
            type: :object,
            required: %w[id name account_type],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              account_type: { type: :string, nullable: true },
              status: { type: :string }
            }
          },
          AccountDetail: {
            type: :object,
            required: %w[id name balance balance_cents cash_balance cash_balance_cents currency classification account_type status exclude_from_reports created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              balance: { type: :string },
              balance_cents: { type: :integer, description: 'Signed balance in minor currency units' },
              cash_balance: { type: :string },
              cash_balance_cents: { type: :integer, description: 'Signed cash balance in minor currency units' },
              currency: { type: :string },
              classification: { type: :string },
              account_type: { type: :string, nullable: true },
              subtype: { type: :string, nullable: true },
              status: { type: :string, enum: %w[active draft disabled pending_deletion] },
              exclude_from_reports: { type: :boolean, readOnly: true, description: 'Whether this account is excluded from financial reports' },
              institution_name: { type: :string, nullable: true },
              institution_domain: { type: :string, nullable: true },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          AccountCollection: {
            type: :object,
            required: %w[accounts pagination],
            properties: {
              accounts: {
                type: :array,
                items: { '$ref' => '#/components/schemas/AccountDetail' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          FamilySettings: {
            type: :object,
            required: %w[id currency locale date_format month_start_day moniker default_account_sharing custom_enabled_currencies enabled_currencies created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string, nullable: true },
              currency: { type: :string },
              locale: { type: :string },
              date_format: { type: :string },
              country: { type: :string, nullable: true },
              timezone: { type: :string, nullable: true },
              month_start_day: { type: :integer, minimum: 1, maximum: 28 },
              moniker: { type: :string, enum: Family::MONIKERS },
              default_account_sharing: { type: :string, enum: %w[shared private] },
              custom_enabled_currencies: { type: :boolean },
              enabled_currencies: {
                type: :array,
                items: { type: :string }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          BudgetSummary: {
            type: :object,
            required: %w[id start_date end_date name owner currency initialized current created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              start_date: { type: :string, format: :date },
              end_date: { type: :string, format: :date },
              name: { type: :string },
              owner: budget_owner_schema,
              currency: { type: :string },
              initialized: { type: :boolean },
              current: { type: :boolean },
              budgeted_spending: { type: :string, nullable: true },
              budgeted_spending_cents: { type: :integer, nullable: true },
              expected_income: { type: :string, nullable: true },
              expected_income_cents: { type: :integer, nullable: true },
              allocated_spending: { type: :string },
              allocated_spending_cents: { type: :integer },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          Budget: {
            type: :object,
            required: %w[id start_date end_date name owner currency initialized current created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              start_date: { type: :string, format: :date },
              end_date: { type: :string, format: :date },
              name: { type: :string },
              owner: budget_owner_schema,
              currency: { type: :string },
              initialized: { type: :boolean },
              current: { type: :boolean },
              budgeted_spending: { type: :string, nullable: true },
              budgeted_spending_cents: { type: :integer, nullable: true },
              expected_income: { type: :string, nullable: true },
              expected_income_cents: { type: :integer, nullable: true },
              allocated_spending: { type: :string },
              allocated_spending_cents: { type: :integer },
              actual_spending: { type: :string },
              actual_spending_cents: { type: :integer },
              actual_income: { type: :string },
              actual_income_cents: { type: :integer },
              available_to_spend: { type: :string },
              available_to_spend_cents: { type: :integer },
              available_to_allocate: { type: :string },
              available_to_allocate_cents: { type: :integer },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          BudgetCollection: {
            type: :object,
            required: %w[budgets pagination],
            properties: {
              budgets: {
                type: :array,
                items: { '$ref' => '#/components/schemas/BudgetSummary' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          BudgetCategorySummary: {
            type: :object,
            required: %w[id budget_id currency subcategory inherits_parent_budget rollover_enabled category created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              budget_id: { type: :string, format: :uuid },
              currency: { type: :string },
              subcategory: { type: :boolean },
              inherits_parent_budget: { type: :boolean },
              rollover_enabled: { type: :boolean },
              budgeted_spending: { type: :string },
              budgeted_spending_cents: { type: :integer },
              display_budgeted_spending: { type: :string },
              display_budgeted_spending_cents: { type: :integer },
              category: {
                type: :object,
                required: %w[id name color lucide_icon],
                properties: {
                  id: { type: :string, format: :uuid },
                  name: { type: :string },
                  color: { type: :string },
                  lucide_icon: { type: :string },
                  parent_id: { type: :string, format: :uuid, nullable: true }
                }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          BudgetCategory: {
            type: :object,
            required: %w[id budget_id currency subcategory inherits_parent_budget rollover_enabled category created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              budget_id: { type: :string, format: :uuid },
              currency: { type: :string },
              subcategory: { type: :boolean },
              inherits_parent_budget: { type: :boolean },
              rollover_enabled: { type: :boolean },
              budgeted_spending: { type: :string },
              budgeted_spending_cents: { type: :integer },
              display_budgeted_spending: { type: :string },
              display_budgeted_spending_cents: { type: :integer },
              actual_spending: { type: :string },
              actual_spending_cents: { type: :integer },
              rolled_over_amount: { type: :string },
              rolled_over_amount_cents: { type: :integer },
              available_to_spend: { type: :string },
              available_to_spend_cents: { type: :integer },
              category: {
                type: :object,
                required: %w[id name color lucide_icon],
                properties: {
                  id: { type: :string, format: :uuid },
                  name: { type: :string },
                  color: { type: :string },
                  lucide_icon: { type: :string },
                  parent_id: { type: :string, format: :uuid, nullable: true }
                }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          BudgetCategoryCollection: {
            type: :object,
            required: %w[budget_categories pagination],
            properties: {
              budget_categories: {
                type: :array,
                items: { '$ref' => '#/components/schemas/BudgetCategorySummary' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Balance: {
            type: :object,
            required: %w[id date currency flows_factor balance balance_cents start_balance start_balance_cents end_balance end_balance_cents account created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              date: { type: :string, format: :date },
              currency: { type: :string },
              flows_factor: { type: :number, format: :float },
              balance: { type: :string },
              balance_cents: { type: :integer, description: 'Balance in currency minor units' },
              cash_balance: { type: :string, nullable: true },
              cash_balance_cents: { type: :integer, nullable: true, description: 'Cash balance in currency minor units' },
              start_cash_balance: { type: :string },
              start_cash_balance_cents: { type: :integer, description: 'Starting cash balance in currency minor units' },
              start_non_cash_balance: { type: :string },
              start_non_cash_balance_cents: { type: :integer, description: 'Starting non-cash balance in currency minor units' },
              start_balance: { type: :string },
              start_balance_cents: { type: :integer, description: 'Starting total balance in currency minor units' },
              cash_inflows: { type: :string },
              cash_inflows_cents: { type: :integer, description: 'Cash inflows in currency minor units' },
              cash_outflows: { type: :string },
              cash_outflows_cents: { type: :integer, description: 'Cash outflows in currency minor units' },
              non_cash_inflows: { type: :string },
              non_cash_inflows_cents: { type: :integer, description: 'Non-cash inflows in currency minor units' },
              non_cash_outflows: { type: :string },
              non_cash_outflows_cents: { type: :integer, description: 'Non-cash outflows in currency minor units' },
              net_market_flows: { type: :string },
              net_market_flows_cents: { type: :integer, description: 'Net market flows in currency minor units' },
              cash_adjustments: { type: :string },
              cash_adjustments_cents: { type: :integer, description: 'Cash adjustments in currency minor units' },
              non_cash_adjustments: { type: :string },
              non_cash_adjustments_cents: { type: :integer, description: 'Non-cash adjustments in currency minor units' },
              end_cash_balance: { type: :string },
              end_cash_balance_cents: { type: :integer, description: 'Ending cash balance in currency minor units' },
              end_non_cash_balance: { type: :string },
              end_non_cash_balance_cents: { type: :integer, description: 'Ending non-cash balance in currency minor units' },
              end_balance: { type: :string },
              end_balance_cents: { type: :integer, description: 'Ending total balance in currency minor units' },
              account: { '$ref' => '#/components/schemas/BalanceAccount' },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          BalanceAccount: {
            type: :object,
            required: %w[id name account_type],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              account_type: { type: :string, nullable: true }
            }
          },
          BalanceCollection: {
            type: :object,
            required: %w[balances pagination],
            properties: {
              balances: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Balance' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Category: {
            type: :object,
            required: %w[id name color icon],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              color: { type: :string },
              icon: { type: :string }
            }
          },
          CategoryParent: {
            type: :object,
            required: %w[id name],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string }
            }
          },
          CategoryDetail: {
            type: :object,
            required: %w[id name color icon subcategories_count created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              color: { type: :string },
              icon: { type: :string },
              parent: { '$ref' => '#/components/schemas/CategoryParent', nullable: true },
              subcategories_count: { type: :integer, minimum: 0 },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          CategoryCollection: {
            type: :object,
            required: %w[categories pagination],
            properties: {
              categories: {
                type: :array,
                items: { '$ref' => '#/components/schemas/CategoryDetail' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          CategoryCreateRequest: {
            type: :object,
            required: %w[category],
            properties: {
              category: {
                type: :object,
                required: %w[name],
                properties: {
                  name: { type: :string, description: 'Category name (required, unique within family)' },
                  color: { type: :string, description: 'Hex color code (e.g. #22c55e). Defaults to #6172F3 if omitted; subcategories inherit parent color.' },
                  icon: { type: :string, description: 'Lucide icon name (e.g. "coffee"). Auto-suggested from the name when omitted.' },
                  parent_id: { type: :string, format: :uuid, nullable: true, description: 'Parent category ID. Must belong to the same family. Categories support up to 2 levels of nesting.' }
                }
              }
            }
          },
          Merchant: {
            type: :object,
            required: %w[id name],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              logo_url: { type: :string, format: :uri, nullable: true, description: 'Merchant logo URL, or null when absent. Uploaded logos use GET /api/v1/merchants/{id}/logo with normal API read authentication and a blob-checksum version query. Third-party URLs require no Sure credentials. Brandfetch URLs use the current instance settings.' }
            }
          },
          MerchantDetail: {
            type: :object,
            required: %w[id name type created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              logo_url: { type: :string, format: :uri, nullable: true, description: 'Merchant logo URL, or null when absent. Uploaded logos use GET /api/v1/merchants/{id}/logo with normal API read authentication and a blob-checksum version query. Third-party URLs require no Sure credentials. Brandfetch URLs use the current instance settings.' },
              type: { type: :string, enum: %w[FamilyMerchant ProviderMerchant] },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          MerchantImportResult: {
            type: :object,
            required: %w[imported skipped merchants],
            properties: {
              imported: { type: :integer, description: 'Number of merchants successfully created' },
              skipped: { type: :integer, description: 'Number of rows skipped (duplicates or invalid)' },
              merchants: { type: :array, items: { '$ref' => '#/components/schemas/MerchantDetail' } }
            }
          },
          Tag: {
            type: :object,
            required: %w[id name color],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              color: { type: :string }
            }
          },
          TagDetail: {
            type: :object,
            required: %w[id name color created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string },
              color: { type: :string },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          TagCollection: {
            type: :array,
            items: { '$ref' => '#/components/schemas/TagDetail' }
          },
          RuleAction: {
            type: :object,
            required: %w[id action_type created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              action_type: { type: :string },
              value: { type: :string, nullable: true },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          RuleCondition: {
            type: :object,
            required: %w[id condition_type operator sub_conditions created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              condition_type: { type: :string },
              operator: { type: :string },
              value: { type: :string, nullable: true },
              sub_conditions: {
                type: :array,
                items: { '$ref' => '#/components/schemas/RuleCondition' }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          Rule: {
            type: :object,
            required: %w[id resource_type active position stop_processing apply_immediately conditions actions created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              name: { type: :string, nullable: true },
              resource_type: { type: :string, enum: %w[transaction] },
              active: { type: :boolean },
              effective_date: { type: :string, format: :date, nullable: true },
              position: { type: :integer, description: 'Run order within the family; rules run from the lowest position up and the top rule wins per attribute' },
              stop_processing: { type: :boolean, description: 'When true, rules further down do not change transactions this rule matches' },
              apply_immediately: { type: :boolean, description: 'When true, the rule also runs right after a transaction is created or edited by hand, in a bulk edit, in Categorize, via the API or by the assistant (splits, transfers and conversions to trades wait for the nightly run); otherwise it only runs on the nightly and sync runs' },
              conditions: {
                type: :array,
                items: { '$ref' => '#/components/schemas/RuleCondition' }
              },
              actions: {
                type: :array,
                items: { '$ref' => '#/components/schemas/RuleAction' }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          RuleResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { '$ref' => '#/components/schemas/Rule' }
            }
          },
          RuleCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Rule' }
              },
              meta: {
                type: :object,
                required: %w[current_page total_pages total_count per_page],
                properties: {
                  current_page: { type: :integer },
                  next_page: { type: :integer, nullable: true },
                  prev_page: { type: :integer, nullable: true },
                  total_pages: { type: :integer },
                  total_count: { type: :integer },
                  per_page: { type: :integer }
                }
              }
            }
          },
          RuleRun: {
            type: :object,
            required: %w[id rule_id rule_name execution_type status transactions_queued transactions_processed transactions_modified pending_jobs_count executed_at rule created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              rule_id: { type: :string, format: :uuid },
              rule_name: { type: :string, nullable: true },
              execution_type: { type: :string, enum: %w[manual scheduled immediate] },
              status: { type: :string, enum: %w[pending success failed] },
              transactions_queued: { type: :integer, minimum: 0 },
              transactions_processed: { type: :integer, minimum: 0 },
              transactions_modified: { type: :integer, minimum: 0 },
              pending_jobs_count: { type: :integer, minimum: 0 },
              executed_at: { type: :string, format: :'date-time' },
              error_message: { type: :string, nullable: true },
              rule: {
                type: :object,
                nullable: true,
                required: %w[id resource_type active],
                properties: {
                  id: { type: :string, format: :uuid },
                  name: { type: :string, nullable: true },
                  resource_type: { type: :string },
                  active: { type: :boolean }
                }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          RuleRunResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { '$ref' => '#/components/schemas/RuleRun' }
            }
          },
          RuleRunProgress: {
            type: :object,
            required: %w[data],
            properties: {
              data: {
                type: :object,
                required: %w[rule_run_id status transactions_queued transactions_awaiting_ai transactions_modified finished updated_at],
                properties: {
                  rule_run_id: { type: :string, format: :uuid },
                  status: { type: :string, enum: %w[pending success failed] },
                  transactions_queued: { type: :integer, minimum: 0 },
                  transactions_awaiting_ai: { type: :integer, minimum: 0,
                                              description: 'Transactions still waiting for an AI answer; counts down to 0 as batches are applied' },
                  transactions_modified: { type: :integer, minimum: 0 },
                  finished: { type: :boolean, description: 'True once the run is no longer pending and none of its jobs is still running; a failed run with a job still running is not finished yet' },
                  updated_at: { type: :string, format: :'date-time' }
                }
              }
            }
          },
          RuleRunCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                items: { '$ref' => '#/components/schemas/RuleRun' }
              },
              meta: {
                type: :object,
                required: %w[current_page total_pages total_count per_page],
                properties: {
                  current_page: { type: :integer },
                  next_page: { type: :integer, nullable: true },
                  prev_page: { type: :integer, nullable: true },
                  total_pages: { type: :integer },
                  total_count: { type: :integer },
                  per_page: { type: :integer }
                }
              }
            }
          },
          Transfer: {
            type: :object,
            required: %w[id amount currency],
            properties: {
              id: { type: :string, format: :uuid },
              amount: { type: :string },
              currency: { type: :string },
              other_account: { '$ref' => '#/components/schemas/Account', nullable: true }
            }
          },
          RecurringTransaction: {
            type: :object,
            required: %w[id amount amount_cents currency expected_day_of_month last_occurrence_date next_expected_date status occurrence_count manual created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              amount: { type: :string },
              amount_cents: { type: :integer, description: 'Amount in currency minor units' },
              currency: { type: :string },
              expected_day_of_month: { type: :integer, minimum: 1, maximum: 31 },
              last_occurrence_date: { type: :string, format: :date },
              next_expected_date: { type: :string, format: :date },
              status: { type: :string, enum: %w[suggested active paused inactive ended] },
              occurrence_count: { type: :integer, minimum: 0 },
              name: { type: :string, nullable: true },
              manual: { type: :boolean },
              payment_url: { type: :string, nullable: true, description: 'Link to the biller portal where this bill is paid. Only http and https are accepted; a bare host is stored as https.' },
              autopay: { type: :boolean, description: 'Whether this bill pays itself automatically.' },
              notes: { type: :string, nullable: true, description: 'Free-text notes shown alongside the bill.' },
              bill_type: { type: :string, enum: %w[bill subscription installment income transfer other], description: 'What kind of obligation this is.' },
              category_id: { type: :string, format: :uuid, nullable: true },
              anchor_date: { type: :string, format: :date, nullable: true, description: 'Reference occurrence that phases every-N cadences.' },
              weekend_adjust: { type: :string, enum: %w[none skip before after] },
              end_mode: { type: :string, enum: %w[never on_date after_count] },
              end_on: { type: :string, format: :date, nullable: true },
              end_after_count: { type: :integer, nullable: true },
              renews_on: { type: :string, format: :date, nullable: true },
              trial_ends_on: { type: :string, format: :date, nullable: true },
              cancelled_on: { type: :string, format: :date, nullable: true },
              recurrence_rules: {
                type: :array,
                description: 'Repetition patterns; multiple rows express semimonthly and similar multi-pattern cadences. Empty means legacy monthly on expected_day_of_month.',
                items: {
                  type: :object,
                  properties: {
                    frequency: { type: :string, enum: %w[weekly monthly yearly] },
                    interval: { type: :integer },
                    day_of_month: { type: :integer, nullable: true, description: '-1 means the last day of the month.' },
                    weekday: { type: :integer, nullable: true },
                    weekday_ordinal: { type: :integer, nullable: true, description: '-1 means the last such weekday.' },
                    month_of_year: { type: :integer, nullable: true }
                  }
                }
              },
              expected_amount_min: { type: :string, nullable: true },
              expected_amount_min_cents: { type: :integer, nullable: true, description: 'Minimum expected amount in currency minor units' },
              expected_amount_max: { type: :string, nullable: true },
              expected_amount_max_cents: { type: :integer, nullable: true, description: 'Maximum expected amount in currency minor units' },
              expected_amount_avg: { type: :string, nullable: true },
              expected_amount_avg_cents: { type: :integer, nullable: true, description: 'Average expected amount in currency minor units' },
              account: { '$ref' => '#/components/schemas/Account', nullable: true },
              merchant: { '$ref' => '#/components/schemas/Merchant', nullable: true },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          RecurringTransactionCollection: {
            type: :object,
            required: %w[recurring_transactions pagination],
            properties: {
              recurring_transactions: {
                type: :array,
                items: { '$ref' => '#/components/schemas/RecurringTransaction' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Transaction: {
            type: :object,
            required: %w[id entry_id date amount amount_decimal currency name classification kind excluded split_parent account tags created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              entry_id: {
                type: :string,
                format: :uuid,
                description: 'Id of the underlying entry. Web routes for a single transaction, such as /transactions/{entry_id}, use this id rather than id.'
              },
              date: { type: :string, format: :date },
              amount: { type: :string, description: 'Formatted amount, rounded to the currency display precision' },
              amount_decimal: {
                type: :string,
                description: 'Exact stored amount as an unrounded, locale-independent decimal string. Positive is an outflow, negative an inflow.'
              },
              currency: { type: :string },
              name: { type: :string },
              notes: { type: :string, nullable: true },
              external_id: { type: :string, nullable: true },
              source: { type: :string, nullable: true },
              user_modified: { type: :boolean },
              classification: { type: :string },
              kind: {
                type: :string,
                enum: Transaction.kinds.keys,
                description: 'How budgets and reports treat the transaction. loan_payment counts as an expense; ' \
                             'investment_contribution does too when the family counts investment contributions as ' \
                             'spending, and is otherwise reported as invested and left out of spending and income; ' \
                             'funds_movement, cc_payment and one_time are left out of budget totals.'
              },
              excluded: { type: :boolean, description: 'Whether the transaction is excluded from budget and report totals. Splitting a transaction marks it excluded.' },
              split_parent: { type: :boolean, description: 'Whether the transaction has been split; its amount is then carried by its split children.' },
              investment_activity_label: {
                type: :string,
                nullable: true,
                description: 'Investment activity of a brokerage cash row, such as Dividend, Interest or Fee'
              },
              provider_type: {
                type: :string,
                nullable: true,
                description: "The importing provider's type for the row, such as IBKR's \"Withholding Tax\", when one is recorded. For CoinSpot, Sure sets it from the kind of movement."
              },
              security_id: {
                type: :string,
                format: :uuid,
                nullable: true,
                description: 'Sure security the row relates to (for example the one that paid a dividend), when the importer recorded it. GET /api/v1/securities/{id} finds it only if an account holds or has traded it.'
              },
              exchange_rate: {
                type: :number,
                nullable: true,
                description: "Rate from the transaction's currency to the account's currency stored on it. Null when none is stored or the transaction is in the account's currency."
              },
              amount_currency: {
                type: :string,
                description: 'Currency of the amount, always the same as currency on a transaction.'
              },
              account: { '$ref' => '#/components/schemas/Account' },
              category: { '$ref' => '#/components/schemas/Category', nullable: true },
              merchant: { '$ref' => '#/components/schemas/Merchant', nullable: true },
              tags: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Tag' }
              },
              transfer: { '$ref' => '#/components/schemas/Transfer', nullable: true },
              receipt: { '$ref' => '#/components/schemas/TransactionReceipt' },
              purchase_id: { type: :string, format: :uuid, nullable: true,
                             description: 'The purchase (forwarded order email or scanned receipt) this transaction paid for.' },
              attachments: {
                type: :array,
                items: { '$ref' => '#/components/schemas/TransactionAttachment' }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          TransactionReceipt: {
            type: :object,
            nullable: true,
            description: 'The receipt this transaction was created from or matched to; null when there is none.',
            required: %w[status review_reasons line_items],
            properties: {
              scan_id: { type: :string, format: :uuid, nullable: true },
              status: { type: :string, enum: %w[processing completed needs_review failed] },
              merchant: { type: :string, nullable: true },
              currency: { type: :string, nullable: true,
                          description: 'ISO 4217 currency of the line-item amounts; null when no known currency was read, ' \
                                       "and the transaction's currency applies." },
              review_reasons: { type: :array, items: { '$ref' => '#/components/schemas/ReceiptReviewReason' } },
              line_items: {
                type: :array,
                items: {
                  type: :object,
                  properties: {
                    name: { type: :string },
                    quantity: { type: :number, nullable: true },
                    amount: { type: :number, nullable: true },
                    discount: { type: :number, nullable: true },
                    category_name: { type: :string, nullable: true }
                  }
                }
              }
            }
          },
          TransactionAttachment: {
            type: :object,
            required: %w[id filename content_type url],
            properties: {
              id: { type: :string, format: :uuid },
              filename: { type: :string },
              content_type: { type: :string },
              url: { type: :string, format: :uri },
              thumbnail_url: { type: :string, format: :uri, nullable: true }
            }
          },
          ReceiptReviewReason: {
            type: :object,
            required: %w[reason],
            description: 'Why a receipt needs review, or why reading it failed, with details that depend on the reason.',
            properties: {
              reason: {
                type: :string,
                enum: %w[ai_unavailable missing_total zero_total missing_date future_date old_date invalid_nip
                         items_total_mismatch vat_total_mismatch currency_mismatch unknown_currency possible_duplicates
                         duplicate_receipt too_many_attachments split_after_booking split_after_review incomplete_reading
                         transaction_deleted file_deleted access_lost unusable_answer read_failed]
              }
            },
            additionalProperties: true
          },
          ReceiptScan: {
            type: :object,
            required: %w[id status account_id review_reasons created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              status: { type: :string, enum: %w[processing completed needs_review failed] },
              account_id: { type: :string, format: :uuid },
              transaction_id: { type: :string, format: :uuid, nullable: true,
                                description: 'The transaction holding the receipt; changes when the receipt is matched to an existing bank transaction.' },
              review_reasons: { type: :array, items: { '$ref' => '#/components/schemas/ReceiptReviewReason' } },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          TransactionCollection: {
            type: :object,
            required: %w[transactions pagination],
            properties: {
              transactions: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Transaction' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          TransferTransactionSide: {
            type: :object,
            required: %w[id entry_id date amount amount_cents currency name kind account],
            properties: {
              id: { type: :string, format: :uuid },
              entry_id: { type: :string, format: :uuid },
              date: { type: :string, format: :date },
              amount: { type: :string },
              amount_cents: { type: :integer, description: 'Signed amount in currency minor units' },
              currency: { type: :string },
              name: { type: :string },
              kind: { type: :string },
              account: {
                type: :object,
                required: %w[id name account_type],
                properties: {
                  id: { type: :string, format: :uuid },
                  name: { type: :string },
                  account_type: { type: :string, nullable: true }
                }
              }
            }
          },
          TransferDecision: {
            type: :object,
            required: %w[id status date amount amount_cents currency transfer_type inflow_transaction outflow_transaction created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              status: { type: :string, enum: %w[pending confirmed] },
              date: { type: :string, format: :date },
              amount: { type: :string },
              amount_cents: { type: :integer, description: 'Absolute transfer amount in currency minor units' },
              currency: { type: :string },
              transfer_type: { type: :string, enum: %w[transfer liability_payment loan_payment] },
              notes: { type: :string, nullable: true },
              source_fee_amount: { type: :string, nullable: true, description: 'Fee charged to the source account' },
              source_fee_currency: { type: :string, nullable: true },
              destination_fee_amount: { type: :string, nullable: true, description: 'Fee deducted from the destination account' },
              destination_fee_currency: { type: :string, nullable: true },
              inflow_transaction: { '$ref' => '#/components/schemas/TransferTransactionSide' },
              outflow_transaction: { '$ref' => '#/components/schemas/TransferTransactionSide' },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          TransferDecisionCollection: {
            type: :object,
            required: %w[transfers pagination],
            properties: {
              transfers: {
                type: :array,
                items: { '$ref' => '#/components/schemas/TransferDecision' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          RejectedTransfer: {
            type: :object,
            required: %w[id inflow_transaction outflow_transaction created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              inflow_transaction: { '$ref' => '#/components/schemas/TransferTransactionSide' },
              outflow_transaction: { '$ref' => '#/components/schemas/TransferTransactionSide' },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          RejectedTransferCollection: {
            type: :object,
            required: %w[rejected_transfers pagination],
            properties: {
              rejected_transfers: {
                type: :array,
                items: { '$ref' => '#/components/schemas/RejectedTransfer' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Valuation: {
            type: :object,
            required: %w[id date amount currency kind account created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              date: { type: :string, format: :date },
              amount: { type: :string },
              currency: { type: :string },
              notes: { type: :string, nullable: true },
              kind: { type: :string },
              account: { '$ref' => '#/components/schemas/Account' },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          ValuationCollection: {
            type: :object,
            required: %w[valuations pagination],
            properties: {
              valuations: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Valuation' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          DeleteResponse: {
            type: :object,
            required: %w[message],
            properties: {
              message: { type: :string }
            }
          },
          ImportConfiguration: {
            type: :object,
            properties: {
              date_col_label: { type: :string, nullable: true },
              amount_col_label: { type: :string, nullable: true },
              name_col_label: { type: :string, nullable: true },
              category_col_label: { type: :string, nullable: true },
              tags_col_label: { type: :string, nullable: true },
              notes_col_label: { type: :string, nullable: true },
              account_col_label: { type: :string, nullable: true },
              date_format: { type: :string, nullable: true },
              number_format: { type: :string, nullable: true },
              signage_convention: { type: :string, nullable: true }
            }
          },
          ImportStats: {
            type: :object,
            required: %w[rows_count valid_rows_count invalid_rows_count mappings_count unassigned_mappings_count],
            properties: {
              rows_count: { type: :integer, minimum: 0 },
              valid_rows_count: { type: :integer, minimum: 0 },
              invalid_rows_count: { type: :integer, minimum: 0 },
              mappings_count: { type: :integer, minimum: 0 },
              unassigned_mappings_count: { type: :integer, minimum: 0 }
            }
          },
          ImportVerificationReadback: {
            type: :object,
            description: 'SureImport only. Expected NDJSON counts compared to family-scoped database readback after publish.',
            properties: {
              status: { type: :string, enum: %w[not_verified matched mismatch failed reverted] },
              checked_at: { type: :string, format: :'date-time', nullable: true },
              expected_record_counts: {
                type: :object,
                additionalProperties: { type: :integer }
              },
              before_counts: {
                type: :object,
                additionalProperties: { type: :integer }
              },
              after_counts: {
                type: :object,
                additionalProperties: { type: :integer }
              },
              actual_delta_counts: {
                type: :object,
                additionalProperties: { type: :integer }
              },
              checked_counts: {
                type: :object,
                additionalProperties: { type: :integer }
              },
              mismatches: {
                type: :object,
                additionalProperties: {
                  type: :object,
                  required: %w[expected actual],
                  properties: {
                    expected: { type: :integer },
                    actual: { type: :integer }
                  }
                }
              },
              error: { type: :string, nullable: true }
            }
          },
          ImportVerification: {
            type: :object,
            description: 'SureImport only. Captured at upload and completed after import publish.',
            required: %w[expected_record_counts readback],
            properties: {
              expected_record_counts: {
                type: :object,
                additionalProperties: { type: :integer }
              },
              readback: { '$ref' => '#/components/schemas/ImportVerificationReadback' }
            }
          },
          ImportPreflightContent: {
            type: :object,
            required: %w[filename content_type byte_size],
            properties: {
              filename: { type: :string },
              content_type: { type: :string },
              byte_size: { type: :integer, minimum: 0 }
            }
          },
          ImportPreflightError: {
            type: :object,
            required: %w[code message],
            properties: {
              code: { type: :string },
              message: { type: :string }
            }
          },
          ImportPreflightStats: {
            type: :object,
            required: %w[rows_count],
            properties: {
              rows_count: {
                type: :integer,
                minimum: 0,
                description: 'CSV parsed non-header rows, or nonblank Sure NDJSON lines.'
              },
              valid_rows_count: {
                type: :integer,
                minimum: 0,
                description: 'SureImport only. Valid NDJSON records.'
              },
              invalid_rows_count: {
                type: :integer,
                minimum: 0,
                description: 'SureImport only. Invalid NDJSON records. CSV malformed content returns a 422 instead.'
              },
              entity_counts: {
                type: :object,
                additionalProperties: { type: :integer },
                nullable: true
              },
              record_type_counts: {
                type: :object,
                additionalProperties: { type: :integer },
                nullable: true
              }
            }
          },
          ImportPreflight: {
            type: :object,
            required: %w[type valid content stats errors warnings],
            properties: {
              type: { type: :string, enum: Import::Preflight::IMPORT_TYPES },
              valid: { type: :boolean },
              content: { '$ref' => '#/components/schemas/ImportPreflightContent' },
              stats: { '$ref' => '#/components/schemas/ImportPreflightStats' },
              headers: {
                type: :array,
                items: { type: :string },
                nullable: true
              },
              required_headers: {
                type: :array,
                items: { type: :string },
                nullable: true
              },
              missing_required_headers: {
                type: :array,
                items: { type: :string },
                nullable: true
              },
              errors: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ImportPreflightError' }
              },
              warnings: {
                type: :array,
                items: { type: :string }
              }
            }
          },
          ImportPreflightResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { '$ref' => '#/components/schemas/ImportPreflight' }
            }
          },
          ImportStatusSummary: {
            type: :object,
            required: %w[uploaded configured terminal],
            properties: {
              uploaded: { type: :boolean },
              configured: { type: :boolean },
              terminal: { type: :boolean }
            }
          },
          ImportStatusDetail: {
            allOf: [
              { '$ref' => '#/components/schemas/ImportStatusSummary' },
              {
                type: :object,
                required: %w[cleaned publishable revertable],
                properties: {
                  cleaned: { type: :boolean },
                  publishable: { type: :boolean },
                  revertable: { type: :boolean }
                }
              }
            ]
          },
          ImportSummary: {
            type: :object,
            required: %w[id type status created_at updated_at status_detail],
            properties: {
              id: { type: :string, format: :uuid },
              type: { type: :string, enum: Import::TYPES },
              status: { type: :string, enum: %w[pending complete importing cancelled reverting revert_failed failed] },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' },
              account_id: { type: :string, format: :uuid, nullable: true },
              rows_count: { type: :integer, minimum: 0 },
              error: { type: :string, nullable: true },
              status_detail: { '$ref' => '#/components/schemas/ImportStatusSummary' }
            }
          },
          ImportDetail: {
            type: :object,
            required: %w[id type status created_at updated_at status_detail configuration stats],
            properties: {
              id: { type: :string, format: :uuid },
              type: { type: :string, enum: Import::TYPES },
              status: { type: :string, enum: %w[pending complete importing cancelled reverting revert_failed failed] },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' },
              account_id: { type: :string, format: :uuid, nullable: true },
              error: { type: :string, nullable: true },
              status_detail: { '$ref' => '#/components/schemas/ImportStatusDetail' },
              configuration: { '$ref' => '#/components/schemas/ImportConfiguration' },
              stats: { '$ref' => '#/components/schemas/ImportStats' },
              verification: { '$ref' => '#/components/schemas/ImportVerification' }
            }
          },
          ImportCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ImportSummary' }
              },
              meta: {
                type: :object,
                required: %w[current_page total_pages total_count per_page],
                properties: {
                  current_page: { type: :integer, minimum: 1 },
                  next_page: { type: :integer, nullable: true },
                  prev_page: { type: :integer, nullable: true },
                  total_pages: { type: :integer, minimum: 0 },
                  total_count: { type: :integer, minimum: 0 },
                  per_page: { type: :integer, minimum: 1 }
                }
              }
            }
          },
          ImportResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { '$ref' => '#/components/schemas/ImportDetail' }
            }
          },
          ImportSessionChunk: {
            type: :object,
            required: %w[id sequence status rows_count summary created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              sequence: { type: :integer, minimum: 1 },
              client_chunk_id: { type: :string, nullable: true },
              status: { type: :string, enum: %w[pending importing complete failed] },
              rows_count: { type: :integer, minimum: 0 },
              summary: {
                type: :object,
                additionalProperties: {
                  type: :object,
                  additionalProperties: { type: :integer }
                }
              },
              error: {
                type: :object,
                nullable: true,
                additionalProperties: true
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          ImportSession: {
            type: :object,
            required: %w[id type status chunks_count summary chunks created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              type: { type: :string, enum: %w[SureImport] },
              status: { type: :string, enum: %w[pending importing complete failed] },
              client_session_id: { type: :string, nullable: true },
              expected_chunks: { type: :integer, nullable: true, minimum: 1 },
              chunks_count: { type: :integer, minimum: 0 },
              summary: {
                type: :object,
                additionalProperties: {
                  type: :object,
                  additionalProperties: { type: :integer }
                }
              },
              error: {
                type: :object,
                nullable: true,
                additionalProperties: true
              },
              chunks: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ImportSessionChunk' }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          ImportSessionResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { '$ref' => '#/components/schemas/ImportSession' }
            }
          },
          ProviderConnectionInstitution: {
            type: :object,
            required: %w[name],
            properties: {
              name: { type: :string, nullable: true },
              domain: { type: :string, nullable: true },
              url: { type: :string, nullable: true }
            }
          },
          ProviderConnectionAccounts: {
            type: :object,
            required: %w[total_count linked_count unlinked_count linked_account_ids],
            properties: {
              total_count: { type: :integer, minimum: 0 },
              linked_count: { type: :integer, minimum: 0 },
              unlinked_count: { type: :integer, minimum: 0 },
              linked_account_ids: {
                type: :array,
                items: { type: :string, format: :uuid },
                uniqueItems: true,
                description: "Linked account IDs accessible to the authenticated user. Counts remain connection-wide and may exceed the number of visible IDs."
              }
            }
          },
          ProviderConnectionSyncLatest: {
            type: :object,
            required: %w[id status created_at],
            properties: {
              id: { type: :string, format: :uuid },
              status: { type: :string },
              created_at: { type: :string, format: :'date-time' },
              syncing_at: { type: :string, format: :'date-time', nullable: true },
              completed_at: { type: :string, format: :'date-time', nullable: true },
              failed_at: { type: :string, format: :'date-time', nullable: true },
              error: {
                type: :object,
                nullable: true,
                description: "Sanitized latest sync error summary. Null when the latest sync is not failed or stale.",
                required: %w[present],
                properties: {
                  present: { type: :boolean, description: "Always true when this object is present." },
                  message: { type: :string, nullable: true, description: "Stable sanitized error category message; raw provider error text is never exposed." }
                }
              }
            }
          },
          ProviderConnectionSync: {
            type: :object,
            required: %w[syncing],
            properties: {
              syncing: { type: :boolean },
              status_summary: { type: :string, nullable: true },
              last_synced_at: { type: :string, format: :'date-time', nullable: true },
              latest: {
                allOf: [ { '$ref' => '#/components/schemas/ProviderConnectionSyncLatest' } ],
                nullable: true
              }
            }
          },
          ProviderConnection: {
            type: :object,
            required: %w[id provider provider_type name status requires_update credentials_configured scheduled_for_deletion pending_account_setup institution accounts sync created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              provider: { type: :string },
              provider_type: { type: :string },
              name: { type: :string },
              status: { type: :string, nullable: true },
              requires_update: { type: :boolean, nullable: true, description: "False when the provider item does not expose this status." },
              credentials_configured: { type: :boolean, nullable: true, description: "False when credential readiness is unknown." },
              scheduled_for_deletion: { type: :boolean, nullable: true, description: "False when the provider item does not expose this status." },
              pending_account_setup: { type: :boolean, nullable: true, description: "False when account setup state is unknown." },
              institution: { '$ref' => '#/components/schemas/ProviderConnectionInstitution' },
              accounts: { '$ref' => '#/components/schemas/ProviderConnectionAccounts' },
              sync: { '$ref' => '#/components/schemas/ProviderConnectionSync' },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          ProviderConnectionCollection: {
            type: :object,
            required: %w[data],
            properties: {
              data: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ProviderConnection' }
              }
            }
          },
          ImportRowMapping: {
            type: :object,
            required: %w[key type value create_when_empty creatable mappable],
            properties: {
              key: { type: :string, nullable: true },
              type: { type: :string },
              value: { type: :string, nullable: true },
              create_when_empty: { type: :boolean },
              creatable: { type: :boolean },
              mappable: {
                type: :object,
                nullable: true,
                properties: {
                  id: { type: :string, format: :uuid },
                  type: { type: :string },
                  name: { type: :string, nullable: true }
                }
              }
            }
          },
          ImportRowDiagnostic: {
            type: :object,
            required: %w[id row_number valid errors fields mappings],
            properties: {
              id: { type: :string, format: :uuid },
              row_number: { type: :integer, minimum: 1 },
              valid: { type: :boolean },
              errors: {
                type: :array,
                items: { type: :string }
              },
              fields: {
                type: :object,
                properties: {
                  account: { type: :string, nullable: true },
                  date: { type: :string, nullable: true },
                  qty: { type: :string, nullable: true },
                  ticker: { type: :string, nullable: true },
                  exchange_operating_mic: { type: :string, nullable: true },
                  price: { type: :string, nullable: true },
                  amount: { type: :string, nullable: true },
                  currency: { type: :string, nullable: true },
                  name: { type: :string, nullable: true },
                  category: { type: :string, nullable: true },
                  tags: { type: :string, nullable: true },
                  entity_type: { type: :string, nullable: true },
                  notes: { type: :string, nullable: true },
                  active: { type: :boolean, nullable: true },
                  effective_date: { type: :string, nullable: true },
                  conditions: { type: :string, nullable: true },
                  actions: { type: :string, nullable: true }
                }
              },
              mappings: {
                type: :object,
                properties: {
                  account: { '$ref' => '#/components/schemas/ImportRowMapping' },
                  category: { '$ref' => '#/components/schemas/ImportRowMapping' },
                  account_type: { '$ref' => '#/components/schemas/ImportRowMapping' },
                  tags: {
                    type: :array,
                    items: { '$ref' => '#/components/schemas/ImportRowMapping' }
                  }
                }
              }
            }
          },
          ImportRowDiagnosticCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                items: { '$ref' => '#/components/schemas/ImportRowDiagnostic' }
              },
              meta: {
                type: :object,
                required: %w[current_page total_pages total_count per_page],
                properties: {
                  current_page: { type: :integer, minimum: 1 },
                  next_page: { type: :integer, nullable: true },
                  prev_page: { type: :integer, nullable: true },
                  total_pages: { type: :integer, minimum: 0 },
                  total_count: { type: :integer, minimum: 0 },
                  per_page: { type: :integer, minimum: 1 }
                }
              }
            }
          },
          SyncableSummary: {
            type: :object,
            required: %w[type id],
            properties: {
              type: { type: :string },
              id: { type: :string, format: :uuid },
              name: { type: :string, nullable: true }
            }
          },
          SyncErrorSummary: {
            type: :object,
            required: %w[message],
            properties: {
              message: { type: :string }
            }
          },
          SyncResource: {
            type: :object,
            required: %w[id status in_progress terminal syncable children_count created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              status: { type: :string, enum: %w[pending syncing completed failed stale] },
              in_progress: { type: :boolean },
              terminal: { type: :boolean },
              syncable: { '$ref' => '#/components/schemas/SyncableSummary' },
              parent_id: { type: :string, format: :uuid, nullable: true },
              children_count: { type: :integer, minimum: 0 },
              window_start_date: { type: :string, format: :date, nullable: true },
              window_end_date: { type: :string, format: :date, nullable: true },
              pending_at: { type: :string, format: :'date-time', nullable: true },
              syncing_at: { type: :string, format: :'date-time', nullable: true },
              completed_at: { type: :string, format: :'date-time', nullable: true },
              failed_at: { type: :string, format: :'date-time', nullable: true },
              error: { nullable: true, allOf: [ { '$ref' => '#/components/schemas/SyncErrorSummary' } ] },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          SyncResponse: {
            type: :object,
            required: %w[data],
            properties: {
              data: { nullable: true, allOf: [ { '$ref' => '#/components/schemas/SyncResource' } ] }
            }
          },
          SyncCollection: {
            type: :object,
            required: %w[data meta],
            properties: {
              data: {
                type: :array,
                maxItems: 100,
                items: { '$ref' => '#/components/schemas/SyncResource' }
              },
              meta: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Trade: {
            type: :object,
            required: %w[id date amount currency name qty price account created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              date: { type: :string, format: :date },
              amount: { type: :string },
              currency: { type: :string },
              name: { type: :string },
              notes: { type: :string, nullable: true },
              qty: { type: :string },
              price: { type: :string },
              investment_activity_label: { type: :string, nullable: true },
              fee: { type: :string, description: 'Fee charged on the trade, formatted like price' },
              fee_decimal: { type: :string, description: 'Fee as the exact stored, unrounded, locale-independent decimal string. A purchase fee adds to the cost and a sale fee comes off the proceeds' },
              exchange_rate: {
                type: :number,
                nullable: true,
                description: "Rate to the account's currency stored on the trade, such as one reported by the provider. The cost basis applies it to price and fee, from currency; the cash balance applies it to amount, from amount_currency. The two match unless an edit changed only the amount's currency. It was recorded for currency; when amount_currency differs, the cash balance reuses it unchanged. Null when none is stored or both currencies are the account's."
              },
              amount_currency: {
                type: :string,
                description: "Currency of the trade's amount (the entry's), which the cash balance converts from with exchange_rate. It can differ from currency, the trade's own."
              },
              lot_source_trade_id: { type: :string, format: :uuid, nullable: true, description: 'For a sale, the trade whose lot it names to sell from first. It applies only while the account sells by FIFO; an account that sells by average keeps it but sells from the pooled average.' },
              account: { '$ref' => '#/components/schemas/Account' },
              security: {
                type: :object,
                nullable: true,
                properties: {
                  id: { type: :string, format: :uuid },
                  ticker: { type: :string },
                  name: { type: :string, nullable: true }
                }
              },
              category: {
                type: :object,
                nullable: true,
                properties: {
                  id: { type: :string, format: :uuid },
                  name: { type: :string }
                }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          TradeCollection: {
            type: :object,
            required: %w[trades pagination],
            properties: {
              trades: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Trade' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Holding: {
            type: :object,
            required: %w[id date qty price amount currency account security created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              date: { type: :string, format: :date },
              qty: { type: :string, description: 'Quantity of shares held' },
              price: { type: :string, description: 'Formatted price per share' },
              amount: { type: :string },
              currency: { type: :string },
              cost_basis_source: { type: :string, nullable: true },
              account: { '$ref' => '#/components/schemas/Account' },
              security: {
                type: :object,
                required: %w[id ticker name],
                properties: {
                  id: { type: :string, format: :uuid },
                  ticker: { type: :string },
                  name: { type: :string, nullable: true }
                }
              },
              avg_cost: { type: :string, nullable: true },
              lots: {
                type: :array,
                nullable: true,
                description: "The position's open lots, the opening lot first and then by acquisition. Present only on the position's latest row, while its lots add up to the holding; null otherwise.",
                items: { '$ref' => '#/components/schemas/HoldingLot' }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          HoldingLot: {
            type: :object,
            required: %w[id opening qty manual_cost],
            properties: {
              id: { type: :string, format: :uuid },
              opening: { type: :boolean, description: 'Units held before the first imported trade' },
              acquired_on: { type: :string, format: :date, nullable: true, description: 'Null for the opening lot' },
              qty: { type: :string, description: 'Units of the lot still held' },
              unit_cost: { type: :string, nullable: true, description: 'Formatted cost per unit; null when unknown' },
              manual_cost: { type: :boolean, description: 'Whether the cost was set by the user' },
              trade_id: { type: :string, format: :uuid, nullable: true, description: 'The trade that acquired the lot; null for the opening lot' }
            }
          },
          HoldingCollection: {
            type: :object,
            required: %w[holdings pagination],
            properties: {
              holdings: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Holding' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          Security: {
            type: :object,
            required: %w[id ticker kind offline created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              ticker: { type: :string },
              name: { type: :string, nullable: true },
              kind: { type: :string, enum: %w[standard cash] },
              country_code: { type: :string, nullable: true },
              exchange_mic: { type: :string, nullable: true },
              exchange_acronym: { type: :string, nullable: true },
              exchange_operating_mic: { type: :string, nullable: true },
              exchange_name: { type: :string, nullable: true },
              offline: { type: :boolean },
              offline_reason: { type: :string, nullable: true },
              website_url: { type: :string, nullable: true },
              logo_url: { type: :string, nullable: true },
              first_provider_price_on: { type: :string, format: :date, nullable: true },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          SecurityCollection: {
            type: :object,
            required: %w[securities pagination],
            properties: {
              securities: {
                type: :array,
                items: { '$ref' => '#/components/schemas/Security' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          SecurityPrice: {
            type: :object,
            required: %w[id date price price_amount currency provisional carried_forward security created_at updated_at],
            properties: {
              id: { type: :string, format: :uuid },
              date: { type: :string, format: :date },
              price: { type: :string, description: 'Formatted security price' },
              price_amount: { type: :string, description: 'Exact decimal security price' },
              currency: { type: :string },
              provisional: { type: :boolean },
              carried_forward: { type: :boolean, description: 'The price repeats an earlier one: no quote was available for this date. A non-provisional price stored before this field was added reads false even when it repeats an earlier one' },
              security: {
                type: :object,
                required: %w[id ticker],
                properties: {
                  id: { type: :string, format: :uuid },
                  ticker: { type: :string },
                  name: { type: :string, nullable: true },
                  exchange_operating_mic: { type: :string, nullable: true }
                }
              },
              created_at: { type: :string, format: :'date-time' },
              updated_at: { type: :string, format: :'date-time' }
            }
          },
          SecurityPriceCollection: {
            type: :object,
            required: %w[security_prices pagination],
            properties: {
              security_prices: {
                type: :array,
                items: { '$ref' => '#/components/schemas/SecurityPrice' }
              },
              pagination: { '$ref' => '#/components/schemas/Pagination' }
            }
          },
          SecurityPriceImportRequest: {
            type: :object,
            required: %w[security_id prices],
            properties: {
              security_id: { type: :string, format: :uuid, description: 'An offline security no provider has ever matched (no offline_reason or price_provider), traded in an account the caller can write to, or held in a linked one' },
              prices: {
                type: :array,
                minItems: 1,
                maxItems: 1000,
                description: 'Daily closes, all in one currency. A date already stored is replaced.',
                items: {
                  type: :object,
                  required: %w[date price currency],
                  properties: {
                    date: { type: :string, format: :date, description: 'Not after today in the family time zone' },
                    price: { type: :string, description: 'Positive decimal with at most 4 decimal places', example: '12.3400' },
                    currency: { type: :string, description: "ISO 4217 code; must match the security's existing prices, or the caller's trades in it" }
                  }
                }
              }
            }
          },
          SecurityPriceImportResult: {
            type: :object,
            required: %w[security_id currency created updated start_date end_date],
            properties: {
              security_id: { type: :string, format: :uuid },
              currency: { type: :string },
              created: { type: :integer },
              updated: { type: :integer },
              start_date: { type: :string, format: :date },
              end_date: { type: :string, format: :date }
            }
          },
          SecurityPriceImportError: {
            type: :object,
            required: %w[error errors],
            properties: {
              error: { type: :string },
              message: { type: :string },
              errors: {
                type: :array,
                items: {
                  type: :object,
                  required: %w[index message],
                  properties: {
                    index: { type: :integer, nullable: true, description: 'Position of the offending row in prices, or null for the request as a whole' },
                    message: { type: :string }
                  }
                }
              }
            }
          },
          Money: {
            type: :object,
            required: %w[amount currency formatted],
            properties: {
              amount: { type: :string, description: 'Numeric amount as string' },
              currency: { type: :string, description: 'ISO 4217 currency code' },
              formatted: { type: :string, description: 'Locale-formatted money string' }
            }
          },
          FinancialPeriod: {
            type: :object, required: %w[start_date end_date],
            properties: { start_date: { type: :string, format: :date }, end_date: { type: :string, format: :date } }
          },
          SpendingPoint: {
            type: :object, required: %w[date amount],
            properties: { date: { type: :string, format: :date }, amount: { type: :string, description: 'Cumulative decimal amount in family currency' } }
          },
          CashFlowSankey: {
            type: :object, required: %w[basis income spending net_savings nodes links],
            description: 'Refunds net within each category. Parent direct amounts exclude child totals before partitioning by direction. Graph income/spending may differ from gross monthly totals; net savings agrees. Decimal strings retain FX precision. Empty flow has empty nodes and links.',
            properties: {
              basis: { type: :string, enum: %w[net_by_category net_by_account], description: 'net_by_account (group_by=account) replaces the Cash Flow node with one account node per account, each balanced by Surplus or Deficit. Where an account in surplus paid one in deficit by confirmed transfer in the period, that amount is a link between the two account nodes instead' },
              income: { type: :string }, spending: { type: :string }, net_savings: { type: :string },
              invested: { type: :string, description: "Money moved into investment accounts, shown as its own node. Zero unless the family does not count investing as spending" },
              nodes: { type: :array, items: {
                type: :object, required: %w[id name kind value percentage category_id filter_value color],
                properties: {
                  id: { type: :string, description: 'Stable direction-prefixed category identifier or structural identifier' },
                  name: { type: :string }, kind: { type: :string, enum: %w[income expense cash_flow account surplus deficit invested] },
                  value: { type: :string, description: 'Nonnegative decimal in envelope currency' },
                  percentage: { type: :string, description: 'Percentage of parent, or side total for root categories; structural balancing nodes use central capacity' },
                  category_id: { type: :string, format: :uuid, nullable: true },
                  filter_value: { type: :string, nullable: true, description: 'Web transaction category filter; null means no category drill-down' },
                  color: { type: :string, nullable: true, description: 'User category color; structural colors belong to the client' }
                }
              } },
              links: { type: :array, items: {
                type: :object, required: %w[source target value percentage],
                properties: {
                  source: { type: :integer, minimum: 0, description: 'Zero-based nodes index' },
                  target: { type: :integer, minimum: 0, description: 'Zero-based nodes index' },
                  value: { type: :string, description: 'Positive decimal in envelope currency' }, percentage: { type: :string }
                }
              } }
            }
          },
          CashFlowGraph: {
            type: :object, required: %w[as_of time_zone currency period sankey],
            properties: {
              as_of: { type: :string, format: :date }, time_zone: { type: :string }, currency: { type: :string },
              period: { '$ref' => '#/components/schemas/FinancialPeriod' },
              sankey: { '$ref' => '#/components/schemas/CashFlowSankey' }
            }
          },
          SpendingVsNormalCategory: {
            type: :object, required: %w[id name color filter_value total normal change ratio],
            properties: {
              id: { type: :string, format: :uuid, nullable: true, description: 'Null for the synthetic Uncategorized category. A parent\'s own spending is listed among its subcategories with the parent\'s id' },
              name: { type: :string }, color: { type: :string, nullable: true },
              filter_value: { type: :string, description: 'Value for the transactions category filter' },
              total: { type: :string, description: 'Net spending in the period (expense minus refunds), at least zero' },
              normal: { type: :string, nullable: true, description: 'Finished period: net spending over the baseline period, scaled to the period length. Unfinished period (in_progress): average net spending over the same number of days from earlier month starts. Null without enough history' },
              change: { type: :string, nullable: true, description: 'total minus normal' },
              ratio: { type: :string, nullable: true, description: 'Fractional change against normal (0.5 = 50% more). Null without a positive normal' },
              direct: { type: :boolean, description: 'Present on subcategories only: true for the parent\'s own spending, booked on the parent rather than a subcategory' },
              subcategories: { type: :array, items: { '$ref' => '#/components/schemas/SpendingVsNormalCategory' }, description: 'Present on parent categories only; adds up to the parent total' }
            }
          },
          SpendingVsNormal: {
            type: :object, required: %w[currency period in_progress baseline_period comparable total normal_total categories],
            properties: {
              currency: { type: :string },
              period: { '$ref' => '#/components/schemas/FinancialPeriod' },
              in_progress: { type: :boolean, description: 'The period has not ended: it is cut to today, and normal is the average of the same number of days from each of up to 12 earlier month starts' },
              baseline_period: {
                type: :object, nullable: true, required: %w[start_date end_date],
                properties: { start_date: { type: :string, format: :date }, end_date: { type: :string, format: :date } },
                description: 'Up to a year before the period, from the first counted transaction. Null with under 28 days of history'
              },
              comparable: { type: :boolean },
              total: { type: :string }, normal_total: { type: :string, nullable: true },
              categories: { type: :array, items: { '$ref' => '#/components/schemas/SpendingVsNormalCategory' }, description: 'Parent categories, largest total first' }
            }
          },
          CashFlow: {
            type: :object,
            required: %w[month as_of time_zone currency period income spending net_savings savings_rate spending_comparison],
            properties: {
              month: { type: :string, format: :date }, as_of: { type: :string, format: :date },
              time_zone: { type: :string }, currency: { type: :string },
              period: { '$ref' => '#/components/schemas/FinancialPeriod' },
              income: { type: :string }, spending: { type: :string }, net_savings: { type: :string },
              sankey: { '$ref' => '#/components/schemas/CashFlowSankey' },
              savings_rate: { type: :string, nullable: true, description: 'Percentage points; null when income is nonpositive. May be negative.' },
              spending_comparison: {
                type: :object,
                required: %w[previous_period current_total comparison_total comparison_end_date delta current previous],
                properties: {
                  previous_period: { '$ref' => '#/components/schemas/FinancialPeriod' },
                  current_total: { type: :string }, comparison_total: { type: :string }, delta: { type: :string },
                  comparison_end_date: { type: :string, format: :date },
                  current: { type: :array, items: { '$ref' => '#/components/schemas/SpendingPoint' } },
                  previous: { type: :array, items: { '$ref' => '#/components/schemas/SpendingPoint' } }
                }
              }
            }
          },
          BalanceSheet: {
            type: :object,
            required: %w[currency net_worth assets liabilities],
            properties: {
              currency: { type: :string, description: 'Family primary currency' },
              net_worth: { '$ref' => '#/components/schemas/Money' },
              assets: { '$ref' => '#/components/schemas/Money' },
              liabilities: { '$ref' => '#/components/schemas/Money' }
            }
          },
          SuccessMessage: {
            type: :object,
            required: %w[message],
            properties: {
              message: { type: :string }
            }
          },
          ResetInitiatedResponse: {
            type: :object,
            required: %w[message status job_id family_id status_url],
            properties: {
              message: { type: :string },
              status: { type: :string, enum: %w[queued] },
              job_id: {
                type: :string,
                description: 'Informational Active Job identifier returned by the queue adapter; reset status is family-scoped, not job-scoped.'
              },
              family_id: { type: :string, format: :uuid, description: 'UUID of the family being reset.' },
              status_url: { type: :string }
            }
          },
          ResetStatusResponse: {
            type: :object,
            required: %w[status family_id reset_complete counts],
            properties: {
              status: {
                type: :string,
                enum: %w[complete data_remaining],
                description: 'Counts-based family reset status at response time.'
              },
              family_id: { type: :string, format: :uuid, description: 'UUID of the family whose reset target counts were checked.' },
              reset_complete: {
                type: :boolean,
                description: 'True when all reset target counts are zero at response time. This is a family data snapshot, not a durable per-job completion record.'
              },
              counts: {
                type: :object,
                required: reset_count_keys,
                additionalProperties: { type: :integer, minimum: 0 },
                properties: reset_count_keys.index_with { { type: :integer, minimum: 0 } }
              }
            }
          }
        }
      }
    }
  }

  config.openapi_specs["openapi.yaml"][:components][:schemas].merge!(
    JSON.parse(Rails.root.join("docs/api/financekit/schemas.json").read)
  )

  config.openapi_format = :yaml
end
