class MerchantContextIconsController < ApplicationController
  before_action :require_admin!
  guard_feature unless: -> { self_hosted? && Current.user.manages_instance_settings? }
  before_action :set_merchant

  def new
    @domain = @icon.domain
    head :unprocessable_entity unless @domain && FamilyMerchant::ContextIcon.enabled?
  end

  def create
    return head :unprocessable_entity unless params[:confirmed] == "1"

    result = @icon.apply(params[:domain])
    if result == :success
      redirect_to family_merchants_path, notice: t(".success"), status: :see_other
    else
      redirect_to family_merchants_path, alert: t(".#{result}"), status: :see_other
    end
  end

  def destroy
    removed = @merchant.with_lock do
      next unless @merchant.family_id == Current.family.id && FamilyMerchant::ContextIcon.stored?(@merchant[:logo_url])

      @merchant.update!(logo_url: nil)
    end
    return head :unprocessable_entity unless removed

    redirect_to family_merchants_path, notice: t(".success"), status: :see_other
  end

  private
    def set_merchant
      @merchant = Current.family.merchants.find(params[:family_merchant_id])
      @icon = FamilyMerchant::ContextIcon.new(@merchant)
    end
end
