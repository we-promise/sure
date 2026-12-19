require "test_helper"

class CableConfigTest < ActiveSupport::TestCase
  test "production broadcasts through Redis unless CABLE_ADAPTER selects Solid Cable" do
    with_env_overrides("CABLE_ADAPTER" => nil) do
      assert_equal "redis", production_adapter
    end

    with_env_overrides("CABLE_ADAPTER" => "") do
      assert_equal "redis", production_adapter
    end

    with_env_overrides("CABLE_ADAPTER" => "solid_cable") do
      assert_equal "solid_cable", production_adapter
    end
  end

  private
    def production_adapter
      Rails.application.config_for(:cable, env: "production")[:adapter]
    end
end
