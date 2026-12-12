class SettingRowComponentPreview < ViewComponent::Preview
  # The block runs with the preview as `self`, so the control is rendered
  # through the row: a bare `render` here would return preview metadata.

  # @display container_classes max-w-[400px]
  # @param checked toggle
  def with_switch(checked: true)
    render DS::SettingRow.new(
      label: "Settle automatically at maturity",
      hint: "Pays the bond's value into the account's cash on its maturity date."
    ) do |row|
      row.render DS::Toggle.new(id: "setting_row_preview", name: "setting_row_preview", checked: checked, "aria-labelledby": row.label_id, "aria-describedby": row.hint_id)
    end
  end

  # @display container_classes max-w-[400px]
  def with_link
    render DS::SettingRow.new(
      label: "Managed by its bond",
      hint: "Change this entry from its bond position."
    ) do |row|
      row.render DS::Link.new(text: "View bond", icon: "landmark", variant: "outline", href: "#")
    end
  end

  # @display container_classes max-w-[400px]
  def without_hint
    render DS::SettingRow.new(label: "Auto-buy new bond issues") do |row|
      row.render DS::Toggle.new(id: "setting_row_preview_plain", name: "setting_row_preview_plain", "aria-labelledby": row.label_id)
    end
  end
end
