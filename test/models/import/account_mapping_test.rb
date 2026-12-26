require "test_helper"

class Import::AccountMappingTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @mapping = Import::AccountMapping.new(import: imports(:transaction), key: "Checking")
  end

  test "selectable_values leaves out archived accounts" do
    assert_includes @mapping.selectable_values, [ @account.name, @account.id ]

    @account.update!(archived: true)

    assert_not_includes @mapping.selectable_values, [ @account.name, @account.id ]
  end

  test "selectable_values keeps an archived account that is already chosen" do
    @account.update!(archived: true)
    @mapping.mappable = @account

    assert_includes @mapping.selectable_values, [ @account.name, @account.id ]
  end
end
