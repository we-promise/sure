# One line of a fund's holdings, as the provider reports it.
#
# `weight` is the provider's own percentage of fund assets and is stored
# unnormalised on purpose -- see the migration. `.fund_shares` is what turns a
# fund's rows into shares of the fund, and it is the one rule every reader of
# the rows goes through, so two readers cannot answer differently for the same
# fund.
class Security::Constituent < ApplicationRecord
  # A list summing to at least this many percentage points is the whole fund.
  # Reported holdings rarely sum to exactly 100 -- rounding, cash, securities
  # lending -- and that drift is normalised against the actual sum, so the
  # listed names carry the fund between them. Below it the list is partial (a
  # "top holdings" feed stopping at 80): it is divided by 100, so each name
  # keeps its reported share and the rest is reported as unlisted rather than
  # spread over the names that were listed. A list over 100 (overlapping share
  # classes, leverage) is also divided by its own sum, which scales the names
  # down to the whole fund.
  WHOLE_FUND_FROM = BigDecimal("99")
  PERCENT = BigDecimal("100")

  # `listed` maps each holding, as [ticker, exchange], to its fraction of the
  # fund, with a blank exchange keyed as nil, as the unique index reads it;
  # `unlisted` is the fraction no row names: zero for a whole-fund list, and
  # the whole fund when no row carries a usable weight.
  FundShares = Data.define(:listed, :unlisted)

  # The two columns `.fund_shares` reads, so a reader can pass plucked values
  # rather than load each row.
  Row = Data.define(:ticker, :exchange, :weight)

  belongs_to :security

  validates :ticker, presence: true
  # The unique index keys on COALESCE(exchange, ''), so a missing exchange and
  # an empty one are the same venue here too, including a row a bulk insert
  # stored with "".
  validate :ticker_unique_on_its_exchange
  # Zero is allowed, and this is not a cosmetic boundary: EODHD reports a
  # rounded `Assets_%` and returns 0 for a position too small to round up to
  # 0.01. Refusing zero would fail that one row, and with it the import that
  # stores the rest of the fund alongside it.
  #
  # A negative weight is refused on purpose. It is how a provider reports a
  # short position, and look-through models long holdings only: summed in,
  # a short would cut the total that `.fund_shares` divides by and inflate
  # every long name's share of the fund. Ingestion skips such a row and logs
  # it, and the rest of the fund is stored. Modelling shorts would be its own
  # change, with its own reader.
  #
  # The upper bound is the column's: `weight` is numeric(9,6), so 1000 would
  # pass a bare `>= 0` and then raise at the INSERT.
  validates :weight, numericality: { greater_than_or_equal_to: 0, less_than: 1000 }, allow_nil: true

  # Rows with a nil weight say nothing about the fund's split and are skipped.
  # A list whose weights sum to zero declines to answer rather than dividing
  # by it.
  def self.fund_shares(rows)
    weighted = rows.reject { |row| row.weight.nil? }
    total = weighted.sum(&:weight)
    return FundShares.new(listed: {}, unlisted: BigDecimal("1")) unless total.positive?

    divisor = total >= WHOLE_FUND_FROM ? total : PERCENT
    listed = weighted.each_with_object({}) { |row, map| map[[ row.ticker, row.exchange.presence ]] = row.weight / divisor }
    FundShares.new(listed: listed, unlisted: 1 - total / divisor)
  end

  # `securities` maps each upcased ticker to the row it means, or nil;
  # `ambiguous` holds the tickers that resolved to nil because several rows
  # matched and nothing said which one.
  Resolution = Data.define(:securities, :ambiguous)

  # Which `securities` row each constituent ticker means. A constituent is a
  # bare ticker, and `securities` allows one ticker on several exchanges, so
  # picking one of several matches would file the fund's slice under whichever
  # listing the database returned first, and the total would still add up.
  #
  # The rule: one match resolves. Several resolve only when the family holds
  # exactly one of them, because a household's own position is the best
  # evidence of which listing a fund means. Otherwise -- none held, or more
  # than one -- the ticker resolves to nil and is named in `ambiguous`, so a
  # reader can say so. A ticker with no row resolves to nil and is not
  # ambiguous. A reader should still count an unresolved constituent's value,
  # unclassified, rather than drop it.
  #
  # One query for every ticker given, so a reader can resolve a whole
  # portfolio's constituents at once rather than one fund at a time.
  def self.resolve_tickers(tickers, held_security_ids: [])
    wanted = tickers.map { |ticker| ticker.to_s.upcase }.uniq
    return Resolution.new(securities: {}, ambiguous: Set.new) if wanted.empty?

    candidates = Security.where("upper(ticker) IN (?)", wanted).group_by { |security| security.ticker.upcase }
    held = held_security_ids.to_set
    ambiguous = Set.new

    securities = wanted.index_with do |ticker|
      rows = candidates.fetch(ticker, [])
      next rows.first if rows.size <= 1

      held_rows = rows.select { |row| held.include?(row.id) }
      next held_rows.first if held_rows.one?

      ambiguous << ticker
      nil
    end

    Resolution.new(securities: securities, ambiguous: ambiguous)
  end

  private
    def ticker_unique_on_its_exchange
      return if ticker.blank?

      taken = self.class.where(security_id: security_id, ticker: ticker)
                        .where("COALESCE(exchange, '') = ?", exchange.to_s)
                        .where.not(id: id)
                        .exists?
      errors.add(:ticker, :taken) if taken
    end
end
