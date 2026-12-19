# Tells a user what became of an order email they forwarded to the order mailbox.
class PurchaseMailer < ApplicationMailer
  # Sent by Purchase::MatchPendingJob for the purchase's status of the same name; one the purchase
  # has left by delivery would tell an outdated story and isn't sent.
  STATUS_NOTICES = %w[matched unmatched needs_matching].freeze

  helper_method :purchase_heading, :purchase_total, :purchase_transaction_entry

  def processed
    purchase_mail(:processed)
  end

  def matched
    purchase_mail(:matched)
  end

  def unmatched
    purchase_mail(:unmatched)
  end

  def needs_matching
    purchase_mail(:needs_matching)
  end

  def rejected
    @reason = params[:purchase].review_reasons.reverse.find { _1["reason"].in?(%w[duplicate not_an_order]) }
    # Duplicates are found family-wide; another member's copy may not be one the user can see.
    @duplicate_visible = @reason&.dig("reason") == "duplicate" && existing_purchase_visible?(@reason["purchase_id"])
    @existing_purchase_url = purchase_url(@reason["purchase_id"]) if @duplicate_visible
    purchase_mail(:rejected)
  end

  def failed
    purchase_mail(:failed)
  end

  def preview_required
    @user = params[:user]
    I18n.with_locale(locale_for(@user)) do
      @preferences_url = settings_preferences_url
      mail(to: @user.email, subject: t(".subject", product_name:))
    end
  end

  private
    # Checked when the mail is delivered, not only when it was queued: the user may have turned
    # preview features off, or the purchase moved on, meanwhile.
    def purchase_mail(action)
      @purchase = params[:purchase]
      @user = @purchase.user
      return unless @user.preview_features_enabled?
      return if action.to_s.in?(STATUS_NOTICES) && @purchase.status != action.to_s

      I18n.with_locale(locale_for(@user)) do
        @purchase_url = purchase_url(@purchase)
        @to_match_url = purchases_url(tab: "to_match")
        mail(to: @user.email, subject: t("purchase_mailer.#{action}.subject", merchant: merchant_name, total: purchase_total))
      end
    end

    # The earlier purchase may be another member's that this user can't open.
    def existing_purchase_visible?(id)
      purchase = params[:purchase]
      id.present? && purchase.user.present? && Purchase.visible_to(purchase.user).where(family: purchase.family).exists?(id)
    end

    def locale_for(user)
      user.locale.presence || I18n.default_locale
    end

    def merchant_name
      @purchase.merchant.presence || t("purchase_mailer.unknown_merchant")
    end

    # "…your order from Allegro", or just "…your order" when the shop wasn't read.
    def purchase_heading
      key = @purchase.merchant.present? ? "heading" : "heading_unknown_merchant"
      t("purchase_mailer.#{action_name}.#{key}", merchant: @purchase.merchant)
    end

    def purchase_total
      @purchase.amount_text(@purchase.total)
    end

    # Only while the owner can still see its account: mail goes out later, and access may have
    # been taken away since the link.
    def purchase_transaction_entry
      entry = @purchase.linked_transaction&.entry
      entry if entry && Account.accessible_by(@purchase.user).exists?(id: entry.account_id)
    end
end
