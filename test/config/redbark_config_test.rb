require "test_helper"

class RedbarkConfigTest < ActiveSupport::TestCase
  setup { @previous = Rails.configuration.x.redbark.to_h }
  teardown { @previous.each { |key, value| Rails.configuration.x.redbark[key] = value } }

  test "connections use API v2 unless v1 is asked for" do
    { nil => "v2", "" => "v2", "v2" => "v2", " V1 " => "v1", "1" => "v2" }.each do |value, version|
      ClimateControl.modify(REDBARK_API_VERSION: value) { load Rails.root.join("config/initializers/redbark.rb") }

      assert_equal version, Rails.configuration.x.redbark.api_version, "for #{value.inspect}"
    end
  end
end
