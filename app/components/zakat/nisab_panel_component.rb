class Zakat::NisabPanelComponent < ApplicationComponent
  attr_reader :nisab, :base

  def initialize(nisab:, base:)
    @nisab = nisab
    @base = base
  end

  def available? = nisab&.amount.present?

  def above?
    available? && base.amount >= nisab.amount.amount
  end
end
