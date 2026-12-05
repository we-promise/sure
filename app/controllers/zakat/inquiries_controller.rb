# "Ask a mufti": the user sends a question in their own words and later reads
# the answer. Only the question text reaches the mufti.
class Zakat::InquiriesController < ApplicationController
  include ZakatLocale

  def index
    @inquiries = Current.user.zakat_inquiries.includes(:answered_by).order(created_at: :desc)
    @inquiry = Current.user.zakat_inquiries.new(question: params[:q].to_s.first(2000))
    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("zakat.show.title"), zakat_path ], [ t(".title"), nil ] ]
  end

  def create
    @inquiry = Current.user.zakat_inquiries.new(question: params.require(:zakat_inquiry)[:question])

    if @inquiry.save
      redirect_to zakat_inquiries_path, notice: t(".created")
    else
      redirect_to zakat_inquiries_path, alert: t(".error", error: @inquiry.errors.full_messages.to_sentence)
    end
  end
end
