# frozen_string_literal: true

# Some Akahu connections report a single account that actually holds several
# managed funds, with the per-fund breakdown under `meta.portfolio`. Kernel
# Wealth is the clearest example: one "Portfolio" account containing five funds.
#
# Other connections already expose one account per fund — Simplicity sends
# "Growth Fund" and "Kiwisaver" as separate accounts, each with a single
# portfolio entry. That shape works well in Sure: every fund gets its own
# account, its own balance, and therefore its own accumulating balance history.
#
# This splitter brings the first shape in line with the second by deriving a
# synthetic account per fund, so multi-fund connections gain per-fund visibility
# and per-fund history instead of a single blended balance.
#
# Splitting is deliberately conservative. It only applies when the payload looks
# like a basket of managed funds:
#
#   * at least two portfolio entries (a single entry is already its own account)
#   * no entry carries a `symbol`
#
# The second condition keeps exchange-listed positions out. Sharesies and
# Sharesight report holdings with real tickers ("SPK"), and individual listed
# securities belong in Sure as holdings against a brokerage account, not as
# separate accounts.
#
# Once split, a portfolio stays split, so its per-fund accounts keep updating as
# funds are sold down to one. A fund that drops out of a portfolio still
# reporting other funds has been sold, and its account is closed at zero rather
# than left at its last value. An empty portfolio is treated as missing data.
class AkahuAccount::PortfolioSplitter
  SEPARATOR = AkahuAccount::SYNTHETIC_ID_SEPARATOR

  # Adds the per-fund accounts derived from each multi-fund account. The
  # originating account is kept, so one that is already linked keeps updating.
  # `previous` maps the ids of per-fund accounts created earlier to their last
  # stored payloads (see AkahuItem#synthetic_account_payloads).
  def self.expand(accounts, previous: {})
    Array(accounts).flat_map do |account_data|
      next [ account_data ] unless account_data.is_a?(Hash)

      data = account_data.with_indifferent_access
      [ data, *new(data, previous: previous).split ]
    end
  end

  def initialize(account_data, previous: {})
    @data = account_data.respond_to?(:with_indifferent_access) ? account_data.with_indifferent_access : {}
    @previous = previous.to_h.transform_keys(&:to_s).select { |id, _| parent_id.present? && id.start_with?(id_prefix) }
  end

  def split?
    return false if parent_id.blank?
    return false if funds.any? { |fund| fund[:symbol].present? }

    funds.size >= 2 || (previous.any? && funds.any?)
  end

  # Returns one synthetic account payload per fund, shaped like a regular Akahu
  # account so the rest of the import path needs no special handling.
  def split
    return [] unless split?

    current = funds.filter_map do |fund|
      key = fund_key(fund)
      next if key.blank?

      build_account(fund, key)
    end

    current + closed_accounts(current.map { |account| account["_id"] })
  end

  private

    attr_reader :data, :previous

    def id_prefix
      "#{parent_id}#{SEPARATOR}"
    end

    # Per-fund accounts whose fund is no longer reported, rebuilt from their
    # last payload with the fund at zero.
    def closed_accounts(current_ids)
      previous.except(*current_ids).filter_map do |id, payload|
        last_payload = payload.respond_to?(:with_indifferent_access) ? payload.with_indifferent_access : {}
        fund = Array(last_payload.dig(:meta, :portfolio)).first
        next unless fund.is_a?(Hash)

        closed_fund = fund.with_indifferent_access.except(:returns).merge(value: 0, shares: 0)
        build_account(closed_fund, id.delete_prefix(id_prefix))
      end
    end

    def parent_id
      @parent_id ||= (data[:_id].presence || data[:id].presence).to_s
    end

    def funds
      @funds ||= begin
        meta = data[:meta]
        entries = meta.is_a?(Hash) ? meta.with_indifferent_access[:portfolio] : nil
        Array(entries).select { |entry| entry.is_a?(Hash) }.map(&:with_indifferent_access)
      end
    end

    def fund_key(fund)
      (fund[:fund_id].presence || fund[:name].presence).to_s.strip.gsub(/\s+/, "-")
    end

    def build_account(fund, key)
      {
        "_id" => [ parent_id, key ].join(SEPARATOR),
        "name" => fund[:name].presence || key,
        "type" => data[:type],
        "status" => data[:status],
        "balance" => {
          "current" => fund[:value],
          "currency" => fund[:currency].presence || data.dig(:balance, :currency)
        }.compact,
        "connection" => data[:connection],
        "refreshed" => data[:refreshed],
        "meta" => {
          # Retained so the account can still be traced back to the Akahu
          # account it was derived from, and so the single-fund payload stays
          # available to anything that reads meta.portfolio.
          "akahu_parent_account" => parent_id,
          "portfolio" => [ fund ]
        }
      }.compact
    end
end
