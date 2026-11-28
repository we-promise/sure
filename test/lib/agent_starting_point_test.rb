require "test_helper"

# docs/agents/starting-point.md is the single source of truth for the "Give
# your agent a starting point" instructions. The plugin skills and the
# onboarding textarea both use it, so keep its placeholder and the routes it
# names in step with the app.
class AgentStartingPointTest < ActiveSupport::TestCase
  STARTING_POINT = Rails.root.join("docs/agents/starting-point.md")

  test "uses a single base_url placeholder and no other placeholders" do
    source = File.read(STARTING_POINT)

    assert_includes source, "{{base_url}}"
    assert_equal [ "base_url" ], source.scan(/\{\{(.*?)\}\}/).flatten.uniq
  end

  test "rendered instructions name the real MCP, OAuth and settings routes" do
    rendered = File.read(STARTING_POINT).gsub("{{base_url}}", "https://finance.example.test")

    refute_includes rendered, "{{"
    assert_includes rendered, "https://finance.example.test/mcp"
    assert_includes rendered, "https://finance.example.test/settings/mcp"
    assert_includes rendered, "https://finance.example.test/.well-known/oauth-protected-resource"
    assert_includes rendered, "https://finance.example.test/register"
    assert_includes rendered, "`sure-cli config set api_url 'https://finance.example.test'`"

    routes = Rails.application.routes
    assert_equal({ controller: "mcp", action: "handle" }, routes.recognize_path("/mcp", method: :post))
    assert_equal({ controller: "settings/mcp", action: "show" }, routes.recognize_path("/settings/mcp"))
    assert_equal({ controller: "oauth_registration", action: "create" }, routes.recognize_path("/register", method: :post))
  end

  test "keeps the permission boundaries" do
    source = File.read(STARTING_POINT)

    assert_includes source, "review_transfer"
    assert_includes source, "preview_token"
    assert_includes source, "ask me to paste passwords, API keys, or tokens into chat"
    assert_includes source, "explicit approval"
    assert_includes source, "summarize my spending last month"
  end

  test "plugin skills point at the shared file instead of copying it" do
    pointer = "docs/agents/starting-point.md"

    %w[sure-get-started sure-mcp sure-api sure-self-host].each do |skill|
      body = File.read(Rails.root.join("plugins/sure/skills/#{skill}/SKILL.md"))

      assert_includes body, pointer, "#{skill} should reference #{pointer}"
      refute_includes body, "Help me get started with Sure", "#{skill} should not duplicate the prompt"
    end
  end
end
