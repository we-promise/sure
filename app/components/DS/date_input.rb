class DS::DateInput < DesignSystemComponent
  # A date field for a filter bar, with the bordered surface, height and focus ring of the
  # standalone DS::SearchInput beside it. It has no visible label, so give it `aria_label:`.
  # Inside a `styled_form_with` form, keep `form.date_field`: it renders the form-field layout.
  #
  #   <%= render DS::DateInput.new(name: "start_date", value: @start_date, aria_label: t(".from")) %>
  #
  # `class:` sizes it in its row; other options go on the `<input>`.
  attr_reader :name, :value, :aria_label, :extra_classes, :opts

  def initialize(name:, value: nil, aria_label: nil, class: nil, **opts)
    @name = name
    @value = value
    @aria_label = aria_label
    @extra_classes = binding.local_variable_get(:class)
    @opts = opts
  end

  # `text-base sm:text-sm` keeps the font at 16px on phones, so iOS Safari doesn't zoom on focus.
  def classes
    class_names(
      "h-10 rounded-md border border-secondary bg-container px-3 text-base sm:text-sm text-primary focus-ring",
      extra_classes
    )
  end

  def formatted_value
    value.respond_to?(:strftime) ? value.strftime("%Y-%m-%d") : value
  end

  def call
    tag.input type: "date", name:, id: opts.fetch(:id, name), value: formatted_value, "aria-label": aria_label, class: classes, **opts.except(:id)
  end
end
