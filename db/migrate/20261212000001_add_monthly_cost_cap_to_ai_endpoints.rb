# An optional monthly spending limit, in US dollars, on everyone's spend on an endpoint's key.
class AddMonthlyCostCapToAiEndpoints < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_endpoints, :monthly_cost_cap, :decimal, precision: 10, scale: 2
  end
end
