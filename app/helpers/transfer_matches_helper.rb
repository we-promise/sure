module TransferMatchesHelper
  def fee_entry_label(entry)
    [ format_money(entry.amount_money.abs), entry.account.name, entry.name, format_date(entry.date) ].join(" · ")
  end

  def fee_comparison(match)
    if match.cross_currency?
      t("transfer_matches.new.exchange_rate", from: match.debit.currency, to: match.credit.currency,
        rate: number_with_precision(match.rate, precision: 8, significant: true, strip_insignificant_zeros: true), date: l(match.debit.date))
    else
      t("transfer_matches.new.difference", amount: format_money(Money.new(match.fee_for(match.debit), match.debit.currency)))
    end
  end

  def fee_breakdown(match, leg)
    fee = match.fee_for(leg)
    key = leg == match.debit ? "debit_breakdown" : "credit_breakdown"
    t("transfer_matches.review_fee.#{key}", account: leg.account.name,
      principal: format_money(Money.new((leg.amount - fee).abs, leg.currency)),
      fee: format_money(Money.new(fee, leg.currency)), currency: leg.currency)
  end
end
