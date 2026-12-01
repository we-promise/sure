class SettingRowComponentPreview < ViewComponent::Preview
  # @display container_classes max-w-[600px]
  def default
    render DS::SettingRow.new do
      safe_join([
        content_tag(:div, class: "flex-1 min-w-0") do
          safe_join([
            content_tag(:p, "Threshold", class: "text-sm text-primary"),
            content_tag(:p, "Lowest score acted on. Lower acts more often, with more mistakes.", class: "text-xs text-secondary")
          ])
        end,
        tag.input(type: "number", value: 0.7, class: "rounded-lg border border-primary px-3 py-1.5 text-sm bg-container text-primary w-full sm:w-36 shrink-0")
      ])
    end
  end
end
