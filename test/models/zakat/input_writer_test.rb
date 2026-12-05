require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::InputWriterTest < ActiveSupport::TestCase
  include ZakatTestData

  test "a stale edit cannot overwrite an existing confirmation or increment its revision" do
    user = users(:empty)
    writer = zakat_writer(user, Date.current)
    writer.save_date(currency: "USD", inventory_complete: false)
    assert_raises(Zakat::InputWriter::StaleRevision) { writer.save_date(currency: "EUR", inventory_complete: true) }

    profile = Zakat::Profile.find_by!(user: user)
    assert_equal 1, profile.input_revision
    assert_equal "USD", profile.date_inputs.sole.currency
    assert_equal false, profile.date_inputs.sole.inventory_complete
  end

  test "rejects attempts to post derived totals or policy identifiers" do
    user = users(:empty)
    assert_raises(ArgumentError) { zakat_writer(user, Date.current).save_date(currency: "USD", policy_id: "forged") }
    assert_not Zakat::Profile.exists?(user: user)
  end
end
