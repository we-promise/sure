require "test_helper"

class DS::SelectTest < ViewComponent::TestCase
  test "child? is true for an item whose object has a present parent_id" do
    select = DS::Select.new(
      form: nil,
      method: :category_id,
      items: [ categories(:subcategory) ]
    )

    item = select.items.first
    assert select.child?(item)
  end

  test "child? is false for an item whose object has no parent_id" do
    select = DS::Select.new(
      form: nil,
      method: :category_id,
      items: [ categories(:food_and_drink) ]
    )

    item = select.items.first
    assert_not select.child?(item)
  end

  test "child? is false for objects that don't respond to parent_id" do
    select = DS::Select.new(
      form: nil,
      method: :merchant_id,
      items: [ merchants(:netflix) ]
    )

    item = select.items.first
    assert_not select.child?(item)
  end

  test "child? is false for the include_blank placeholder item" do
    select = DS::Select.new(
      form: nil,
      method: :category_id,
      items: [ categories(:subcategory) ],
      include_blank: "Uncategorized"
    )

    blank_item = select.items.first
    assert_nil blank_item[:object]
    assert_not select.child?(blank_item)
  end

  test "marks the label of a required select, whatever form builder renders it" do
    form = ActionView::Helpers::FormBuilder.new(:entry, nil, vc_test_controller.view_context, {})

    render_inline DS::Select.new(form: form, method: :account_id, items: [ accounts(:depository) ],
                                 label: "Account", html_options: { required: true })

    assert_selector "label#account_id_label", exact_text: "Account*"
    assert_selector "label#account_id_label span.text-destructive", exact_text: "*"
  end

  test "leaves the label of an optional select unmarked" do
    form = ActionView::Helpers::FormBuilder.new(:entry, nil, vc_test_controller.view_context, {})

    render_inline DS::Select.new(form: form, method: :category_id, items: [ categories(:food_and_drink) ], label: "Category")

    assert_selector "label#category_id_label", exact_text: "Category"
  end

  test "the logo variant shows the selected item's logo on the closed trigger" do
    Setting.stubs(:brand_fetch_client_id).returns("test-client")
    account = accounts(:depository)
    account.update!(institution_domain: "example-bank.com")

    render_select(variant: :logo, items: [ account ], selected: account.id)

    assert_selector "button[data-select-target=button] [data-select-logo] img[src*='example-bank.com']"
    assert_selector "button[data-select-target=button]", text: account.name
  end

  test "the logo variant falls back to a lettermark on the closed trigger" do
    account = accounts(:depository)

    render_select(variant: :logo, items: [ account ], selected: account.id)

    assert_selector "button[data-select-target=button] [data-select-logo]"
    assert_no_selector "button[data-select-target=button] img"
  end

  test "the simple variant keeps a plain-text trigger" do
    account = accounts(:depository)

    render_select(variant: :simple, items: [ account ], selected: account.id)

    assert_no_selector "button[data-select-target=button] [data-select-logo]"
    assert_selector "button[data-select-target=button]", text: account.name
  end

  test "a disabled select shows its value without a submitted field" do
    account = accounts(:depository)

    render_select(variant: :logo, items: [ account ], selected: account.id, disabled: true)

    assert_selector "button[data-select-target=button][disabled] [data-select-logo]"
    assert_no_selector "input[type=hidden][name='transfer_match[account_id]']", visible: :all
  end

  test "falls back to the placeholder, not the include_blank item's own label, when nothing is selected" do
    render_inline DS::Select.new(
      form: form_builder_for(Category.new, "category"),
      method: :parent_id,
      items: [ { value: 1, label: "Groceries" } ],
      selected: nil,
      placeholder: "Select a Category",
      include_blank: "(none)"
    )

    assert_selector "button#parent_id_trigger", text: "Select a Category"
    refute_selector "button#parent_id_trigger", text: "(none)"
  end

  test "shows the selected item's label when a real item is selected" do
    render_inline DS::Select.new(
      form: form_builder_for(Category.new, "category"),
      method: :parent_id,
      items: [ { value: 1, label: "Groceries" } ],
      selected: 1,
      placeholder: "Select a Category",
      include_blank: "(none)"
    )

    assert_selector "button#parent_id_trigger", text: "Groceries"
  end

  test "omit_unless_selected leaves the hidden field disabled when nothing is selected" do
    render_select(items: [ accounts(:depository) ], selected: nil, omit_unless_selected: true)

    assert_selector(
      "input[type=hidden][name='transfer_match[account_id]'][disabled]",
      visible: :all
    )
  end

  test "omit_unless_selected submits the hidden field once a value is selected" do
    account = accounts(:depository)

    render_select(items: [ account ], selected: account.id, omit_unless_selected: true)

    assert_selector "input[type=hidden][name='transfer_match[account_id]']:not([disabled])", visible: :all
  end

  test "a child row carries its own name and its full label in every variant" do
    category = categories(:subcategory)
    items = [ { value: category.id, label: category.display_name_with_parent, object: category } ]

    DS::Select::VARIANTS.each do |variant|
      render_select(variant: variant, items: items)

      assert_selector "[role=option] [data-own-name]", text: category.display_name, count: 1
      assert_selector "[role=option] [data-full-name]", text: category.display_name_with_parent, count: 1
    end
  end

  private
    def render_select(**options)
      with_request_url "/" do
        render_inline(DS::Select.new(form: form_builder, method: :account_id, **options))
      end
    end

    def form_builder
      ActionView::Helpers::FormBuilder.new(:transfer_match, nil, vc_test_controller.view_context, {})
    end

    def form_builder_for(object, name)
      StyledFormBuilder.new(name, object, vc_test_controller.view_context, {})
    end
end
