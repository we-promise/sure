# frozen_string_literal: true

require "test_helper"

# `icon` maps its `color:` argument through ApplicationHelper::ICON_COLORS. An
# unsupported key resolves to nil and class_names drops it, so the icon renders
# with no colour class and no error is raised. These tests keep the call sites
# and the supported list in step.
class IconColorsTest < ActiveSupport::TestCase
  SOURCE_GLOB = Rails.root.join("app/**/*.{erb,rb}").to_s
  # Guards against a regex that silently stops matching: the suite is only
  # meaningful if it still finds the call sites it is meant to police.
  MINIMUM_COLORED_CALL_SITES = 100

  # A call runs to its closing parenthesis or, without parentheses, to the end
  # of the tag or of the last line that does not end in a comma. A comment may
  # follow that comma.
  ICON_CALL = /\bicon(?:(?<parens>\((?:[^()]|\g<parens>)*\))| (?:,\s*(?:#[^\n]*)?\n|(?!%>)[^\n])*)/
  # A literal colour: "info", 'info' or :info.
  LITERAL_COLOR = /\bcolor:\s*(?:(?<quote>["'])(?<string>[\w-]+)\k<quote>|:(?<symbol>\w+))/

  test "every icon call site passes a supported color" do
    violations = []
    colored_call_sites = 0

    Dir.glob(SOURCE_GLOB).sort.each do |path|
      icon_colors(File.read(path, encoding: "UTF-8")).each do |key|
        colored_call_sites += 1
        next if ApplicationHelper::ICON_COLORS.key?(key.to_sym)

        violations << "#{path.delete_prefix("#{Rails.root}/")}: color: \"#{key}\""
      end
    end

    assert_operator colored_call_sites, :>=, MINIMUM_COLORED_CALL_SITES,
      "only found #{colored_call_sites} icon call sites with a color; the scan is probably broken"

    assert_empty violations,
      "icon colors must be one of #{ApplicationHelper::ICON_COLORS.keys.join(", ")}:\n#{violations.join("\n")}"
  end

  test "the scan reads the whole call in either quote style" do
    assert_equal %w[blue-600], icon_colors(%(<%= icon(\n  "info",\n  size: "sm",\n  color: "blue-600"\n) %>))
    assert_equal %w[blue-600], icon_colors(%(<%= icon "info",\n      color: "blue-600" %>))
    assert_equal %w[blue-600], icon_colors(%(<%= icon "info", color: 'blue-600' %>))
    assert_equal %w[gray], icon_colors(%(<%= icon(name_for(item), color: :gray) %>))
    assert_equal %w[blue-600], icon_colors(%(icon "info", # status glyph\n  color: "blue-600"))
    assert_equal %w[blue-600], icon_colors(%(<%= icon("info", color:\n  "blue-600") %>))
  end

  test "the scan stops where the call ends" do
    assert_empty icon_colors(%(<%= icon("info") %>\n<%= render DS::Pill.new(color: "violet") %>))
    assert_empty icon_colors(%(<%= icon "info" %><%= render DS::Pill.new(color: "violet") %>))
    assert_empty icon_colors(%(icon "info"\npill color: "violet"))
  end

  test "every supported color resolves to a functional token" do
    ApplicationHelper::ICON_COLORS.each_value do |token|
      assert_match(/\Atext-(secondary|inverse|success|warning|destructive|info|current)\z/, token,
        "#{token} is not a functional design-system token")
    end
  end

  private
    def icon_colors(source)
      source.to_enum(:scan, ICON_CALL).flat_map do
        $~[0].to_enum(:scan, LITERAL_COLOR).map { $~[:string] || $~[:symbol] }
      end
    end
end
