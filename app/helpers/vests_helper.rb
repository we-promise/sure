module VestsHelper
  # A saved share count as the number field takes it, without the ".0" a
  # decimal column brings; a count typed into the form, as typed.
  def vest_qty_text(qty)
    qty.is_a?(Numeric) ? qty.to_d.to_s("F").delete_suffix(".0") : qty
  end
end
