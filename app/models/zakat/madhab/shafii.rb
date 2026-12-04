# Decisions only; the arithmetic lives in HawlEngine and Calculator.
module Zakat::Madhab::Shafii
  module_function

  def key = :shafii
  def hawl_mode = :continuous
  def jewelry_zakatable? = false
  def combine_gold_silver? = false
  def deduct_debts? = false
  def minor_wealth_zakatable? = true
  def weak_receivable_past_years? = true
  def hawl_rule_id = "R7"
  def debt_rule_id = "R21"
end
