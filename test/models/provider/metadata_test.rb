require "test_helper"

class Provider::MetadataTest < ActiveSupport::TestCase
  test "registered provider metadata only uses kinds" do
    Provider::Metadata::REGISTRY.each_value do |metadata|
      assert metadata.key?(:kinds)
      refute metadata.key?(:kind)
    end
  end

  test "registered provider metadata keeps fallback colors out of raw tailwind classes" do
    Provider::Metadata::REGISTRY.each_value do |metadata|
      refute metadata.key?(:logo_bg)
      assert_match(/\A#[0-9a-f]{6}\z/i, metadata[:logo_color]) if metadata[:logo_color].present?
    end
  end
end
