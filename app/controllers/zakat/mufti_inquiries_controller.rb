# The mufti's queue: questions from every family, shown without the asker's
# accounts or figures. Only users with a Zakat::Mufti record can open it.
class Zakat::MuftiInquiriesController < ApplicationController
  include ZakatLocale

  before_action :require_mufti!

  def index
    @pending = Zakat::Inquiry.pending.includes(:user).order(:created_at)
    @answered = Zakat::Inquiry.answered.includes(:user).order(answered_at: :desc).limit(20)
    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("zakat.show.title"), zakat_path ], [ t(".title"), nil ] ]
  end

  def update
    inquiry = Zakat::Inquiry.find(params[:id])
    answer = params.require(:zakat_inquiry)[:answer].to_s.strip

    if answer.present? && inquiry.answer!(answer, by: Current.user)
      redirect_to zakat_mufti_inquiries_path, notice: t(".answered")
    else
      redirect_to zakat_mufti_inquiries_path, alert: t(".blank")
    end
  rescue ActiveRecord::RecordInvalid => e
    redirect_to zakat_mufti_inquiries_path, alert: e.record.errors.full_messages.to_sentence
  end

  private
    def require_mufti!
      redirect_to zakat_path, alert: t("zakat.mufti_inquiries.forbidden") unless Current.user.zakat_mufti?
    end
end
