require "test_helper"

# docs/agents/starting-point.md is the single source of truth for the "Give
# your agent a starting point" instructions. The plugin ships a copy and the
# onboarding textarea reads the docs copy, so keep its placeholder, routes,
# and both files in step with the app.
class AgentStartingPointTest < ActiveSupport::TestCase
  STARTING_POINT = Rails.root.join("docs/agents/starting-point.md")
  PLUGIN_STARTING_POINT = Rails.root.join("plugins/sure/skills/sure-get-started/starting-point.md")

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

    setup_reply = source.split(/^## MCP setup reply\r?$/, 2).fetch(1, "")
    assert_match(/Start OAuth from the MCP client/, setup_reply)
    assert_includes setup_reply, "OAuth grants read/write access (`read_write`)."
    assert_match(/browser.*approve read\/write access on Sure's OAuth consent screen/, setup_reply)
    assert_includes setup_reply, "Approving the connection does not approve future writes."
    assert_includes source, "review_transfer"
    assert_includes source, "preview_token"
    assert_includes source, "ask me to paste passwords, API keys, or tokens into chat"
    assert_includes source, "explicit approval"
    assert_includes source, "summarize my spending last month"
  end

  test "plugin skills point at the bundled copy instead of duplicating the prompt" do
    %w[sure-get-started sure-mcp sure-api sure-self-host].each do |skill|
      body = File.read(Rails.root.join("plugins/sure/skills/#{skill}/SKILL.md"))

      assert_includes body, "starting-point.md", "#{skill} should reference starting-point.md"
      refute_includes body, "Help me get started with Sure", "#{skill} should not duplicate the prompt"
    end

    pointer = "sure-get-started/starting-point.md"
    %w[sure-mcp sure-api sure-self-host].each do |skill|
      body = File.read(Rails.root.join("plugins/sure/skills/#{skill}/SKILL.md"))
      assert_includes body, pointer, "#{skill} should point at the bundled copy"
    end
  end

  test "plugin ships a byte-identical copy of the starting-point instructions" do
    assert_equal File.binread(STARTING_POINT), File.binread(PLUGIN_STARTING_POINT)
  end

  test "Codex plugin ships a literal default MCP endpoint" do
    plugin = Rails.root.join("plugins/sure")
    manifest = JSON.parse(File.read(plugin.join(".codex-plugin/plugin.json")))
    config = JSON.parse(File.read(plugin.join(manifest.fetch("mcpServers"))))

    assert_equal "http://localhost:3000/mcp", config.fetch("mcpServers").fetch("sure").fetch("url")
  end
end
