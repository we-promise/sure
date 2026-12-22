module ReimbursementsHelper
  # What a member's share field shows: the amount typed before a search, else the stored
  # share when the group's shares were explicit. Blank means proportional.
  def reimbursement_member_share_value(member, draft_shares)
    return unless member.outflow?
    return draft_shares[member.entry_id] if draft_shares

    reimbursement_share_input_value(member.share || 0, member.entry.currency) if member.reimbursement.explicit_shares?
  end

  # A stored share as a number field's value: a dot decimal and no grouping in every
  # locale, as type="number" drops anything else, and every stored decimal place, so an
  # unchanged save submits the same share.
  def reimbursement_share_input_value(share, currency)
    share = share.to_d
    decimals = share.to_s("F").split(".").last.sub(/0+\z/, "").length
    precision = [ Money::Currency.new(currency).default_precision, decimals ].max

    number_with_precision(share, precision: precision, separator: ".", delimiter: "")
  end
end
