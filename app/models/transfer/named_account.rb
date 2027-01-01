# The account on the other side of a transfer, which its legs' and fees' names
# usually name ("Transfer to Savings", "Payment from Checking", "Transfer fee —
# Transfer to Savings"), with that account's name as it was then. A leg keeps it
# once its transfer is gone, and a recurring series made from such a name keeps
# it too, so the name can still be read without that account by someone who
# cannot open it. A deleted account stays open to those who could open it
# when it was deleted (+reader_ids+, see .keep_readers_of) and to no one else.
class Transfer::NamedAccount < Data.define(:account_id, :account_name, :reader_ids)
  # The shape of those names, case-insensitive as a bank's label for a leg the
  # matcher paired often comes in capitals. What follows the prefix is the
  # other account's name as it was then, or a bank's text about it, which may
  # run over several lines.
  GENERATED_NAME = /\A((?:Transfer fee — )?(?:Transfer|Payment) (?:to|from) ).+\z/im

  def initialize(account_id:, account_name:, reader_ids: nil)
    super
  end

  class << self
    def of(account)
      new(account_id: account.id, account_name: account.name) if account
    end

    # From the hash #to_h stored, or nil when there is none.
    def load(stored)
      return unless stored.is_a?(Hash) && stored["account_id"].present?

      new(account_id: stored["account_id"], account_name: stored["account_name"].to_s, reader_ids: stored["reader_ids"].presence)
    end

    # The account +stored+ records while it still applies to +name+ (#named_in?,
    # with the name it was recorded with, or any name for a record without
    # one); nil otherwise.
    def applying(stored, name)
      account = load(stored)
      account if account&.named_in?(name, stored.fetch("name", name))
    end

    # Before +account+ is deleted, records on every name kept with it (a
    # transaction's, a series', a learned alias's) the users who can open it
    # now, so they still read those names as before.
    def keep_readers_of(account)
      readers = { reader_ids: account.reader_ids.to_json, account_id: account.id.to_s, now: Time.current }

      Transaction.where(id: Entry.where(account_id: account.family.accounts.select(:id), entryable_type: "Transaction").select(:entryable_id))
        .where("transactions.extra -> 'named_account' ->> 'account_id' = :account_id", readers)
        .update_all([ "extra = jsonb_set(transactions.extra, '{named_account,reader_ids}', :reader_ids::jsonb), updated_at = :now", readers ])

      series = account.family.recurring_transactions
      series.where("recurring_transactions.named_account ->> 'account_id' = :account_id", readers)
        .update_all([ "named_account = jsonb_set(named_account, '{reader_ids}', :reader_ids::jsonb), updated_at = :now", readers ])
      series.where(<<~SQL.squish, readers).update_all([ <<~SQL.squish, readers ])
        jsonb_typeof(recurring_transactions.matcher_hints -> 'alias_named_accounts') = 'object'
        AND EXISTS (SELECT 1 FROM jsonb_each(recurring_transactions.matcher_hints -> 'alias_named_accounts') AS learned
                    WHERE learned.value ->> 'account_id' = :account_id)
      SQL
        matcher_hints = jsonb_set(matcher_hints, '{alias_named_accounts}', (
          SELECT jsonb_object_agg(learned.key, CASE WHEN learned.value ->> 'account_id' = :account_id
                                                    THEN jsonb_set(learned.value, '{reader_ids}', :reader_ids::jsonb)
                                                    ELSE learned.value END)
          FROM jsonb_each(recurring_transactions.matcher_hints -> 'alias_named_accounts') AS learned
        )), updated_at = :now
      SQL
    end

    # What stands in for a hidden account inside a name. Transfer::Creator
    # writes names in English, so the stand-in is English in every locale.
    def placeholder
      I18n.t("transfer.hidden_account", locale: :en)
    end
  end

  def to_h
    { "account_id" => account_id, "account_name" => account_name, "reader_ids" => reader_ids }.compact
  end

  # Whether +text+ still refers to this account: it is +recorded_name+, the
  # name this account was recorded with, or it mentions the account. Any other
  # text is a rename that no longer names it.
  # Transaction::RECORDED_NAME_STILL_CURRENT_SQL is the same rule in SQL.
  def named_in?(text, recorded_name)
    text == recorded_name || mentioned_in?(text)
  end

  # Whether +text+ contains this account's name, in any letter case.
  def mentioned_in?(text)
    account_name.present? && text.to_s.downcase.include?(account_name.downcase)
  end

  # Whether someone who can open only the accounts in +accessible_account_ids+
  # may read this account's name: they can open it, or could when it was
  # deleted (Account::AccessibleIds knows whose ids they are).
  def readable_by?(accessible_account_ids)
    accessible_account_ids.include?(account_id) || Array(reader_ids).include?(accessible_account_ids.try(:user_id))
  end

  # +name+ as read by someone who can open only the accounts in
  # +accessible_account_ids+: unchanged when this account is one of them,
  # otherwise with the account's name replaced, everything after the prefix of
  # a name in the generated shape and any other mention of it elsewhere.
  def redact(name, accessible_account_ids)
    return name if name.blank? || readable_by?(accessible_account_ids)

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
