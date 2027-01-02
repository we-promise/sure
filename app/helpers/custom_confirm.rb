# The shape of data expected by `confirm_dialog_controller.js` to override the
# default browser confirm API via Turbo. The dialog renders every field as text,
# so record names can be interpolated as they are.
class CustomConfirm
  class << self
    # For a record's own name (an email, a tag, a connection): shown exactly as
    # stored. A body can say what else is deleted with it.
    def for_resource_deletion(resource_name, high_severity: false, body: nil)
      deletion(resource_name, resource_name, high_severity:, body:)
    end

    # For a fixed English noun such as "rule": title case in the heading and
    # button, lower case in the body. `titleize` / `downcase` are English-shaped;
    # a locale that needs different casing can absorb it in its own string.
    def for_noun_deletion(noun, high_severity: false)
      deletion(noun.titleize, noun.downcase, high_severity:)
    end

    private
      def deletion(heading_name, body_name, high_severity:, body: nil)
        new(
          destructive: true,
          high_severity: high_severity,
          title: I18n.t("shared.custom_confirm.resource_deletion_title", resource: heading_name),
          body: body || I18n.t("shared.custom_confirm.resource_deletion_body", resource: body_name),
          btn_text: I18n.t("shared.custom_confirm.resource_deletion_btn_text", resource: heading_name)
        )
      end
  end

  def initialize(title: default_title, body: default_body, btn_text: default_btn_text, cancel_text: nil, destructive: false, high_severity: false)
    @title = title
    @body = body
    @btn_text = btn_text
    @cancel_text = cancel_text
    @btn_variant = derive_btn_variant(destructive, high_severity)
  end

  def to_data_attribute
    {
      title: title,
      body: body,
      confirmText: btn_text,
      cancelText: cancel_text,
      variant: btn_variant
    }.compact
  end

  private
    attr_reader :title, :body, :btn_text, :cancel_text, :btn_variant

    def derive_btn_variant(destructive, high_severity)
      return "primary" unless destructive
      high_severity ? "destructive" : "outline-destructive"
    end

    def default_title
      I18n.t("shared.custom_confirm.default_title")
    end

    def default_body
      I18n.t("shared.custom_confirm.default_body")
    end

    def default_btn_text
      I18n.t("shared.custom_confirm.default_btn_text")
    end
end
