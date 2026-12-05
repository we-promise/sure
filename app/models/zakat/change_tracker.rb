# Explains what changed since the user last looked: compares a fresh result
# with the stored snapshot for the same profile, names the accounts whose
# zakatable amount moved and links the change to the most recent import or
# sync that touched them. The snapshot is then replaced with the fresh result.
class Zakat::ChangeTracker
  Change = Data.define(:previous_total, :current_total, :delta, :accounts, :causes, :hawl_changed, :since) do
    def any? = delta.nonzero? || hawl_changed
    def increased? = delta.positive?
  end

  attr_reader :user, :result

  def initialize(user:, result:)
    @user = user
    @result = result
  end

  # Returns the change (or nil on the first visit / no change) and records the
  # new snapshot. Call once per page view.
  def track!
    snapshot = ZakatSnapshot.where(user: user).find_by(profile_key: key)
    change = snapshot && diff(snapshot)
    persist!(snapshot)
    change&.any? ? change : nil
  end

  private
    def key
      [ result.profile.cache_key, result.currency ].join(":")
    end

    def diff(snapshot)
      previous = snapshot.line_totals || {}
      current = result.line_totals.transform_keys(&:to_s)
      moved = (previous.keys | current.keys).filter_map do |account_id|
        before = previous[account_id].to_f
        after = current[account_id].to_f
        next if (after - before).abs < 0.01

        account = Account.find_by(id: account_id)
        name = account&.name || result.line_items.find { |item| item.account_id.to_s == account_id }&.account_name
        { account_id: account_id, name: name, before: before, after: after, delta: (after - before).round(2) }
      end

      Change.new(
        previous_total: snapshot.total,
        current_total: result.headline_amount,
        delta: (result.headline_amount - snapshot.total).round(2),
        accounts: moved,
        causes: causes_for(moved.map { |m| m[:account_id] }, snapshot.computed_at),
        hawl_changed: snapshot.hawl_started_on != result.current_hawl&.started_on && !result.current_hawl.nil?,
        since: snapshot.computed_at
      )
    end

    # Imports and entry edits since the last visit on the accounts that moved.
    def causes_for(account_ids, since)
      return [] if account_ids.empty?

      imports = Import.where(family_id: user.family_id).where("updated_at > ?", since)
        .where(status: "complete").order(updated_at: :desc).limit(3)
        .map { |i| { kind: "import", id: i.id, label: i.type.to_s.titleize, at: i.updated_at } }

      edited = Entry.where(account_id: account_ids).where("entries.updated_at > ?", since)
      earliest = edited.minimum(:date)
      entries = edited.count.positive? ? [ { kind: "entries", count: edited.count, earliest_date: earliest } ] : []

      imports + entries
    end

    def persist!(snapshot)
      attrs = {
        total: result.headline_amount,
        currency: result.currency,
        due_on: result.current_hawl&.due_on || result.last_completed_hawl&.due_on,
        hawl_started_on: result.current_hawl&.started_on,
        line_totals: result.line_totals,
        computed_at: Time.current
      }
      if snapshot
        snapshot.update!(attrs)
      else
        ZakatSnapshot.where(user: user).create!(attrs.merge(profile_key: key))
      end
    rescue ActiveRecord::RecordNotUnique
      nil
    end
end
