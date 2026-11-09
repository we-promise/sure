# Names for choosing an account from a list. An account the sidebar shows
# inside an institution's entry (two or more accounts of one type at the same
# institution; see BalanceSheet::AccountGroup#sidebar_entries) goes by that
# entry's name before its own, "Wise / GBP": inside the entry its own name is
# often only a currency or a type, which says little in a list of every
# account. An account whose name already starts with the institution's keeps
# its name as it is.
#
# The entries are worked out once, from the accounts the sidebar shows the
# user, so an account has the same name in every list.
class Account::OptionNames
  SEPARATOR = " / ".freeze

  def initialize(family, user: Current.user)
    @family = family
    @user = user
  end

  def [](account)
    name = account.name.to_s
    institution = institution_names[account.id]
    return name if institution.blank? || name.downcase.start_with?(institution.downcase)

    "#{institution}#{SEPARATOR}#{name}"
  end

  # [name, id] pairs for a select, in the accounts' own order.
  def options_for(accounts)
    accounts.map { |account| [ self[account], account.id ] }
  end

  private
    attr_reader :family, :user

    # The name of the sidebar entry each bundled account is in, by account id:
    # the institution group's own name if one is set, else its first account's
    # institution name or domain, as the entry shows.
    def institution_names
      @institution_names ||= begin
        scope = family.accounts.visible.alphabetically.includes(:plaid_account, :simplefin_account, account_providers: :provider)
        scope = scope.accessible_by(user) if user
        bundles = scope.to_a
          .group_by { |account| [ account.accountable_type, InstitutionGroup.key_for(account) ] }
          .select { |(_type, key), members| key && members.size >= 2 }
        saved_names = bundles.empty? ? {} : family.institution_groups.where(key: bundles.keys.map(&:last).uniq).pluck(:key, :name).to_h

        bundles.each_with_object({}) do |((_type, key), members), names|
          first = members.first
          entry_name = saved_names[key].presence || first.institution_name.presence || first.institution_domain
          members.each { |account| names[account.id] = entry_name }
        end
      end
    end
end
