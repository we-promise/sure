require "test_helper"

# The validations on ai_endpoints, ai_models and ai_routes (Ai::ConfigLoader turns them into
# errors naming the entry).
class AiConfigRecordsTest < ActiveSupport::TestCase
  test "a cloud endpoint needs https; a local one may use http" do
    cloud = AiEndpoint.new(name: "x", protocol: "compatible", location: "cloud", base_url: "http://api.example.test/v1")
    assert_not cloud.valid?
    assert cloud.errors.of_kind?(:base_url, :https_required)

    cloud.location = "local"
    assert cloud.valid?, cloud.errors.full_messages.to_sentence
  end

  test "a cloud URL needs a host, and a local endpoint needs a URL so it never falls back to a cloud API" do
    assert_not AiEndpoint.new(name: "x", protocol: "compatible", location: "cloud", base_url: "https:/v1").valid?
    assert AiEndpoint.new(name: "x", protocol: "compatible", location: "cloud").valid?

    local = AiEndpoint.new(name: "x", protocol: "jev", location: "local")
    assert_not local.valid?
    assert local.errors.of_kind?(:base_url, :blank)
  end

  test "an endpoint needs a known protocol and JSON mode" do
    assert_not AiEndpoint.new(name: "x", protocol: "smtp", location: "local").valid?
    assert_not AiEndpoint.new(name: "x", protocol: "compatible", location: "local", json_mode: "yaml").valid?
  end

  test "a model's capabilities and prices must be known and not negative" do
    model = ai_models(:qwen).dup
    model.name = "other"
    model.capabilities = %w[tools telepathy]
    model.input_cost_per_mtok = -1

    assert_not model.valid?
    assert model.errors.key?(:capabilities)
    assert model.errors.key?(:input_cost_per_mtok)
  end

  test "a model's number too big for its column is refused, not raised on save" do
    model = ai_models(:qwen)
    fields = %i[batch_size context_window embedding_dimensions max_output_tokens]

    assert_not model.update(fields.index_with(3_000_000_000))
    assert_equal fields, model.errors.attribute_names.sort
  end

  test "an endpoint's number too big for its column is refused, not raised on save" do
    endpoint = ai_endpoints(:gpu)

    assert_not endpoint.update(parallel_requests: 3_000_000_000, monthly_cost_cap: 100_000_000)
    assert_equal %i[monthly_cost_cap parallel_requests], endpoint.errors.attribute_names.sort
  end

  test "a price too big for its column is refused, not raised on save" do
    model = ai_models(:qwen)

    assert_not model.update(input_cost_per_mtok: 1_000_000)
    assert_equal %i[input_cost_per_mtok], model.errors.attribute_names
  end

  test "a route needs a real feature, a prompt that exists, and thinking for a reasoning effort" do
    route = AiRoute.new(feature: "categorize", position: 9, ai_model: ai_models(:qwen))
    assert route.valid?, route.errors.full_messages.to_sentence

    route.feature = "astrology"
    assert route.errors.tap { route.valid? }.key?(:feature)

    route.feature = "categorize"
    route.prompt = "no_such_prompt"
    route.reasoning_effort = "high"
    assert_not route.valid?
    assert route.errors.of_kind?(:prompt, :missing_prompt)
    assert route.errors.of_kind?(:reasoning_effort, :needs_thinking)
  end

  test "documents use one embedding model" do
    second = AiModel.create!(ai_endpoint: ai_endpoints(:embed), name: "bge-m3", capabilities: %w[embedding])

    route = AiRoute.new(feature: "embed", position: 1, ai_model: second)
    assert_not route.valid?
    assert route.errors.of_kind?(:position, :one_embedding_model)

    error = assert_raises(Ai::Config::Structure::Invalid) do
      Ai::Config::Structure.to_config({ "endpoints" => [ { "name" => "e", "protocol" => "compatible", "base_url" => "http://e.local/v1", "location" => "local",
                                                          "models" => [ { "name" => "a", "capabilities" => [ "embedding" ] }, { "name" => "b", "capabilities" => [ "embedding" ] } ] } ],
                                        "routes" => { "embed" => %w[e/a e/b] } })
    end
    assert_match(/embed takes one model/, error.message)
  end

  test "on the settings pages a route entry's model must have what the feature needs" do
    route = AiRoute.new(feature: "chat", position: 5, ai_model: ai_models(:nomic))
    assert route.valid?, "a config file may list it; the router skips it"
    assert_not route.valid?(:page)
    assert route.errors.of_kind?(:ai_model, :incapable)

    agent = AiRoute.new(feature: "categorize", position: 5, ai_model: ai_models(:openclaw))
    assert_not agent.valid?(:page)
    assert agent.errors.of_kind?(:ai_model, :agent_chat_only)
  end

  test "a list of only an agent, which a config file allows, is no capable model for anything but chat" do
    AiRoute.where(feature: %w[categorize chat]).delete_all
    AiRoute.create!(feature: "categorize", position: 0, ai_model: ai_models(:openclaw))
    AiRoute.create!(feature: "chat", position: 0, ai_model: ai_models(:openclaw))

    assert_equal :no_capable_model, Ai::Config.from_tables.route_status(:categorize)
    assert_equal :ok, Ai::Config.from_tables.route_status(:chat)
  end

  test "a PDF import entry needs to write or to transcribe, and a list of transcribers alone can't read PDFs" do
    reader = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "ocr-only", capabilities: %w[ocr])
    assert AiRoute.new(feature: "extract_pdf", position: 5, ai_model: reader).valid?(:page)
    assert_not AiRoute.new(feature: "extract_pdf", position: 5, ai_model: ai_models(:nomic)).valid?(:page)

    AiRoute.where(feature: "extract_pdf").delete_all
    AiRoute.create!(feature: "extract_pdf", position: 0, ai_model: reader)
    assert_equal :no_capable_model, Ai::Config.from_tables.route_status(:extract_pdf)
  end

  test "a preset fills a new endpoint, and never changes a list the admin built" do
    endpoint = AiEndpoint.from_preset(:openai, "name" => "openai2", "api_key" => "sk")
    assert_equal %w[gpt-6.2-sol gpt-6-luna text-embedding-3-small], endpoint.ai_models.map(&:name)

    Ai::ConfigEdit.call { endpoint.tap(&:save!).add_default_routes! }

    assert_equal %w[gpt-4.1-mini], AiRoute.where(feature: "chat", position: 0).map { _1.ai_model.name }
    assert_equal %w[nomic-embed-text], AiRoute.where(feature: "embed").map { _1.ai_model.name }
  end

  test "on a server with nothing set up, one provider gives every feature chat's model" do
    AiEndpoint.destroy_all
    endpoint = AiEndpoint.from_preset(:openai, "api_key" => "sk")

    assert_equal %w[chat], Ai::ConfigEdit.call { endpoint.tap(&:save!).add_default_routes! }

    config = Ai::Config.from_tables
    assert_equal Ai::ChatFollowers::FEATURES, config.chat_followers
    Ai::Routes::PAGE_FEATURES.each { |feature| assert_equal %w[gpt-6.2-sol], config.routes_for(feature).map { _1.model.name }, feature }
  end

  test "a provider that only judges gives Categories its own list, which chat added later doesn't replace" do
    AiEndpoint.destroy_all
    jev = AiEndpoint.from_preset(:jev, "api_key" => "k")
    Ai::ConfigEdit.call { jev.tap(&:save!).add_default_routes! }
    openai = AiEndpoint.from_preset(:openai, "api_key" => "sk")
    Ai::ConfigEdit.call { openai.tap(&:save!).add_default_routes! }

    config = Ai::Config.from_tables
    assert_equal %w[jev], config.routes_for(:categorize).map { _1.endpoint.name }
    assert_equal %w[openai], config.routes_for(:bill_setup).map { _1.endpoint.name }
  end

  test "a feature's own list starts from what chat's provider suggests" do
    AiEndpoint.destroy_all
    openai = AiEndpoint.from_preset(:openai, "api_key" => "sk")
    Ai::ConfigEdit.call { openai.tap(&:save!).add_default_routes! }

    Ai::ConfigEdit.call { Ai::ChatFollowers.start_own_list!(:categorize) }

    assert_equal %w[gpt-6-luna], Ai::Config.from_tables.routes_for(:categorize).map { _1.model.name }
  end

  test "a feature's own list leaves out a suggested model that can't do it any more" do
    AiEndpoint.destroy_all
    Ai::ConfigEdit.call { AiEndpoint.from_preset(:openai, "api_key" => "sk").tap(&:save!).add_default_routes! }
    AiModel.find_by!(name: "gpt-6-luna").update!(capabilities: %w[tools streaming])

    Ai::ConfigEdit.call { Ai::ChatFollowers.start_own_list!(:categorize) }

    assert_not_includes Ai::Config.from_tables.routes_for(:categorize).map { _1.model.name }, "gpt-6-luna"
  end

  test "an endpoint's URL host is nil when it uses its provider's own URL or the URL doesn't parse" do
    assert_equal "gpu.local", ai_endpoints(:gpu).url_host
    assert_nil ai_endpoints(:openai).url_host
    assert_nil AiEndpoint.new(base_url: "http://bad host").url_host
  end

  test "a model serves a feature it has what it needs for, either part of one with parts, and an agent only chat" do
    assert ai_models(:qwen).serves?(:chat)
    assert_not ai_models(:nomic).serves?(:chat)
    assert ai_models(:nomic).serves?(:embed)
    assert AiModel.new(ai_endpoint: ai_endpoints(:gpu), capabilities: %w[ocr]).serves?(:extract_pdf)
    assert ai_models(:openclaw).serves?(:chat)
    assert_not ai_models(:openclaw).serves?(:categorize)
  end

  test "a saved change tells every process its snapshot is out of date" do
    Ai::Config.expects(:expire).at_least_once

    ai_models(:qwen).update!(context_window: 4096)
  end
end
