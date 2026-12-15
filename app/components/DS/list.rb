class DS::List < DesignSystemComponent
  # A bordered list of rows split by hairlines: picker results, logged emails and the like. Each
  # row brings its own padding.
  #
  #   <%= render DS::List.new(scroll: true) do %>
  #     <% entries.each do |entry| %>
  #       <%= render "entry_row", entry: %>
  #     <% end %>
  #   <% end %>
  #
  # - `scroll: true` caps a long list's height and scrolls it inside the frame.
  # - `as:` picks the element, `:ul` when the rows are `<li>`s.
  # - Other options go on the wrapper; `:class` merges with the base classes.
  attr_reader :as, :scroll, :opts

  def initialize(as: :div, scroll: false, **opts)
    @as = as
    @scroll = scroll
    @opts = opts
  end

  def classes
    class_names(
      "rounded-lg shadow-border-xs bg-container divide-y divide-subdued",
      scroll && "max-h-80 overflow-y-auto",
      opts[:class]
    )
  end

  def call
    content_tag as, content, class: classes, **opts.except(:class)
  end
end
