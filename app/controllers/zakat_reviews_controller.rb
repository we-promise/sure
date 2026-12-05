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
    owner_reviews = ZakatReview.where(user: Current.user)
    prior = if params[:from].present?
      owner_reviews.find(params[:from]).tap { |review| review.authorized_accounts(Current.user) }
    else
      owner_reviews.where(method_version: ZakatReview::METHOD).order(created_at: :desc).first
    end
    reuse_evidence(prior, same_date: params[:from].present?) if prior
  end

  def metal_quotes
    @quote = ZakatReview::MetalQuote.current(currency: Current.family.currency)
    render layout: false
  end

  def create
    @date = Date.iso8601(params.require(:assessment_date).to_s)
    fields = params.require(:review)
    raise ActionController::ParameterMissing, :review unless fields.is_a?(ActionController::Parameters)
    @answers = fields.permit(:gold_price, :quote_source, :silver_price, :confirmed, :historical_prices, :historical_assets,
      :historical_ceiling, :historical_start, :historical_end, :historical_source, :fifo_confirmed, :calendar_confirmed,
      :cash_pool_complete, metal_lots: ZakatReview::MetalLots::FIELDS).to_h
    if @answers["metal_lots"].is_a?(Hash)
      @answers["metal_lots"] = @answers["metal_lots"].values
    end
    selections = params[:accounts] || ActionController::Parameters.new
    raise ActionController::ParameterMissing, :accounts unless selections.is_a?(ActionController::Parameters)
    @answers["accounts"] = selections.each_pair.filter_map do |id, fields|
      next unless fields.is_a?(ActionController::Parameters) && fields[:kind].present?
      input = fields.permit(:kind, :share, :opening_lots, :acquisition_dates, :spending_sources, :income_treatments,
        :ownership_changed, :cash_available, :acquired_on, :acquisition_method, :value_confirmed, :trade_intent,
        :collectible, :capital_origin, :capital_on, :capital_evidence, :funding_entry, :sale_entry,
        :capital_confirmed, :holdings_treatment).to_h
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
    save_evidence = params[:save_evidence] == "1"
    consistent_read do
      @report = ZakatReview::Report.new(review, Current.user, preview: preview || save_evidence)
      @needs_confirmation = !preview && !save_evidence && @report.revision.present? && @report.revision != params[:reviewed_revision]
      if save_evidence && @report.evidence_saveable?
        review.update!(snapshot: @report.snapshot.merge("draft" => true, "total" => nil))
      elsif @report.complete? && !preview && !save_evidence && !@needs_confirmation
        review.update!(snapshot: @report.snapshot)
      end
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
    @draft = @review.snapshot["draft"] == true
    @report = consistent_read { ZakatReview::Report.new(@review, Current.user, preview: @draft) }
    @changed = !@draft && (!@report.complete? || @report.revision != @review.snapshot["revision"])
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
      @accounts = Current.user.accessible_accounts.historical.alphabetically.to_a
    end

    def reuse_evidence(prior, same_date:)
      excluded = %w[confirmed fifo_confirmed calendar_confirmed cash_pool_complete metal_quote gold_grams gold_recent silver_grams silver_recent]
      unless same_date && prior.currency == Current.family.currency
        excluded += %w[gold_price silver_price quote_source historical_prices historical_assets historical_ceiling historical_start historical_end historical_source]
      end
      @answers = prior.answers.except(*excluded).deep_dup
      @legacy_metals = prior.answers.values_at("gold_grams", "silver_grams").any? { |weight| weight.to_d.positive? }
      accessible = @accounts.map(&:id).to_set
      @answers.fetch("accounts", {}).keep_if { |id, _| accessible.include?(id) }.each_value do |input|
        input.delete("cash_available")
        input.delete("value_confirmed") unless same_date
      end
      Array(@answers["metal_lots"]).reject! { |lot| lot["account_id"].present? && !accessible.include?(lot["account_id"]) }
      prior.answers.dig("metal_quote", "metals")&.each { |metal| @answers.delete("#{metal}_price") }
      @date = prior.assessment_date if same_date
    end
end
