class AddHouseholdHeadersToAiEndpoints < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_endpoints, :server_key_headers, :jsonb
    add_column :ai_endpoint_credentials, :extra_headers, :jsonb
  end
end
