# frozen_string_literal: true

module BunqItemsHelper
  # Each monetary account as a selection row: its name, then the IBAN, the
  # balance and the account flavour the setup screen already shows.
  def bunq_account_options(accounts)
    accounts.map do |account|
      details = [
        account.account_number.presence || account.bunq_account_id,
        account.currency,
        account.current_balance && number_to_currency(account.current_balance, unit: account.currency || "")
      ]

      ProviderItem::AccountSelectionComponent::Option.new(
        id: account.id,
        name: account.name,
        metadata: details.compact_blank.join(" · ")
      )
    end
  end

  # Every account starts on "Skip"; a depository account inherits the subtype
  # bunq itself reports, because the setup dialog never asks for one.
  def bunq_account_setup_defaults(bunq_accounts)
    bunq_accounts.to_h do |bunq_account|
      [ bunq_account.id, { account_type: "skip", depository_subtype: bunq_depository_subtype(bunq_account) } ]
    end
  end

  def bunq_depository_subtype(bunq_account)
    bunq_account.account_type == "savings" ? "savings" : "checking"
  end
end
