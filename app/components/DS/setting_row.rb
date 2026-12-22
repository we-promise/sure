class DS::SettingRow < DesignSystemComponent
  # A setting row: a label and an optional hint on the left, the setting's
  # control on the right. The control comes from the caller as the block: a
  # switch, a button or a link. A switch points at the row's label through
  # `label_id`, and at its hint through `hint_id`, so assistive tech reads them
  # as the switch's name and description:
  #
  #   <%= render DS::SettingRow.new(label: t(".enable"), hint: t(".enable_hint")) do |row| %>
  #     <%= form.toggle :enabled, "aria-labelledby": row.label_id, "aria-describedby": row.hint_id %>
  #   <% end %>
  #
  # Given the control's id as `control_id`, the label is a real one, so a tap on it works the switch.
  # `info` goes in a tip beside the label, outside it, so opening the tip doesn't change the setting.
  attr_reader :label, :hint, :info, :about, :control_id, :label_id, :opts

  # @param label [String] the setting's name
  # @param hint [String, nil] one line on what the setting does
  # @param info [String, nil] what the setting means, behind an ⓘ
  # @param about [String, nil] what the tip's button says it's about, when the label repeats on the page
  # @param control_id [String, nil] id of the control the label belongs to
  # @param label_id [String, nil] id for the label element; generated when omitted
  # @param opts [Hash] forwarded to the wrapping div; :class merges with the base classes
  def initialize(label:, hint: nil, info: nil, about: nil, control_id: nil, label_id: nil, **opts)
    @label = label
    @hint = hint
    @info = info
    @about = about || label
    @control_id = control_id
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
