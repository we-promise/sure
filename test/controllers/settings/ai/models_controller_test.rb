require "test_helper"

class Settings::Ai::ModelsControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
    @endpoint = ai_endpoints(:gpu)
  end

  test "a model is added with its capabilities, budgets and prices" do
    post settings_ai_endpoint_models_url(@endpoint), params: { ai_model: {
      name: "llama-4", capabilities: [ "", "tools", "streaming" ], context_window: "32768", batch_size: "10",
      input_cost_per_mtok: "0", output_cost_per_mtok: "0"
    } }

    model = @endpoint.ai_models.find_by!(name: "llama-4")
    assert_redirected_to settings_ai_endpoint_url(@endpoint)
    assert_equal %w[tools streaming], model.capabilities
    assert_equal 32_768, model.context_window
    assert_equal({ input: 0.0, output: 0.0 }, model.prices)
  end

  test "a model with no price says its spend isn't counted and it stops at a limit" do
    get edit_settings_ai_endpoint_model_url(@endpoint, ai_models(:qwen))

    assert_includes response.body, CGI.escapeHTML(I18n.t("settings.ai.models.form.no_price"))
  end

  test "a model RubyLLM prices shows no warning" do
    get edit_settings_ai_endpoint_model_url(ai_endpoints(:openai), ai_models(:gpt_mini))

    assert_not_includes response.body, CGI.escapeHTML(I18n.t("settings.ai.models.form.no_price"))
  end

  test "an invalid model is shown again with why" do
    post settings_ai_endpoint_models_url(@endpoint), params: { ai_model: { name: "", batch_size: "1" } }

    assert_response :unprocessable_entity
  end
end
