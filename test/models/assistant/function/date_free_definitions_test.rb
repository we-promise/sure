require "test_helper"

# The model reads every tool's definition, so a date in one would change chat requests, and chat
# evals with a fixed reference date, from day to day.
class Assistant::Function::DateFreeDefinitionsTest < ActiveSupport::TestCase
  test "no tool's definition depends on today's date" do
    Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/models/assistant/function").to_s)
    user = users(:family_admin)
    definitions = [ Time.zone.local(2026, 5, 3), Time.zone.local(2027, 1, 28) ].map do |today|
      travel_to(today) { Assistant::Function.subclasses.select { _1.name.present? }.to_h { |tool| [ tool.name, tool.new(user).to_definition ] } }
    end

    assert_operator definitions.first.size, :>, 40
    definitions.first.each { |name, definition| assert_equal definition, definitions.second[name], name }
  end
end
