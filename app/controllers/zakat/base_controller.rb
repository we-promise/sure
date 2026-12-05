class Zakat::BaseController < ApplicationController
  skip_before_action :sync_family
  skip_after_action :capture_daily_web_usage

  prepend_around_action :protect_private_response
  around_action :use_assessment_zone
  before_action :require_preview_features!

  rescue_from Zakat::InputWriter::StaleRevision, with: :stale_revision
  rescue_from ActiveRecord::RecordInvalid, with: :invalid_confirmation
  rescue_from Zakat::InputWriter::Forbidden do
    head :forbidden
  end

  private
    def protect_private_response
      response.headers["Cache-Control"] = "no-store"
      # Debug SQL binds for the private tables can contain amounts or references.
      logger = ActiveRecord::Base.logger
      logger ? logger.silence(Logger::INFO) { yield } : yield
    end

    def use_assessment_zone(&action)
      Time.use_zone(Current.family.resolved_time_zone, &action)
    end

    def assessment_date(value)
      date = value.nil? ? Date.current : Zakat::Contract.date(value)
      raise ActionController::BadRequest unless date && date.between?(Date.current - 30.years, Date.current)

      date
    end

    def write_input(fields)
      submitted = params[:zakat]
      allowed = [ :as_of, :revision, *fields ]
      unless submitted.is_a?(ActionController::Parameters) && (submitted.keys - allowed.map(&:to_s)).empty? &&
          submitted.values.all? { |value| value.is_a?(String) }
        raise ActionController::BadRequest
      end

      input = params.expect(zakat: allowed)
      @date = assessment_date(input.fetch(:as_of))
      writer = Zakat::InputWriter.new(user: Current.user, as_of: @date, revision: input.fetch(:revision))
      yield writer, input.except(:as_of, :revision)
      redirect_to zakat_assessment_path(date: @date), notice: t("zakat.forms.saved"), status: :see_other
    end

    def stale_revision
      redirect_to zakat_assessment_path(date: @date), alert: t("zakat.forms.stale_revision"), status: :see_other
    end

    def invalid_confirmation(exception)
      fields = exception.record.errors.attribute_names.map do |attribute|
        t("zakat.fields.#{attribute}", default: t("zakat.forms.confirmation"))
      end.uniq
      redirect_to zakat_assessment_path(date: @date), alert: t("zakat.forms.invalid", fields: fields.to_sentence), status: :see_other
    end
end
