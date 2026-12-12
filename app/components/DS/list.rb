class DS::List < DesignSystemComponent
  # A bordered list with a divider between its rows, as on the AI settings pages: pass the `<li>`
  # rows as the block. `ordered: true` renders an `<ol>`, for a list whose order means something.
  attr_reader :ordered, :opts

  def initialize(ordered: false, **opts)
    @ordered = ordered
    @opts = opts
  end

  def classes = class_names("divide-y divide-primary border border-primary rounded-lg bg-container", opts[:class])

  erb_template <<~ERB
    <%= content_tag ordered ? :ol : :ul, class: classes, **opts.except(:class) do %>
      <%= content %>
    <% end %>
  ERB
end
