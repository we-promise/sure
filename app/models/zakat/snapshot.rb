# A saved copy of what the Zakat page showed, written only when the answer
# changed. Comparing the last two explains "why did my zakat change?".
class Zakat::Snapshot < ApplicationRecord
  Change = Data.define(:kind, :label, :from, :to, :account_id) do
    def delta = to - from
  end
  Explanation = Data.define(:from_due, :to_due, :currency, :since, :changes) do
    def delta = to_due - from_due
  end

  KEEP = 50

  belongs_to :user

  scope :recent, -> { order(created_at: :desc) }

  def self.record!(user, result)
    digest = digest_for(result)
    latest = user.zakat_snapshots.recent.first
    return latest if latest&.digest == digest

    snapshot = user.zakat_snapshots.create!(
      as_of: result.as_of, madhab: result.madhab, status: result.status,
      currency: result.zakat_due.currency.iso_code,
      zakat_due: result.zakat_due.amount, base: result.base.amount,
      nisab: result.nisab&.amount&.amount, digest: digest,
      data: {
        "lines" => (result.lines + result.deductions).filter_map do |line|
          next unless line.account_id

          { "account_id" => line.account_id, "name" => line.account_name,
            "category" => line.category, "zakatable" => line.zakatable.amount.to_s }
        end,
        "nisab_price_date" => result.nisab&.price_date&.iso8601
      }
    )
    user.zakat_snapshots.recent.offset(KEEP).destroy_all
    snapshot
  end

  def self.digest_for(result)
    parts = [ result.status, result.madhab, result.zakat_due.amount.round(2), result.base.amount.round(2),
              result.nisab&.amount&.amount&.round(2) ]
    parts += (result.lines + result.deductions).map { |l| [ l.account_id, l.category, l.zakatable.amount.round(2) ] }
    Digest::SHA256.hexdigest(parts.to_json)
  end

  # nil until there are two snapshots to compare.
  def self.latest_explanation_for(user)
    current, previous = user.zakat_snapshots.recent.limit(2).to_a
    return nil if previous.nil?

    Explanation.new(from_due: previous.zakat_due, to_due: current.zakat_due, currency: current.currency,
                    since: previous.created_at, changes: current.changes_from(previous))
  end

  # Largest money movements first; setting and status changes lead.
  def changes_from(previous)
    changes = []
    changes << Change.new(kind: :madhab, label: nil, from: 0, to: 0, account_id: nil) if madhab != previous.madhab
    changes << Change.new(kind: :status, label: "#{previous.status}→#{status}", from: 0, to: 0, account_id: nil) if status != previous.status
    if nisab && previous.nisab && nisab.round(2) != previous.nisab.round(2)
      changes << Change.new(kind: :nisab, label: nil, from: previous.nisab, to: nisab, account_id: nil)
    end

    before = previous.line_amounts
    after = line_amounts
    (before.keys | after.keys).each do |account_id|
      from = before.dig(account_id, :amount) || BigDecimal("0")
      to = after.dig(account_id, :amount) || BigDecimal("0")
      next if from.round(2) == to.round(2)

      label = after.dig(account_id, :name) || before.dig(account_id, :name)
      changes << Change.new(kind: :account, label: label, from: from, to: to, account_id: account_id)
    end

    changes.sort_by { |c| [ c.kind == :account ? 1 : 0, -c.delta.abs ] }
  end

  def line_amounts
    Array(data["lines"]).each_with_object({}) do |line, h|
      h[line["account_id"]] = { name: line["name"], amount: BigDecimal(line["zakatable"].to_s) }
    end
  end
end
