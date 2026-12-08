require "test_helper"

class ProviderLogoTest < ViewComponent::TestCase
  test "renders only the fallback" do
    stub_metadata(logo_icon: "wallet", logo_text: "EX", logo_color: "#6b7280")

    render_inline(ProviderLogo.new(provider_key: :example))

    assert_no_selector "img"
    assert_selector "[aria-hidden='true'] svg"
  end

  test "prefers the icon over the initials in the fallback" do
    stub_metadata(logo_icon: "wallet", logo_text: "EX", logo_color: "#6b7280")

    render_inline(ProviderLogo.new(provider_key: :example))

    assert_selector "[aria-hidden='true'] svg"
    assert_no_text "EX"
  end

  test "falls back to the initials when there is no icon" do
    stub_metadata(logo_text: "EX", logo_color: "#6b7280")

    render_inline(ProviderLogo.new(provider_key: :example))

    assert_no_selector "svg"
    assert_selector "[aria-hidden='true']", text: "EX"
  end

  test "applies the size and shape classes to the container" do
    stub_metadata(domain: "example.com", logo_text: "EX", logo_color: "#6b7280")

    render_inline(ProviderLogo.new(provider_key: :example, class_name: "w-9 h-9 rounded-lg"))

    assert_selector "span.w-9.h-9.rounded-lg > span[aria-hidden='true']"
    assert_no_selector "img"
  end

  private
    def stub_metadata(**metadata)
      Provider::Metadata.stubs(:for).with(:example).returns(metadata)
    end
end
