class Zakat::ChangesComponent < ApplicationComponent
  attr_reader :explanation

  def initialize(explanation:)
    @explanation = explanation
  end

  def render?
    explanation.present? && explanation.changes.any?
  end

  def money(amount) = Money.new(amount, explanation.currency)

  def increased? = explanation.delta.positive?

  def change_text(change)
    case change.kind
    when :account
      t("zakat.show.changes.account", name: change.label, from: money(change.from).format, to: money(change.to).format)
    when :nisab
      t("zakat.show.changes.nisab", from: money(change.from).format, to: money(change.to).format)
    else
      t("zakat.show.changes.#{change.kind}")
    end
  end
end
