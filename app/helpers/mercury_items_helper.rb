# frozen_string_literal: true

module MercuryItemsHelper
  # Each account from the Mercury API as a selection row: its nickname, name or
  # legal business name, then its currency, status and type.
  def mercury_account_options(accounts)
    resolved_names = accounts.map do |account|
      account[:nickname].presence || account[:name].presence || account[:legalBusinessName].presence
    end
    name_counts = resolved_names.compact.tally

    accounts.zip(resolved_names).map do |account, base_name|
      metadata = "Mercury • USD • #{account[:status]}"
      metadata = "#{metadata} • #{account[:type].titleize}" if account[:type].present?

      display_name = base_name
      if display_name.present? && name_counts[display_name].to_i > 1
        group = accounts.zip(resolved_names).filter_map { |acc, n| acc if n == display_name }
        suffix = unique_account_suffix(account, group)
        display_name = "#{display_name} •••• #{suffix}" if suffix.present?
      end

      ProviderItem::AccountSelectionComponent::Option.new(
        id: account[:id],
        name: display_name,
        metadata: metadata
      )
    end
  end

  def unique_account_suffix(account, group)
    last4 = account[:last4].presence
    if last4 && group.count { |a| a[:last4].presence == last4 } == 1
      return last4
    end

    id = account[:id].to_s
    return nil if id.blank?

    (4..id.length).each do |len|
      tail = id.last(len)
      return tail if group.count { |a| a[:id].to_s.last(len) == tail } == 1
    end

    id
  end

  # Every account starts on "Skip"; a depository subtype is preselected when the
  # account's name suggests one.
  def mercury_account_setup_defaults(mercury_accounts)
    mercury_accounts.to_h do |mercury_account|
      [ mercury_account.id, { account_type: "skip", depository_subtype: mercury_depository_subtype(mercury_account.name) } ]
    end
  end

  def mercury_depository_subtype(account_name)
    normalized_name = account_name.to_s.downcase

    if normalized_name.match?(/\bchecking\b|\bchequing\b|\bck\b|demand\s+deposit/)
      "checking"
    elsif normalized_name.match?(/\bsavings\b|\bsv\b/)
      "savings"
    elsif normalized_name.match?(/money\s+market|\bmm\b/)
      "money_market"
    else
      ""
    end
  end
end
