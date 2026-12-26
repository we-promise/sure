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
  # A wide control (a number, a time, a select) beside text that would wrap to
  # a word per line on a phone passes `stack_on_phone: true`: below sm the
  # control goes under the text, and the caller gives it `w-full` plus its
  # own `sm:` width. A switch or a link stays beside its text (the default).
  attr_reader :label, :hint, :label_id, :stack_on_phone, :opts

  # @param label [String] the setting's name
  # @param hint [String, nil] one line on what the setting does
  # @param label_id [String, nil] id for the label element; generated when omitted
  # @param stack_on_phone [Boolean] put the control under the text below sm
  # @param opts [Hash] forwarded to the wrapping div; :class merges with the base classes
  def initialize(label:, hint: nil, label_id: nil, stack_on_phone: false, **opts)
    @label = label
    @hint = hint
    @label_id = label_id || "setting-row-label-#{SecureRandom.hex(4)}"
    @stack_on_phone = stack_on_phone
    @opts = opts
  end

  # @return [String, nil] id of the hint element, nil when there is no hint
  def hint_id
    "#{label_id}-hint" if hint.present?
  end

  # @return [String] classes for the row, merging any class the caller passed
  def container_classes
    layout = if stack_on_phone
      "flex flex-col items-stretch gap-2 sm:flex-row sm:items-center sm:justify-between sm:gap-x-4"
    else
      "flex items-center justify-between gap-3"
    end
    class_names(layout, opts[:class])
  end

  # @return [String, nil] classes for the label and hint, which take the
  #   row's free width beside a stacked control from sm up
  def text_classes
    "min-w-0 sm:flex-1" if stack_on_phone
  end

  # @return [Hash] attributes forwarded to the row element, minus the merged :class
  def container_opts
    opts.except(:class)
  end
end
