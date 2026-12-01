require "test_helper"

class DS::RuleValuePickersTest < ViewComponent::TestCase
  setup do
    @form = ActionView::Helpers::FormBuilder.new(:rule_action, Rule::Action.new, vc_test_controller.view_context, {})
  end

  test "category select can write another attribute without a label" do
    category = categories(:food_and_drink)

    render_inline DS::CategorySelect.new(
      form: @form,
      categories: [ category ],
      selected_id: category.id,
      attribute: :value,
      label: false
    )

    assert_selector "input[type='hidden'][name='rule_action[value]'][value='#{category.id}']", visible: :all
    assert_selector "button#rule_action_value_trigger"
    assert_no_selector "label"
  end

  test "category select shows the label of a selected id it doesn't list" do
    render_inline DS::CategorySelect.new(
      form: @form, categories: [ categories(:food_and_drink) ], selected_id: "missing",
      attribute: :value, label: false, selected_label: "Unavailable"
    )

    assert_selector "[data-category-select-target='selectionContainer']", text: "Unavailable"
    assert_selector "input[type='hidden'][name='rule_action[value]'][value='missing']", visible: :all
  end

  test "category select keeps its default name, label and trigger id" do
    render_inline DS::CategorySelect.new(form: @form, categories: [ categories(:food_and_drink) ])

    assert_selector "input[type='hidden'][name='rule_action[category_id]']", visible: :all
    assert_selector "button#category_id_trigger"
    assert_selector "label", text: I18n.t("transactions.form.category")
  end

  test "merchant select shows its prompt without a blank option" do
    render_inline DS::MerchantSelect.new(
      form: @form, method: :value, merchants: [ merchants(:netflix) ], selected_id: nil, prompt: "Pick one"
    )

    assert_selector "[data-merchant-select-target='selectionContainer']", text: "Pick one"
    assert_no_selector "[data-merchant-id='']", visible: :all
  end

  test "merchant select shows the label of a selected id it doesn't list" do
    render_inline DS::MerchantSelect.new(
      form: @form, method: :value, merchants: [ merchants(:netflix) ], selected_id: "missing", selected_label: "Unavailable merchant"
    )

    assert_selector "[data-merchant-select-target='selectionContainer']", text: "Unavailable merchant"
    assert_selector "input[type='hidden'][name='rule_action[value]'][value='missing']", visible: :all
  end
end
