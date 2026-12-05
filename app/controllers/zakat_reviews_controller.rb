class ZakatReviewsController < ApplicationController
  before_action :no_store
  before_action :require_preview_features!
  before_action :require_non_guest!, only: :create
  before_action :load_review, only: %i[show]
  before_action :load_accounts, only: %i[new create]

  def index
    @reviews = ZakatReview.where(user: Current.user).order(created_at: :desc).limit(50)
  end

  def new
    @date = Date.current
    @answers = {}
    if params[:from].present?
      prior = ZakatReview.where(user: Current.user).find(params[:from])
      prior.authorized_accounts(Current.user)
      @answers = prior.answers.except("confirmed", "fifo_confirmed", "calendar_confirmed", "metal_quote").deep_dup
      @answers.fetch("accounts", {}).each_value { |input| input.delete("cash_available") }
      prior.answers.dig("metal_quote", "metals")&.each do |metal|
        @answers.delete("#{metal}_price")
      end
      if prior.currency != Current.family.currency
        @answers = @answers.except("gold_price", "silver_price", "quote_source", "historical_prices", "historical_assets",
          "historical_ceiling", "historical_start", "historical_end", "historical_source")
      end
      @date = prior.assessment_date
    end
  end

  def metal_quotes
    @quote = ZakatReview::MetalQuote.current(currency: Current.family.currency)
    render layout: false
  end

  def create
    @date = Date.iso8601(params.require(:assessment_date).to_s)
    fields = params.require(:review)
    raise ActionController::ParameterMissing, :review unless fields.is_a?(ActionController::Parameters)
    @answers = fields.permit(:gold_price, :quote_source, :gold_grams, :gold_recent,
      :silver_price, :silver_grams, :silver_recent, :confirmed, :historical_prices, :historical_assets, :historical_ceiling,
      :historical_start, :historical_end, :historical_source, :fifo_confirmed, :calendar_confirmed, :cash_pool_complete).to_h
    selections = params[:accounts] || ActionController::Parameters.new
    raise ActionController::ParameterMissing, :accounts unless selections.is_a?(ActionController::Parameters)
    @answers["accounts"] = selections.each_pair.filter_map do |id, fields|
      next unless fields.is_a?(ActionController::Parameters) && fields[:kind].present?
      input = fields.permit(:kind, :share, :recent, :opening_lots, :acquisition_dates, :spending_sources,
        :ownership_changed, :cash_available).to_h
      input.delete("recent") if %w[cash rent].include?(input["kind"])
      [ id, input ]
    end.to_h

    raise Date::Error if @date.future?
    currency = Current.family.currency
    @metal_quote_token = params.dig(:review, :metal_quote)
    @metal_quote = ZakatReview::MetalQuote.verify(@metal_quote_token, currency: currency, date: @date)
    answers = ZakatReview::MetalQuote.apply(@answers, quote: @metal_quote)
    review = ZakatReview.new(user: Current.user, assessment_date: @date, currency: currency,
      method_version: ZakatReview::METHOD, answers: answers)
    preview = params[:preview] == "1"
    consistent_read do
      @report = ZakatReview::Report.new(review, Current.user, preview: preview)
      @needs_confirmation = !preview && @report.hawl && @report.revision != params[:reviewed_revision]
      review.update!(snapshot: @report.snapshot) if @report.complete? && !preview && !@needs_confirmation
    end
    if review.persisted?
      redirect_to zakat_review_path(review, locale: locale_from_param), status: :see_other
    elsif preview
      respond_to do |format|
        format.turbo_stream { render turbo_stream: turbo_stream.replace("zakat-review-form", partial: "zakat_reviews/form") }
        format.html { render :new }
      end
    else
      render :new, formats: :html, status: :unprocessable_entity
    end
  rescue Date::Error, ActionController::ParameterMissing
    @answers ||= {}
    @date ||= Date.current
    flash.now[:alert] = t("zakat.issues.date")
    render :new, formats: :html, status: :unprocessable_entity
  end

  def show
    @report = consistent_read { ZakatReview::Report.new(@review, Current.user) }
    @changed = !@report.complete? || @report.revision != @review.snapshot["revision"]
  end

  private
    def consistent_read(&block)
      options = ZakatReview.connection.transaction_open? ? {} : { isolation: :repeatable_read }
      ZakatReview.transaction(**options, &block)
    end

    def load_review
      @review = ZakatReview.where(user: Current.user).find(params[:id])
    end

    def load_accounts
      @accounts = Current.user.accessible_accounts.historical
        .where(accountable_type: ZakatReview::ACCOUNT_TREATMENTS.keys).alphabetically
    end
end
