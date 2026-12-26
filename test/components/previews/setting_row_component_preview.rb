class SettingRowComponentPreview < ViewComponent::Preview
  # The block runs with the preview as `self`, so the control is rendered
  # through the row: a bare `render` here would return preview metadata.

  # @display container_classes max-w-100
  # @param checked toggle
  def with_switch(checked: true)
    render DS::SettingRow.new(
      label: "Recurring transactions",
      hint: "Find repeating payments and project them forward."
    ) do |row|
      row.render DS::Toggle.new(id: "setting_row_preview", name: "setting_row_preview", checked: checked, "aria-labelledby": row.label_id, "aria-describedby": row.hint_id)
    end
  end

  # @display container_classes max-w-100
  def with_link
    render DS::SettingRow.new(
      label: "Managed by an import",
      hint: "Change this entry from the import that created it."
    ) do |row|
      row.render DS::Link.new(text: "View import", icon: "file-input", variant: "outline", href: "#")
    end
  end

  # A number beside text that would wrap to a word per line on a phone: below
  # sm it goes under the text, full width.
  # @display container_classes max-w-100
  def stacked_on_phone
    render DS::SettingRow.new(
      label: "Threshold",
      hint: "Lowest score acted on. Lower acts more often, with more mistakes.",
      stack_on_phone: true
    ) do |row|
      row.tag.input(type: "number", value: 0.7, "aria-labelledby": row.label_id,
                    class: "rounded-lg border border-primary px-3 py-1.5 text-sm bg-container text-primary w-full sm:w-36 shrink-0")
    end
  end

  # @display container_classes max-w-100
  def without_hint
    render DS::SettingRow.new(label: "Include in finances") do |row|
      row.render DS::Toggle.new(id: "setting_row_preview_plain", name: "setting_row_preview_plain", "aria-labelledby": row.label_id)
    end
  end
end
