class DS::SegmentedControl < DesignSystemComponent
  # A single-select pill group — filters, mode switches, compact view toggles.
  # NOT the full ARIA tab/panel widget; use DS::Tabs for tabs-with-panels.
  #
  # Each segment is a link (pass `href:`) or a button (default — pass `data:`
  # for a Stimulus-driven control). Mark the current one with `active: true`.
  # The selected style lives in `.segmented-control__segment--active`, so a
  # controller can toggle selection by flipping that one class.
  #
  # `full_width: true` stretches segments to equal width (the "equal-footprint"
  # the #2137 audit asked for); default is content width.
  #
  # `icon:` puts an icon before a segment's label. `variant: :on_inverse` is for a
  # `bg-inverse` surface; its selected look also follows `aria-pressed` /
  # `aria-current`, which a controller toggling `--active` mirrors anyway.
  VARIANTS = {
    default: { track: nil, segment: nil },
    on_inverse: {
      track: "bg-inverse-hover",
      segment: "text-inverse hover:bg-inverse focus-visible:outline-alpha-white-700 theme-dark:focus-visible:outline-alpha-black-700 " \
               "aria-pressed:bg-container aria-pressed:text-primary aria-[current=true]:bg-container aria-[current=true]:text-primary"
    }
  }.freeze

  renders_many :segments, ->(label, active: false, href: nil, icon: nil, **opts) do
    # `focus-ring` is for link segments — button segments already get the
    # canonical outline from the base-layer button rule (it's an idempotent
    # duplicate there).
    classes = class_names(
      "segmented-control__segment focus-ring",
      VARIANTS.dig(variant, :segment),
      ("flex-1" if full_width),
      ("gap-1.5" if icon),
      ("cursor-not-allowed opacity-50" if opts[:disabled]),
      ("segmented-control__segment--active" if active),
      opts.delete(:class)
    )
    label = safe_join([ helpers.icon(icon, size: "sm", color: "current"), label ]) if icon

    # Expose the selected state to assistive tech: link segments use
    # `aria-current`, button segments use `aria-pressed`. A Stimulus
    # controller that toggles `--active` should mirror these (see
    # budget_filter_controller#filterValueChanged).
    if href
      link_to(label, href, class: classes, "aria-current": (active ? "true" : nil), **opts)
    else
      content_tag(:button, label, type: "button", class: classes, "aria-pressed": active.to_s, **opts)
    end
  end

  attr_reader :variant, :full_width, :aria_label

  def initialize(variant: :default, full_width: false, aria_label: nil, **opts)
    @variant = variant.to_sym
    @full_width = full_width
    @aria_label = aria_label
    @opts = opts

    raise ArgumentError, "Invalid variant: #{@variant}" unless VARIANTS.key?(@variant)
  end

  erb_template <<~ERB
    <%= content_tag :div,
          class: class_names("segmented-control", VARIANTS.dig(variant, :track), ("w-full" if full_width), @opts[:class]),
          role: "group",
          "aria-label": aria_label,
          **@opts.except(:class) do %>
      <% segments.each do |segment| %><%= segment %><% end %>
    <% end %>
  ERB
end
