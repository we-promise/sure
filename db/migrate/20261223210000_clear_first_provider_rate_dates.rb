# ExchangeRate::Importer recorded the earliest date it had asked for as the
# start of the provider's history, so older rates were never imported. A
# recorded date does not say which of the two it is, so all are cleared; the
# next import that finds the provider's history starting late records it again.
class ClearFirstProviderRateDates < ActiveRecord::Migration[8.1]
  def up
    execute "UPDATE exchange_rate_pairs SET first_provider_rate_on = NULL WHERE first_provider_rate_on IS NOT NULL"
  end

  def down
    # The cleared dates cannot be told apart, and imports record them again.
  end
end
