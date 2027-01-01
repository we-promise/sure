# A chunked import finds the grants of an earlier chunk by their source ids.
class AllowEquityGrantImportSourceMappings < ActiveRecord::Migration[8.1]
  TYPES = %w[Account Category Tag Merchant RecurringTransaction RecurringOccurrence Transaction Budget Security Rule].freeze

  def up
    allow_types(TYPES + %w[EquityGrant])
  end

  def down
    execute "DELETE FROM import_source_mappings WHERE 'EquityGrant' IN (source_type, target_type)"
    allow_types(TYPES)
  end

  private
    def allow_types(types)
      %w[source_type target_type].each do |column|
        name = "chk_import_source_mappings_#{column}"
        remove_check_constraint :import_source_mappings, name: name
        add_check_constraint :import_source_mappings, "#{column} IN (#{types.map { |type| quote(type) }.join(", ")})", name: name
      end
    end
end
