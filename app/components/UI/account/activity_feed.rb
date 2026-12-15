class UI::Account::ActivityFeed < ApplicationComponent
  include UI::Account::HiddenParamFields

  attr_reader :feed_data, :pagy, :q

  def initialize(feed_data:, pagy:, q: {})
    @feed_data = feed_data
    @pagy = pagy
    @q = q || {}
  end

  def id
    dom_id(account, :activity_feed)
  end

  def broadcast_channel
    account
  end

  def broadcast_refresh!
    Turbo::StreamsChannel.broadcast_replace_to(
      broadcast_channel,
      target: id,
      renderable: self,
      layout: false
    )
  end

  # Bonds are a preview feature, offered on manual investment accounts.
  def offers_bond_positions?
    account.supports_bond_positions? && Current.user&.preview_features_enabled?
  end

  def activity_dates
    feed_data.entries_by_date
  end

  # Hidden copies of the active filters while the Filter menu is not loaded,
  # so a search typed before opening it keeps them. The loaded menu replaces
  # them with its own inputs.
  def active_filter_fields
    flatten_params({ q: q.to_h.except("search") })
  end

  private
    def account
      feed_data.account
    end
end
