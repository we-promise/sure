# The dashboard's zakat banner, loaded lazily in its own frame so the
# dashboard never waits for, or fails because of, the zakat calculation.
class Zakat::RemindersController < ApplicationController
  include ZakatLocale

  SOON = 30

  def show
    @result = reminder_result
    render layout: false
  end

  private
    def reminder_result
      result = Current.user.zakat_result
      result if remind?(result)
    rescue StandardError => e
      Rails.logger.warn("Zakat reminder skipped: #{e.class}: #{e.message}")
      nil
    end

    def remind?(result)
      return result.remaining.amount.positive? if result.status == :due

      result.status == :hawl_running && result.days_remaining.to_i <= SOON && result.zakat_due.amount.positive?
    end
end
