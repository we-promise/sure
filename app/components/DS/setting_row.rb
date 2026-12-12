class DS::SettingRow < DesignSystemComponent
  # A setting row: a label and an optional hint on the left, the setting's
  # control on the right. The control comes from the caller as the block: a
  # switch, a button or a link. A switch points at the row's label through
  # `label_id`, and at its hint through `hint_id`, so assistive tech reads them
  # as the switch's name and description:
  #
  #   <%= render DS::SettingRow.new(label: t(".auto_close"), hint: t(".auto_close_hint")) do |row| %>
  #     <%= form.toggle :auto_close_on_maturity, "aria-labelledby": row.label_id, "aria-describedby": row.hint_id %>
  #   <% end %>
  attr_reader :label, :hint, :label_id, :opts

  # @param label [String] the setting's name
  # @param hint [String, nil] one line on what the setting does
  # @param label_id [String, nil] id for the label element; generated when omitted
  # @param opts [Hash] forwarded to the wrapping div; :class merges with the base classes
  def initialize(label:, hint: nil, label_id: nil, **opts)
    @label = label
    @hint = hint
    @label_id = label_id || "setting-row-label-#{SecureRandom.hex(4)}"
    @opts = opts
  end

  # @return [String, nil] id of the hint element, nil when there is no hint
  def hint_id
    "#{label_id}-hint" if hint.present?
  end

  # @return [String] classes for the row, merging any class the caller passed
  def container_classes
    class_names("flex items-center justify-between gap-3", opts[:class])
  end

  # @return [Hash] attributes forwarded to the row element, minus the merged :class
  def container_opts
    opts.except(:class)
  end
end
