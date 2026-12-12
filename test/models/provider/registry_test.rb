require "test_helper"

class Provider::RegistryTest < ActiveSupport::TestCase
  test "providers filters out nil values when provider is not configured" do
    Provider::Registry.stubs(:rentcast).returns(nil)
    Provider::Registry.stubs(:realie).returns(nil)
    Provider::Registry.stubs(:chimnie).returns(nil)
    Provider::Registry.stubs(:terrascoutx).returns(nil)

    assert_equal [], Provider::Registry.for_concept(:property_valuations).providers
  end

  test "providers returns configured providers" do
    rentcast = mock("rentcast_provider")
    Provider::Registry.stubs(:rentcast).returns(rentcast)
    Provider::Registry.stubs(:realie).returns(nil)
    Provider::Registry.stubs(:chimnie).returns(nil)
    Provider::Registry.stubs(:terrascoutx).returns(nil)

    assert_equal [ rentcast ], Provider::Registry.for_concept(:property_valuations).providers
  end

  test "get_provider raises error when provider not found for concept" do
    registry = Provider::Registry.for_concept(:property_valuations)

    error = assert_raises(Provider::Registry::Error) do
      registry.get_provider(:nonexistent)
    end

    assert_match(/Provider 'nonexistent' not found for concept: property_valuations/, error.message)
  end

  test "LLM providers are no longer in the registry: AI runs through Ai::Router" do
    assert_not_includes Provider::Registry::CONCEPTS, :llm
    assert_raises(Provider::Registry::Error) { Provider::Registry.get_provider(:openai) }
  end
end
