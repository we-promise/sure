# One settings row: the label and hint on the left, the control on the right.
# Below sm the control goes under the text instead, as a phone would wrap the
# text to a word per line next to it; the caller gives the control `w-full`
# plus its own `sm:` width. Any other options (`class:`, `data:`) go on the
# row.
class DS::SettingRow < DesignSystemComponent
  attr_reader :opts

  def initialize(**opts)
    @opts = opts
  end

  def classes
    class_names(
      "flex flex-col items-stretch gap-2 sm:flex-row sm:items-center sm:justify-between sm:gap-x-4",
      opts[:class]
    )
  end

  erb_template <<~ERB
    <%= tag.div class: classes, **opts.except(:class) do %><%= content %><% end %>
  ERB
end
