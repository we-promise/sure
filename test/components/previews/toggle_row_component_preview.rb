class ToggleRowComponentPreview < ViewComponent::Preview
  # @display container_classes max-w-[400px]
  # @param checked toggle
  def default(checked: true)
    render DS::ToggleRow.new(
      label: "Settle automatically at maturity",
      hint: "Pays the bond's value into the account's cash on its maturity date."
    ) do |row|
      render DS::Toggle.new(id: "toggle_row_preview", name: "toggle_row_preview", checked: checked, "aria-labelledby": row.label_id)
    end
  end

  # @display container_classes max-w-[400px]
  def without_hint
    render DS::ToggleRow.new(label: "Auto-buy new bond issues") do |row|
      render DS::Toggle.new(id: "toggle_row_preview_plain", name: "toggle_row_preview_plain", "aria-labelledby": row.label_id)
    end
  end
end
