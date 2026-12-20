class ListComponentPreview < ViewComponent::Preview
  # @display container_classes max-w-[400px]
  # @param scroll toggle
  def default(scroll: false)
    render DS::List.new(scroll: scroll) do
      safe_join((1..(scroll ? 12 : 3)).map { |n| content_tag(:div, "Transaction #{n}", class: "px-3 py-3 text-sm text-primary") })
    end
  end
end
