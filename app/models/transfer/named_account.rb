# The account on the other side of a transfer, which its legs' and fees' names
# usually name ("Transfer to Savings", "Payment from Checking", "Transfer fee —
# Transfer to Savings"), with that account's name as it was then. A leg keeps it
# once its transfer is gone, and a recurring series made from such a name keeps
# it too, so the name can still be read without that account by someone who
# cannot open it. A deleted account is open to no one.
class Transfer::NamedAccount < Data.define(:account_id, :account_name)
  # The shape of those names, case-insensitive as a bank's label for a leg the
  # matcher paired often comes in capitals. What follows the prefix is the
  # other account's name as it was then, or a bank's text about it.
  GENERATED_NAME = /\A((?:Transfer fee — )?(?:Transfer|Payment) (?:to|from) ).+\z/i

  class << self
    def of(account)
      new(account_id: account.id, account_name: account.name) if account
    end

    # From the hash #to_h stored, or nil when there is none.
    def load(stored)
      return unless stored.is_a?(Hash) && stored["account_id"].present?

      new(account_id: stored["account_id"], account_name: stored["account_name"].to_s)
    end

    # What stands in for a hidden account inside a name. Transfer::Creator
    # writes names in English, so the stand-in is English in every locale.
    def placeholder
      I18n.t("transfer.hidden_account", locale: :en)
    end
  end

  def to_h
    { "account_id" => account_id, "account_name" => account_name }
  end

  # +name+ as read by someone who can open only the accounts in
  # +accessible_account_ids+: unchanged when this account is one of them,
  # otherwise with the account's name replaced, everything after the prefix of
  # a name in the generated shape and any other mention of it elsewhere.
  def redact(name, accessible_account_ids)
    return name if name.blank? || accessible_account_ids.include?(account_id)

    placeholder = self.class.placeholder
    if (generated = GENERATED_NAME.match(name))
      # The tail may be a bank reference or the rest of a longer former name
      # ("Savings Joint" since renamed "Savings"); nothing tells them apart.
      "#{generated[1]}#{placeholder}"
    elsif account_name.present?
      name.gsub(/#{Regexp.escape(account_name)}/i, placeholder)
    else
      name
    end
  end
end
