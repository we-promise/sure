# frozen_string_literal: true

class PluggyItem::Syncer < ProviderItem::Syncer
  # A consent about to end or a bank Pluggy stopped updating goes in the
  # sync's health details, which the connection's sync summary lists. The
  # kit's processing-warnings hook runs only with linked accounts, and these
  # concern the whole connection.
  def perform_sync(sync)
    super

    warning = provider_item.reload.connection_warning
    return unless warning

    message = I18n.t("provider_warnings.pluggy_#{warning[:code]}", **warning.except(:code).transform_values { |value| value.is_a?(Date) ? I18n.l(value, format: :long) : value })
    collect_data_quality_stats(sync, warnings: 1, details: [ { message: message, severity: "warning", code: warning[:code].to_s } ])
  end

  private

    def credentials_error?(error)
      error.is_a?(Provider::Pluggy::AuthenticationError)
    end
end
