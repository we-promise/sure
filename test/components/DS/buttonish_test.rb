require "test_helper"

class DS::ButtonishTest < ViewComponent::TestCase
  # Tailwind v4 only applies `hover:` on devices that can hover, so on a phone
  # the pressed (`active:`) style is the only feedback a tap gets. Every hover
  # colour a variant declares needs its pressed twin.
  DS::Button::VARIANTS.each_key do |variant|
    test "button variant #{variant} shows its hover style while pressed" do
      render_inline(DS::Button.new(variant: variant, text: "Save"))

      assert_pressed_twins page.find("button")[:class].split
    end
  end

  DS::Link::VARIANTS.each_key do |variant|
    test "link variant #{variant} shows its hover style while pressed" do
      render_inline(DS::Link.new(href: "/", variant: variant, text: "Open"))

      assert_pressed_twins page.find("a")[:class].split
    end
  end

  private
    def assert_pressed_twins(classes)
      hover_classes = classes.select { |c| c.split(":").include?("hover") }
      assert hover_classes.any?, "expected the variant to declare a hover style"

      hover_classes.each do |hover_class|
        pressed = hover_class.split(":").map { |part| part == "hover" ? "active" : part }.join(":")
        assert_includes classes, pressed
      end

      # Pressed colours come from design tokens, never the raw palette.
      classes.select { |c| c.split(":").include?("active") }.each do |pressed|
        refute_match(/-(gray|red|green|blue|yellow|orange|violet|indigo)-\d+\z/, pressed)
      end
    end
end
