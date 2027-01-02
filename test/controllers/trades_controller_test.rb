require "test_helper"

class TradesControllerTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier
  include EntryableResourceInterfaceTest, EntriesTestHelper
  include GoalPledgeTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @entry = entries(:trade)
  end

  # The header used to read the amount's sign and call every trade a buy or a
  # sell, so an inbound transfer — Questrade journals one, and so do the
  # self-custody wallets — was shown as a purchase it never was.
  test "the header calls a labelled trade what it is, not a buy or a sell" do
    @entry.trade.update!(investment_activity_label: "Transfer")

    get trade_url(@entry)

    assert_response :success
    # Scoped to the header's own line: "Buy" also appears in the quick-edit
    # picker further down the page.
    assert_select "span.text-secondary.text-sm", text: I18n.t("trades.header.transfer")
    assert_select "span.text-secondary.text-sm", text: I18n.t("trades.header.buy"), count: 0
  end

  # A quote in the listing's currency was shown and netted against the trade's
  # price as if both were in the trade's currency. 10 bought at 180 EUR, quoted
  # at 200 USD, USD->EUR 0.9: the position is worth what it cost.
  test "the header converts a quote in another currency to the trade's" do
    @entry.update!(amount: 1800, currency: "EUR")
    @entry.trade.update!(qty: 10, price: 180, fee: 0, currency: "EUR")
    Security.any_instance.stubs(:current_price).returns(Money.new(200, "USD"))
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)

    get trade_url(@entry)

    assert_response :success
    assert_select "dd", text: /#{Regexp.escape(Money.new(180, "EUR").format)}\s*\(#{Regexp.escape(Money.new(200, "USD").format)}\)/
    assert_select "dd p", text: I18n.t("shared.trend_change.no_change")
  end

  test "the German header localizes supported provider activity labels" do
    @user.update!(locale: "de")

    translations = {
      "Buy" => "Kaufen",
      "Contribution" => "Einlage",
      "Dividend" => "Dividende",
      "Exchange" => "Umtausch",
      "Fee" => "Gebühr",
      "Interest" => "Zinsen",
      "Other" => "Sonstige",
      "Reinvestment" => "Reinvestition",
      "Sell" => "Verkaufen",
      "Sweep In" => "Sweep In",
      "Sweep Out" => "Sweep Out",
      "Transfer" => "Überweisung",
      "Withdrawal" => "Entnahme"
    }

    assert_equal Trade::ACTIVITY_LABELS.sort, translations.keys.sort

    translations.each do |activity_label, translation|
      key = activity_label.parameterize(separator: "_")

      assert_equal translation,
                   I18n.t("trades.header.#{key}", locale: :de, fallback: false, default: nil)

      @entry.trade.update!(investment_activity_label: activity_label)

      get trade_url(@entry)

      assert_response :success
      assert_select "span.text-secondary.text-sm", text: translation
    end
  end

  test "an unlabelled trade still reads from the amount" do
    @entry.trade.update!(investment_activity_label: nil)

    get trade_url(@entry)

    assert_response :success
    expected = @entry.amount.positive? ? I18n.t("trades.header.buy") : I18n.t("trades.header.sell")
    assert_select "span.text-secondary.text-sm", text: expected
  end

  # A label this view has no wording for must not blank the line out.
  test "an unknown label falls back rather than rendering nothing" do
    @entry.trade.update!(investment_activity_label: "Sweep In")
    I18n.backend.store_translations(:en, trades: { header: { sweep_in: nil } })

    get trade_url(@entry)

    assert_response :success
    expected = @entry.amount.positive? ? I18n.t("trades.header.buy") : I18n.t("trades.header.sell")
    assert_select "span.text-secondary.text-sm", text: expected
  ensure
    I18n.reload!
  end

  test "updates trade entry" do
    assert_no_difference [ "Entry.count", "Trade.count" ] do
      patch trade_url(@entry), params: {
        entry: {
          currency: "USD",
          entryable_attributes: {
            id: @entry.entryable_id,
            qty: 20,
            price: 20
          }
        }
      }
    end

    @entry.reload

    assert_enqueued_with job: SyncJob

    assert_equal 20, @entry.trade.qty
    assert_equal 20, @entry.trade.price
    assert_equal "USD", @entry.currency

    assert_redirected_to account_url(@entry.account)
  end

  test "an unchanged drawer update leaves the trade eligible for provider refresh" do
    assert_no_enqueued_jobs only: SyncJob do
      patch trade_url(@entry), params: { entry: { name: @entry.name } }
    end

    assert_redirected_to account_url(@entry.account)
    assert_not @entry.reload.user_modified?
    assert_empty @entry.locked_attributes
    assert_empty @entry.trade.locked_attributes
  end

  test "editing a Trading 212 FOP fill through the drawer preserves zero cash" do
    @entry.update!(source: "trading212", amount: 0, name: "Transfer shares")
    @entry.trade.update!(qty: -10, price: 25, investment_activity_label: "Transfer",
                         extra: { "trading212" => { "fop" => true } })

    assert_no_enqueued_jobs only: SyncJob do
      patch trade_url(@entry), params: {
        entry: { nature: "inflow", entryable_attributes: { id: @entry.entryable_id, qty: 10, price: 25, fee: "" } }
      }
    end
    assert_redirected_to account_url(@entry.account)
    assert_equal "Transfer shares", @entry.reload.name
    assert_not @entry.user_modified?
    assert_empty @entry.locked_attributes
    assert_empty @entry.trade.locked_attributes

    patch trade_url(@entry), params: {
      entry: { nature: "inflow", entryable_attributes: { id: @entry.entryable_id, qty: 10, price: 28, fee: "" } }
    }
    assert_redirected_to account_url(@entry.account)
    assert_equal 0, @entry.reload.amount
    assert_equal(-10, @entry.trade.qty)
    assert_equal 28, @entry.trade.price
    assert_equal "Transfer", @entry.trade.investment_activity_label
    assert_equal "Transfer shares", @entry.name

    @entry.update!(amount: -280)
    patch trade_url(@entry), params: { entry: { notes: "Corrected transfer" } }
    assert_redirected_to account_url(@entry.account)
    assert_equal 0, @entry.reload.amount

    patch trade_url(@entry), params: { entry: { amount: -280 } }
    assert_redirected_to account_url(@entry.account)
    assert_equal 0, @entry.reload.amount

    @entry.trade.update!(extra: {})
    patch trade_url(@entry), params: {
      entry: { amount: 0, nature: "inflow", entryable_attributes: { id: @entry.entryable_id, qty: 10, price: 29 } }
    }
    assert_redirected_to account_url(@entry.account)
    assert_equal 0, @entry.reload.amount

    patch trade_url(@entry), params: {
      entry: { amount: -285, nature: "inflow", entryable_attributes: { id: @entry.entryable_id, qty: 10, price: 29 } }
    }
    assert_redirected_to account_url(@entry.account)
    assert_equal(-285, @entry.reload.amount)
  end

  test "drawer price edits preserve cash corrections through transfer repair" do
    adapter = Account::ProviderImportAdapter.new(@entry.account)
    [ nil, false ].each do |classification|
      attributes = { external_id: "drawer_price_edit_#{classification}", source: Trading212Account::ActivitiesProcessor::SOURCE, security: @entry.trade.security,
                     quantity: -2, price: 100, amount: -200, currency: @entry.currency, date: @entry.date }
      entry = adapter.import_trade(**attributes, name: "Imported execution", cashless_transfer: classification)

      patch trade_url(entry), params: {
        entry: { nature: "inflow", entryable_attributes: { id: entry.entryable_id, qty: 2, price: 110 } }
      }

      assert_redirected_to account_url(entry.account)
      assert_equal(-220, entry.reload.amount)
      assert_not entry.locked?(:amount)
      assert_not entry.locked?(:name)

      patch trade_url(entry), params: { entry: { amount: 0, name: "My correction" } }
      assert_redirected_to account_url(entry.account)
      locks = entry.reload.locked_attributes.slice("amount", "name")
      patch trade_url(entry), params: {
        entry: { nature: "inflow", entryable_attributes: { id: entry.entryable_id, qty: 2, price: 115 } }
      }
      assert_redirected_to account_url(entry.account)
      assert_equal 0, entry.reload.amount
      assert_equal "My correction", entry.name
      assert_equal locks, entry.locked_attributes.slice("amount", "name")

      2.times { adapter.import_trade(**attributes.merge(amount: 0), activity_label: "Transfer", cashless_transfer: true) }

      assert_equal 0, entry.reload.amount
      assert_equal "Transfer", entry.trade.investment_activity_label
      assert_equal 115, entry.trade.price
    end
  end

  test "creates deposit entry" do
    from_account = accounts(:depository) # Account the deposit is coming from

    assert_difference -> { Entry.count } => 2,
                      -> { Transaction.count } => 2,
                      -> { Transfer.count } => 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "deposit",
          date: Date.current,
          amount: 10,
          currency: "USD",
          transfer_account_id: from_account.id
        }
      }
    end

    assert_redirected_to @entry.account
  end

  # A deposit or withdrawal books an entry on the other account too, so that
  # account needs write permission, not just the investment account.
  test "a withdrawal cannot book into an account the member may only read" do
    sign_in_as_member_with_writable_investment

    assert_no_difference [ "Entry.count", "Transfer.count" ] do
      post trades_url(account_id: @investment.id), params: {
        model: { type: "withdrawal", date: Date.current, amount: 10, currency: "USD", transfer_account_id: accounts(:credit_card).id }
      }
    end

    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "a deposit cannot draw from another member's private account" do
    sign_in_as_member_with_writable_investment

    assert_no_difference [ "Entry.count", "Transfer.count" ] do
      post trades_url(account_id: @investment.id), params: {
        model: { type: "deposit", date: Date.current, amount: 10, currency: "USD", transfer_account_id: accounts(:connected).id }
      }
    end

    assert_response :not_found
  end

  test "a member can still book a withdrawal into an account shared with full control" do
    sign_in_as_member_with_writable_investment

    assert_difference -> { Transfer.count } => 1 do
      post trades_url(account_id: @investment.id), params: {
        model: { type: "withdrawal", date: Date.current, amount: 10, currency: "USD", transfer_account_id: accounts(:depository).id }
      }
    end

    assert_redirected_to @investment
  end

  # The price and the fee each had a model[currency] picker, and the fee's,
  # submitted last, overrode the currency picked for the price.
  test "a buy form submits one currency, the price's, which the fee follows" do
    get new_trade_url(account_id: @entry.account_id, type: "buy")

    assert_response :success
    assert_select "select[name='model[currency]']", count: 1
    assert_select "[data-money-field-currency-source-value] input[name='model[fee]']"
  end

  test "the transfer account picker only offers accounts the member may write to" do
    sign_in_as_member_with_writable_investment

    get new_trade_url(account_id: @investment.id, type: "withdrawal")

    assert_response :success
    assert_select "input[type=hidden][name='model[transfer_account_id]']"
    assert_select "[role=option][data-value='#{accounts(:depository).id}']"
    assert_select "[role=option][data-value='#{accounts(:credit_card).id}']", count: 0
    assert_select "[role=option][data-value='#{accounts(:connected).id}']", count: 0
  end

  test "creates withdrawal entry" do
    to_account = accounts(:depository) # Account the withdrawal is going to

    assert_difference -> { Entry.count } => 2,
                      -> { Transaction.count } => 2,
                      -> { Transfer.count } => 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "withdrawal",
          date: Date.current,
          amount: 10,
          currency: "USD",
          transfer_account_id: to_account.id
        }
      }
    end

    assert_redirected_to @entry.account
  end

  test "deposit and withdrawal has optional transfer account" do
    assert_difference -> { Entry.count } => 1,
                      -> { Transaction.count } => 1,
                      -> { Transfer.count } => 0 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "withdrawal",
          date: Date.current,
          amount: 10,
          currency: "USD"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert created_entry.amount.positive?
    assert_redirected_to @entry.account
  end

  test "creates interest entry as trade with synthetic cash security when no ticker given" do
    assert_difference [ "Entry.count", "Trade.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "interest",
          date: Date.current,
          amount: 10,
          currency: "USD"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert created_entry.amount.negative?
    assert created_entry.trade?
    assert created_entry.trade.security.cash?
    assert_equal "Interest", created_entry.name
    assert_redirected_to @entry.account
  end

  test "creates interest entry as trade with security when ticker given" do
    assert_difference [ "Entry.count", "Trade.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "interest",
          date: Date.current,
          amount: 10,
          currency: "USD",
          ticker: "AAPL|XNAS"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert created_entry.amount.negative?
    assert created_entry.trade?
    assert_equal "AAPL", created_entry.trade.security.ticker
    assert_equal "Interest: AAPL", created_entry.name
    assert_redirected_to @entry.account
  end

  test "creates dividend entry as trade with required security" do
    assert_difference [ "Entry.count", "Trade.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "dividend",
          date: Date.current,
          amount: 25,
          currency: "USD",
          ticker: "AAPL|XNAS"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert created_entry.amount.negative?
    assert created_entry.trade?
    assert_equal 0, created_entry.trade.qty
    assert_equal "AAPL", created_entry.trade.security.ticker
    assert_equal "Dividend: AAPL", created_entry.name
    assert_equal "Dividend", created_entry.trade.investment_activity_label
    assert_redirected_to @entry.account
  end

  # The settlement is queued once the dividend has committed. A queue failure
  # there must not look like a failed request, which would invite a second one.
  test "creating a dividend succeeds when only the placeholder settlement cannot be queued" do
    Security.create!(ticker: "PNDY", offline: true, offline_reason: "resolution_pending")
    listed = Security.create!(ticker: "PNDY", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "PNDY", name: "Pending Co", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    ])
    failing_adapter = stub
    failing_adapter.stubs(:enqueue).raises(StandardError, "queue unavailable")
    SecurityPlaceholderSettlementJob.stubs(:queue_adapter).returns(failing_adapter)

    assert_enqueued_with(job: SyncJob) do
      assert_difference [ "Entry.count", "Trade.count" ], 1 do
        post trades_url(account_id: @entry.account_id), params: {
          model: {
            type: "dividend",
            date: Date.current,
            amount: 25,
            currency: "USD",
            manual_ticker: "PNDY"
          }
        }
      end
    end

    assert_redirected_to @entry.account
    assert_equal I18n.t("entries.create.success"), flash[:notice]

    dividend = Entry.order(created_at: :desc).first
    assert_equal listed, dividend.trade.security
    assert dividend.locked?(:amount)
    assert dividend.user_modified?

    failure = DebugLogEntry.where(category: "security_resolution", level: "error").sole
    assert_equal @user.family, failure.family
  end

  test "creating dividend without security returns error" do
    assert_no_difference [ "Entry.count", "Trade.count" ] do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "dividend",
          date: Date.current,
          amount: 25,
          currency: "USD"
        }
      }
    end

    assert_response :unprocessable_entity
  end

  test "creates trade buy entry with fee" do
    assert_difference [ "Entry.count", "Trade.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "buy",
          date: Date.current,
          ticker: "NVDA (NASDAQ)",
          qty: 10,
          price: 20,
          fee: 9.95,
          currency: "USD"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert_in_delta 209.95, created_entry.amount.to_f, 0.001
    assert_in_delta 9.95, created_entry.trade.fee.to_f, 0.001
    assert_redirected_to account_url(created_entry.account)
  end

  test "creates trade sell entry with fee" do
    assert_difference [ "Entry.count", "Trade.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "sell",
          date: Date.current,
          ticker: "AAPL (NYSE)",
          qty: 10,
          price: 20,
          fee: 9.95,
          currency: "USD"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    # sell: signed_amount = -10 * 20 + 9.95 = -190.05
    assert_in_delta(-190.05, created_entry.amount.to_f, 0.001)
    assert_in_delta 9.95, created_entry.trade.fee.to_f, 0.001
    assert_redirected_to account_url(created_entry.account)
  end

  test "creates trade buy entry without fee defaults to zero" do
    post trades_url(account_id: @entry.account_id), params: {
      model: {
        type: "buy",
        date: Date.current,
        ticker: "NVDA (NASDAQ)",
        qty: 10,
        price: 20,
        currency: "USD"
      }
    }

    created_entry = Entry.order(created_at: :desc).first

    assert_in_delta 200, created_entry.amount.to_f, 0.001
    assert_equal 0, created_entry.trade.fee.to_f
  end

  test "update includes fee in amount" do
    patch trade_url(@entry), params: {
      entry: {
        currency: "USD",
        nature: "outflow",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 10,
          price: 20,
          fee: 9.95
        }
      }
    }

    @entry.reload

    assert_in_delta 209.95, @entry.amount.to_f, 0.001
    assert_in_delta 9.95, @entry.trade.fee.to_f, 0.001
  end

  # The drawer's price and fee share one auto-submitting form, so saving
  # either sends back the price as displayed.
  test "the drawer shows the stored price unrounded and a zero fee as empty" do
    @entry.trade.update!(price: 3.224201, fee: 0)

    get trade_url(@entry)

    assert_select "input[name='entry[entryable_attributes][price]'][value='3.224201']"
    fee = css_select("input[name='entry[entryable_attributes][fee]']").first
    assert_nil fee["value"]
    assert_equal "0", fee["placeholder"]
  end

  test "the drawer pads a whole price to the currency's decimals" do
    @entry.trade.update!(price: 150, fee: 9.95)

    get trade_url(@entry)

    assert_select "input[name='entry[entryable_attributes][price]'][value='150.00']"
    assert_select "input[name='entry[entryable_attributes][fee]'][value='9.95']"
  end

  test "a fee left empty in the drawer saves as zero" do
    @entry.trade.update!(fee: 5)

    patch trade_url(@entry), params: {
      entry: {
        currency: "USD",
        nature: "outflow",
        entryable_attributes: { id: @entry.entryable_id, qty: 10, price: "3.224201", fee: "" }
      }
    }

    @entry.reload
    assert_equal 0, @entry.trade.fee
    assert_equal BigDecimal("3.224201"), @entry.trade.price
    assert_equal BigDecimal("32.2420"), @entry.amount
  end

  test "creates trade buy entry" do
    assert_difference [ "Entry.count", "Trade.count", "Security.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "buy",
          date: Date.current,
          ticker: "NVDA (NASDAQ)",
          qty: 10,
          price: 10,
          currency: "USD"
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert created_entry.amount.positive?
    assert created_entry.trade.qty.positive?
    assert_equal "Entry created", flash[:notice]
    assert_enqueued_with job: SyncJob
    assert_redirected_to account_url(created_entry.account)
  end

  test "creates trade sell entry" do
    assert_difference [ "Entry.count", "Trade.count" ], 1 do
      post trades_url(account_id: @entry.account_id), params: {
        model: {
          type: "sell",
          ticker: "AAPL (NYSE)",
          date: Date.current,
          currency: "USD",
          qty: 10,
          price: 10
        }
      }
    end

    created_entry = Entry.order(created_at: :desc).first

    assert created_entry.amount.negative?
    assert created_entry.trade.qty.negative?
    assert_equal "Entry created", flash[:notice]
    assert_enqueued_with job: SyncJob
    assert_redirected_to account_url(created_entry.account)
  end

  test "unlock clears protection flags on user-modified entry" do
    # Mark as protected with locked_attributes on both entry and entryable
    @entry.update!(user_modified: true, locked_attributes: { "name" => Time.current.iso8601 })
    @entry.trade.update!(locked_attributes: { "qty" => Time.current.iso8601 })

    assert @entry.reload.protected_from_sync?

    post unlock_trade_path(@entry.trade)

    assert_redirected_to account_path(@entry.account)
    assert_equal "Entry unlocked. It may be updated on next sync.", flash[:notice]

    @entry.reload
    assert_not @entry.user_modified?
    assert_empty @entry.locked_attributes, "Entry locked_attributes should be cleared"
    assert_empty @entry.trade.locked_attributes, "Trade locked_attributes should be cleared"
    assert_not @entry.protected_from_sync?
  end

  test "unlock clears import_locked flag" do
    @entry.update!(import_locked: true)

    assert @entry.reload.protected_from_sync?

    post unlock_trade_path(@entry.trade)

    assert_redirected_to account_path(@entry.account)
    @entry.reload
    assert_not @entry.import_locked?
    assert_not @entry.protected_from_sync?
  end

  test "update locks saved attributes" do
    assert_not @entry.user_modified?
    assert_empty @entry.trade.locked_attributes

    patch trade_url(@entry), params: {
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }

    @entry.reload
    assert @entry.user_modified?
    assert @entry.trade.locked_attributes.key?("qty")
    assert @entry.trade.locked_attributes.key?("price")
  end

  test "turbo stream update includes lock icon for protected entry" do
    assert_not @entry.user_modified?

    patch trade_url(@entry), params: {
      entry: {
        currency: "USD",
        nature: "outflow",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    assert_match(/turbo-stream/, response.content_type)
    # The turbo stream should contain the lock icon link with protection tooltip
    assert_match(/title="Protected from sync"/, response.body)
    # And should contain the lock SVG (the path for lock icon)
    assert_match(/M7 11V7a5 5 0 0 1 10 0v4/, response.body)
  end

  test "quick edit badge update locks activity label" do
    assert_not @entry.user_modified?
    assert_empty @entry.trade.locked_attributes
    original_label = @entry.trade.investment_activity_label

    # Mimic the quick edit badge JSON request
    patch trade_url(@entry),
      params: {
        entry: {
          entryable_attributes: {
            id: @entry.entryable_id,
            investment_activity_label: original_label == "Buy" ? "Sell" : "Buy"
          }
        }
      }.to_json,
      headers: {
        "Content-Type" => "application/json",
        "Accept" => "text/vnd.turbo-stream.html"
      }

    assert_response :success
    assert_match(/turbo-stream/, response.content_type)
    # The turbo stream should contain the lock icon
    assert_match(/title="Protected from sync"/, response.body)

    @entry.reload
    assert @entry.user_modified?, "Entry should be marked as user_modified"
    assert @entry.trade.locked_attributes.key?("investment_activity_label"), "investment_activity_label should be locked"
    assert @entry.protected_from_sync?, "Entry should be protected from sync"
  end

  test "turbo stream update replaces the entry row with the compact partial when compact preview is enabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => true))

    patch trade_url(@entry), params: {
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    assert_match(/turbo-stream/, response.content_type)
    doc = Nokogiri::HTML::Document.parse(response.body)
    entry_row_stream = doc.css("turbo-stream[action='replace']").find { |s| s["target"] == dom_id(@entry) }
    assert entry_row_stream.present?, "Expected a turbo-stream replacing the entry row"
    # Compact partial renders a flex row; the full-size partial renders a grid-cols-12 row instead
    assert_no_match(/grid-cols-12/, entry_row_stream.to_html)
  end

  test "turbo stream update replaces the entry row with the full-size partial when compact preview is disabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false, "transactions_compact" => true, "transactions_group_by_date" => true))

    patch trade_url(@entry), params: {
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    doc = Nokogiri::HTML::Document.parse(response.body)
    entry_row_stream = doc.css("turbo-stream[action='replace']").find { |s| s["target"] == dom_id(@entry) }
    assert entry_row_stream.present?, "Expected a turbo-stream replacing the entry row"
    assert_match(/grid-cols-12/, entry_row_stream.to_html)
  end

  test "turbo_stream update renders balance from explicit view_ctx/is_filtered params without referer" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))

    patch trade_url(@entry), params: {
      view_ctx: "account",
      is_filtered: "0",
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    assert_match(/w-30 shrink-0 justify-end/, turbo_stream_row_html(@entry),
      "unfiltered account context should render the running balance")
  end

  test "turbo_stream update hides balance for explicit filtered or global context" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))

    patch trade_url(@entry), params: {
      view_ctx: "account",
      is_filtered: "1",
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    assert_no_match(/w-30 shrink-0 justify-end/, turbo_stream_row_html(@entry))
    row_links = Nokogiri::HTML.fragment(turbo_stream_row_html(@entry)).css("a").map { |link| link["href"] }
    assert_includes row_links, entry_path(@entry, view_ctx: "account", is_filtered: true)

    patch trade_url(@entry), params: {
      view_ctx: "global",
      is_filtered: "0",
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 60,
          price: 25
        }
      }
    }, headers: { "Referer" => account_url(@entry.account) }, as: :turbo_stream

    assert_response :success
    assert_no_match(/w-30 shrink-0 justify-end/, turbo_stream_row_html(@entry),
      "explicit global context must win over an account referer")
  end

  test "trade show drawer renders explicit view_ctx/is_filtered hidden fields" do
    get trade_url(@entry, view_ctx: "account", is_filtered: "1")

    assert_response :success
    assert_select "input[type='hidden'][name='view_ctx'][value='account']", minimum: 1
    assert_select "input[type='hidden'][name='is_filtered'][value='1']", minimum: 1
    assert_select "input#view_ctx", count: 0
    assert_select "input#is_filtered", count: 0
  end

  test "compact trade row mobile subtitle has no orphan bullet" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))

    patch trade_url(@entry), params: {
      view_ctx: "global",
      is_filtered: "0",
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    doc = Nokogiri::HTML.fragment(turbo_stream_row_html(@entry))
    mobile_spans = doc.css("span[class*='compact-table:hidden']")
    assert mobile_spans.any?, "Expected a mobile-only subtitle span in the compact trade row"
    mobile_spans.each do |span|
      assert_no_match(/•/, span.text, "Orphan bullet in mobile trade subtitle")
    end
  end

  test "compact trade row supports whole-row click" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))

    patch trade_url(@entry), params: {
      view_ctx: "global",
      is_filtered: "0",
      entry: {
        currency: "USD",
        entryable_attributes: {
          id: @entry.entryable_id,
          qty: 50,
          price: 25
        }
      }
    }, as: :turbo_stream

    assert_response :success
    doc = Nokogiri::HTML.fragment(turbo_stream_row_html(@entry))
    row = doc.at_css("div[data-controller='clickable-row']")
    assert row.present?, "Expected the compact trade row to carry the clickable-row controller"
    assert row.at_css("a[data-clickable-row-target='link']").present?, "Expected the trade name link to be the clickable-row target"
  end

  test "choosing None on the quick edit badge clears the activity label" do
    @entry.trade.update!(investment_activity_label: "Buy")

    # Mimic the quick edit badge: None sends an empty string
    patch trade_url(@entry),
      params: {
        entry: {
          entryable_attributes: {
            id: @entry.entryable_id,
            investment_activity_label: ""
          }
        }
      }.to_json,
      headers: {
        "Content-Type" => "application/json",
        "Accept" => "text/vnd.turbo-stream.html"
      }

    assert_response :success
    assert_nil @entry.trade.reload.investment_activity_label
    assert @entry.trade.locked?(:investment_activity_label)
    assert @entry.reload.user_modified?
  end

  test "the drawer offers the lot choice only on a fifo sale" do
    account, buy, sale = lot_choice_account
    lot_select = "select[name='entry[entryable_attributes][lot_source_entry_id]']"

    get trade_url(sale)
    assert_select lot_select, count: 0

    account.update!(cost_basis_method: "fifo")
    get trade_url(sale)
    assert_select "#{lot_select} option[value='#{buy.id}']", count: 1

    get trade_url(buy)
    assert_select lot_select, count: 0
  end

  test "naming a lot on a sale saves it and restates the account" do
    account, buy, sale = lot_choice_account(method: "fifo")

    patch trade_url(sale), params: { entry: { entryable_attributes: { id: sale.entryable_id, lot_source_entry_id: buy.id } } }

    assert_redirected_to account_url(account)
    assert_enqueued_with job: SyncJob
    assert_equal buy.id, sale.trade.reload.lot_source_entry_id
  end

  test "naming another account's lot on a sale is refused" do
    _account, _buy, sale = lot_choice_account(method: "fifo")
    other = families(:empty).accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Investment.new, cost_basis_method: "fifo")
    theirs = create_trade(sale.trade.security, account: other, qty: 5, price: 10, date: 3.days.ago.to_date)

    patch trade_url(sale), params: { entry: { entryable_attributes: { id: sale.entryable_id, lot_source_entry_id: theirs.id } } }

    assert_response :unprocessable_entity
    assert_nil sale.trade.reload.lot_source_entry_id
  end

  # we-promise/sure#4226: a deposit with no "from" account books a standalone
  # inflow on the investment account, which must resolve its pledge.
  test "an unlinked deposit resolves the account's open transfer pledge" do
    investment = accounts(:investment)
    pledge = open_transfer_pledge(investment, amount: 250)

    post trades_url(account_id: investment.id), params: {
      model: { type: "deposit", date: Date.current, amount: 250, currency: "USD" }
    }

    entry = investment.entries.order(:created_at).last
    assert_equal entry.transaction.id, pledge.reload.matched_transaction_id
  end

  test "an unlinked withdrawal leaves the pledge open" do
    investment = accounts(:investment)
    pledge = open_transfer_pledge(investment, amount: 250)

    post trades_url(account_id: investment.id), params: {
      model: { type: "withdrawal", date: Date.current, amount: 250, currency: "USD" }
    }

    assert_equal "open", pledge.reload.status
  end

  private
    # Extracts the entry-row turbo-stream's inner HTML from an update response,
    # so compact-row rendering (e.g. the running-balance column) can be asserted.
    def turbo_stream_row_html(entry)
      doc = Nokogiri::HTML::Document.parse(response.body)
      stream = doc.css("turbo-stream[action='replace']").find { |s| s["target"] == dom_id(entry) }
      assert stream.present?, "Expected a turbo-stream replacing the entry row"
      stream.to_html
    end

    def lot_choice_account(method: "average")
      account = accounts(:investment)
      account.update!(cost_basis_method: method)
      security = Security.create!(ticker: "LOTN", name: "LOTN")
      buy = create_trade(security, account: account, qty: 40, price: 20, date: 3.days.ago.to_date)
      sale = create_trade(security, account: account, qty: -10, price: 25, date: 1.day.ago.to_date)
      [ account, buy, sale ]
    end

    # family_member gets the investment account with full control; fixtures
    # already share depository with full control and credit_card read-only,
    # and leave connected private to family_admin.
    def sign_in_as_member_with_writable_investment
      @investment = accounts(:investment)
      @investment.account_shares.create!(user: users(:family_member), permission: "full_control")
      sign_in users(:family_member)
    end
end
