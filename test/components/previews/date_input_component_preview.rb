class DateInputComponentPreview < ViewComponent::Preview
  # @display container_classes max-w-[400px]
  def default
    render DS::DateInput.new(name: "start_date", value: Date.current, aria_label: "From")
  end

  # A from–to pair in a filter bar, beside the search field.
  # @display container_classes max-w-[640px]
  def filter_bar
    render_with_template
  end
end
