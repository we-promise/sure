class Import::AccountMapping < Import::Mapping
  validates :mappable, presence: true, if: :requires_mapping?

  class << self
    def mappables_by_key(import, user: nil)
      unique_values = import.rows.map(&:account).uniq
      accounts = import.matchable_accounts(user).where(name: unique_values).index_by(&:name)

      # An account already matched to a name is kept, even one this user can't
      # see, so that cleaning a row never replaces a choice someone made.
      matched = import.mappings.accounts.includes(:mappable).to_h { |mapping| [ mapping.key, mapping.mappable ] }

      unique_values.index_with { |value| matched[value] || accounts[value] }
    end
  end

  # The accounts the current user can import into, without archived ones, and
  # the account already matched if they can see it, so that a read only or
  # archived match still shows its name.
  def selectable_values
    accounts = import.family.accounts.manual.selectable_or_including(mappable_id)
    if Current.user
      accounts = accounts.where(id: Account.writable_by(Current.user).select(:id))
        .or(accounts.where(id: Account.accessible_by(Current.user).where(id: mappable_id).select(:id)))
    end
    family_accounts = accounts.alphabetically.map { |account| [ account.name, account.id ] }

    unless key.blank?
      family_accounts.unshift [ "Add as new account", CREATE_NEW_KEY ]
    end

    family_accounts
  end

  def requires_selection?
    true
  end

  def values_count
    import.rows.where(account: key).count
  end

  def mappable_class
    Account
  end

  def create_mappable!
    return unless creatable?

    account = import.family.accounts.create_or_find_by!(name: key) do |new_account|
      new_account.balance = 0
      new_account.import = import
      new_account.owner = import.publisher
      new_account.currency = import.family.currency
      new_account.accountable = Depository.new
    end

    account.auto_share_with_family! if import.family.share_all_by_default?

    self.mappable = account
    save!
  end

  private
    def requires_mapping?
      (key.blank? || !create_when_empty) && import.account.nil?
    end
end
