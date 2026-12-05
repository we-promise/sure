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
      @answers = prior.answers.except("confirmed", "metal_quote").deep_dup
      @answers.fetch("accounts", {}).each_value { |input| input.delete("cash_available") }
      prior.answers.dig("metal_quote", "metals")&.each do |metal|
        @answers.delete("#{metal}_price")
      end
      @answers = @answers.except("gold_price", "silver_price", "quote_source") if prior.currency != Current.family.currency
      @date = prior.assessment_date
    end
  end

  def metal_quotes
    @quote = ZakatReview::MetalQuote.current(currency: Current.family.currency)
    render layout: false
  end

  def create
    @date = Date.iso8601(params.require(:assessment_date))
    @answers = params.require(:review).permit(:gold_price, :quote_source, :gold_grams, :gold_recent,
      :silver_price, :silver_grams, :silver_recent, :confirmed).to_h
    selections = params[:accounts] || ActionController::Parameters.new
    @answers["accounts"] = selections.each_pair.filter_map do |id, fields|
      next unless fields.is_a?(ActionController::Parameters) && fields[:kind].present?
      [ id, fields.permit(:kind, :share, :recent, :cash_available).to_h ]
    end.to_h

    raise Date::Error if @date.future?
    currency = Current.family.currency
    answers = ZakatReview::MetalQuote.apply(@answers, token: params.dig(:review, :metal_quote), currency: currency, date: @date)
    review = ZakatReview.new(user: Current.user, assessment_date: @date, currency: currency,
      method_version: ZakatReview::METHOD, answers: answers)
    options = ZakatReview.connection.transaction_open? ? {} : { isolation: :repeatable_read }
    ZakatReview.transaction(**options) do
      @report = ZakatReview::Report.new(review, Current.user)
      review.update!(snapshot: @report.snapshot) if @report.complete?
    end
    if review.persisted?
      redirect_to zakat_review_path(review, locale: locale_from_param), status: :see_other
    else
      render :new, status: :unprocessable_entity
    end
  rescue Date::Error, ActionController::ParameterMissing
    @answers ||= {}
    @date ||= Date.current
    flash.now[:alert] = t("zakat.issues.date")
    render :new, status: :unprocessable_entity
  end

  def show
    @report = ZakatReview::Report.new(@review, Current.user)
    @changed = @report.revision != @review.snapshot["revision"]
  end

  private
    def load_review
      @review = ZakatReview.where(user: Current.user).find(params[:id])
    end

    def load_accounts
      @accounts = Current.user.accessible_accounts.historical
        .where(accountable_type: ZakatReview::ACCOUNT_TREATMENTS.keys).alphabetically
    end
end
