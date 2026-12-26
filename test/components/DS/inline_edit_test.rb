require "test_helper"

class DS::InlineEditTest < ViewComponent::TestCase
  test "renders a content-sized inline textarea with a pencil affordance" do
    render_inline(DS::InlineEdit.new(form: form_builder, method: :name, value: "Sent to Nancy", aria_label: "Transaction name"))

    assert_selector "label[for='preview_name'] textarea#preview_name[name='preview[name]']", text: "Sent to Nancy"
    assert_selector "label[for='preview_name'] textarea.field-sizing-content.resize-none.outline-none.text-right"
    assert_selector "label[for='preview_name'] textarea[rows='1'][required][aria-label='Transaction name']"
    assert_selector "label[for='preview_name'] svg"
  end

  test "forwards data and extra classes to the textarea" do
    render_inline(DS::InlineEdit.new(
      form: form_builder,
      method: :name,
      value: "Sent to Nancy",
      aria_label: "Transaction name",
      class: "custom-input",
      data: { auto_submit_form_target: "auto" }
    ))

    assert_selector "textarea.custom-input[data-auto-submit-form-target='auto']"
  end

  private
    def form_builder
      StyledFormBuilder.new(:preview, nil, vc_test_controller.view_context, {})
    end
end
