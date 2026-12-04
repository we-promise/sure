# Decisions only; the arithmetic lives in HawlEngine and Calculator.
module Zakat::Madhab::Hanafi
  module_function

  def key = :hanafi
  def hawl_mode = :endpoints
  def jewelry_zakatable? = true
  def combine_gold_silver? = true
  def deduct_debts? = true
  def minor_wealth_zakatable? = false
  def weak_receivable_past_years? = false
  def hawl_rule_id = "R6"
  def debt_rule_id = "R20"
end
