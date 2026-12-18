require "test_helper"

class InsightsHelperTest < ActionView::TestCase
  test "positive types render success regardless of priority" do
    insight = build_insight("net_worth_milestone", priority: "high", metadata: { "milestone" => 500_000 })

    assert_equal :positive, insight_sentiment(insight)
    assert_equal "success", insight_icon_color(insight)
  end

  test "savings rate improvement is positive even at high priority" do
    insight = build_insight(
      "savings_rate_change",
      priority: "high",
      metadata: { "current_rate" => 32.5, "previous_rate" => 20.1 }
    )

    assert_equal :positive, insight_sentiment(insight)
    assert_equal "success", insight_icon_color(insight)
  end

  test "savings rate drop warns without going red" do
    insight = build_insight(
      "savings_rate_change",
      priority: "high",
      metadata: { "current_rate" => -5.4, "previous_rate" => 45.2 }
    )

    assert_equal :warning, insight_sentiment(insight)
    assert_equal "warning", insight_icon_color(insight)
  end

  test "spending anomaly direction decides sentiment" do
    above = build_insight("spending_anomaly", metadata: { "direction" => "above" })
    below = build_insight("spending_anomaly", metadata: { "direction" => "below" })

    assert_equal :warning, insight_sentiment(above)
    assert_equal :positive, insight_sentiment(below)
  end

  test "only a projected-negative balance renders destructive" do
    negative = build_insight("cash_flow_warning", priority: "high", metadata: { "negative" => true })
    low = build_insight("cash_flow_warning", priority: "medium", metadata: { "negative" => false })

    assert_equal "destructive", insight_icon_color(negative)
    assert_equal "warning", insight_icon_color(low)
  end

  test "informational types stay neutral" do
    %w[subscription_audit idle_cash].each do |type|
      assert_equal :neutral, insight_sentiment(build_insight(type))
      assert_equal "default", insight_icon_color(build_insight(type))
    end
  end

  test "rows written before the metadata shape change degrade safely" do
    stale = build_insight("cash_flow_warning", priority: "high", metadata: { "projected_low_amount" => 320.0 })

    assert_equal :warning, insight_sentiment(stale)
  end

  test "meta line shows the type and a month-aligned period as the month name" do
    insight = build_insight(
      "savings_rate_change",
      period_start: Date.new(Date.current.year, 6, 1),
      period_end: Date.new(Date.current.year, 6, 30)
    )

    assert_equal "Savings rate · June", insight_meta_line(insight)
  end

  # The savings-rate window covers whole months. Read on the 1st, its range
  # ends yesterday and used to come out as "Last 91 days".
  test "meta line names a range of whole months by its first and last month" do
    travel_to Date.new(2026, 11, 1) do
      insight = build_insight(
        "savings_rate_change",
        period_start: Date.new(2026, 8, 1),
        period_end: Date.new(2026, 10, 31)
      )

      assert_equal "Savings rate · August to October", insight_meta_line(insight)
    end
  end

  test "meta line labels a forward-looking window as next N days" do
    travel_to Date.new(2026, 8, 1) do
      insight = build_insight(
        "cash_flow_warning",
        period_start: Date.current,
        period_end: Date.current + 30
      )

      assert_equal "Cash flow · Next 30 days", insight_meta_line(insight)
    end
  end

  test "meta line labels a backward-looking rolling window as last N days" do
    travel_to Date.new(2026, 8, 31) do
      insight = build_insight(
        "net_worth_milestone",
        period_start: Date.current - 30,
        period_end: Date.current
      )

      assert_equal "Net worth · Last 30 days", insight_meta_line(insight)
    end
  end

  test "meta line keeps monthly insight periods labeled as the month on boundaries" do
    travel_to Date.new(2026, 8, 1) do
      insight = build_insight(
        "budget_at_risk",
        period_start: Date.current.beginning_of_month,
        period_end: Date.current.end_of_month
      )

      assert_equal "Budget · August", insight_meta_line(insight)
    end
  end

  test "meta line falls back to the subject when there is no period" do
    insight = build_insight("idle_cash", facts: { "account" => "Emergency fund" })

    assert_equal "Idle cash · Emergency fund", insight_meta_line(insight)
  end

  test "key figure comes from facts and hides for rows without them" do
    with_facts = build_insight("idle_cash", facts: { "balance" => "$28,400.00", "idle_days" => 60 })
    without_facts = build_insight("idle_cash")

    assert_equal "$28,400.00", insight_key_figure(with_facts).first
    assert_nil insight_key_figure(without_facts)
  end

  # The two budget cards share `budget_spent_pct` in facts but not a subject:
  # at-risk is about how many categories are in trouble, on-track is about
  # overall consumption. Showing consumption on the at-risk card put a
  # reassuring figure next to a warning headline.
  test "budget at risk leads with the flagged count, not overall consumption" do
    insight = build_insight("budget_at_risk", facts: { "count" => 2, "budget_spent_pct" => 14 })

    figure, caption = insight_key_figure(insight)

    assert_equal "2", figure
    assert_equal "need attention", caption
  end

  # The generator compares two three-month windows, so the caption names that
  # basis rather than a single prior month.
  test "savings rate change is captioned against the previous three months" do
    insight = build_insight("savings_rate_change",
      facts: { "change_pp" => "4.2" },
      metadata: { "current_rate" => 18.0, "previous_rate" => 13.8 })

    figure, caption = insight_key_figure(insight)

    assert_equal "+4.2 pp", figure
    assert_equal "vs previous three months", caption
  end

  test "budget on track still leads with overall consumption" do
    insight = build_insight("budget_on_track", facts: { "budget_spent_pct" => 62 })

    figure, caption = insight_key_figure(insight)

    assert_equal "62%", figure
    assert_equal "of budget", caption
  end

  test "privacy text wraps amounts, percentages and counts in privacy-sensitive spans" do
    body = "Your grocery spending is at €288.59, which is 142% above your usual €119.01."

    rendered = insight_privacy_text(body)

    assert_predicate rendered, :html_safe?
    assert_equal <<~HTML.strip, rendered
      Your grocery spending is at <span class="privacy-sensitive">€288.59</span>, which is <span class="privacy-sensitive">142%</span> above your usual <span class="privacy-sensitive">€119.01</span>.
    HTML
  end

  test "privacy text handles locale formats with suffix currency and no-break-space grouping" do
    rendered = insight_privacy_text("Checking holds 1 234,56 € with no activity in the last 45 days.")

    assert_includes rendered, %(<span class="privacy-sensitive">1 234,56 €</span>)
    assert_includes rendered, %(<span class="privacy-sensitive">45</span> days)
  end

  test "privacy text leaves numberless prose untouched and escapes HTML" do
    assert_equal "Is Netflix still active?", insight_privacy_text("Is Netflix still active?")
    assert_equal "", insight_privacy_text(nil)

    rendered = insight_privacy_text("It's <b>big</b>: $1,200.50")

    assert_includes rendered, "It&#39;s &lt;b&gt;big&lt;/b&gt;:"
    assert_includes rendered, %(<span class="privacy-sensitive">$1,200.50</span>)
  end

  test "action link resolves the stored subject and disappears when it cannot" do
    account = families(:dylan_family).accounts.visible.first
    resolvable = build_insight("idle_cash", metadata: { "account_id" => account.id })
    dangling = build_insight("idle_cash", metadata: { "account_id" => SecureRandom.uuid })

    assert_equal account_path(account), insight_action(resolvable)[:href]
    assert_nil insight_action(dangling)
  end

  test "bank fees warn" do
    assert_equal "warning", insight_icon_color(build_insight("bank_fees"))
  end

  test "bank fees lead with the total and link to that account's fees in the window" do
    family = families(:dylan_family)
    account = accounts(:depository)
    family.categories.create!(name: "Fees", color: "#6b7280", lucide_icon: "receipt")
    insight = build_insight("bank_fees",
      metadata: { "account_id" => account.id },
      facts: { "amount" => "$36.00", "count" => 3 },
      period_start: Date.new(2026, 8, 18), period_end: Date.new(2026, 11, 16))

    assert_equal [ "$36.00", "3 charges" ], insight_key_figure(insight)
    assert_equal transactions_path(q: { account_ids: [ account.id ], categories: [ "Fees" ], status: [ "confirmed" ], types: [ "expense", "income" ], start_date: "2026-08-18", end_date: "2026-11-16" }),
      insight_action(insight)[:href]
  end

  test "an uncovered bill renders destructive" do
    assert_equal "destructive", insight_icon_color(build_insight("bill_not_covered", priority: "high"))
  end

  test "an uncovered bill leads with the shortfall and links to the paying account" do
    account = accounts(:depository)
    insight = build_insight("bill_not_covered",
      metadata: { "account_id" => account.id },
      facts: { "shortfall" => "$460.00", "due_on" => "Nov 23, 2026", "account" => "Checking Account" })

    assert_equal [ "$460.00", "short on Nov 23, 2026" ], insight_key_figure(insight)
    assert_equal account_path(account), insight_action(insight)[:href]
    assert_equal "Bills · Checking Account", insight_meta_line(insight)
  end

  test "maintained reserve metadata and action render in German" do
    family = families(:dylan_family)
    goal = family.goals.first
    insight = build_insight("maintained_goal_depleted", metadata: { "goal_id" => goal.id })

    I18n.with_locale(:de) do
      assert_equal "Rücklage", insight_meta_line(insight)
      assert_equal "Rücklage ansehen", insight_action(insight)[:text]
    end

    %w[types actions titles templates].each do |scope|
      assert I18n.exists?("insights.#{scope}.maintained_goal_depleted", :de, fallback: false)
    end
  end

  test "dig in prompt carries the insight's title, body, period and figures" do
    insight = build_insight("savings_rate_change",
      facts: { "current_rate" => "12.1", "previous_rate" => "45.2" },
      period_start: Date.new(2026, 9, 1), period_end: Date.new(2026, 9, 30))

    prompt = insight_dig_in_prompt(insight)

    assert_includes prompt, "Insight: t"
    assert_includes prompt, "What Sure found: b"
    assert_includes prompt, "#{l(Date.new(2026, 9, 1))} – #{l(Date.new(2026, 9, 30))}"
    assert_includes prompt, "- Current rate: 12.1"
    assert_includes prompt, "- Previous rate: 45.2"
  end

  test "dig in prompt uses the family's override and leaves unknown placeholders" do
    insight = build_insight("idle_cash", facts: { "balance" => "$5,000" })
    insight.family.update!(ai_prompt_insight_dig_in: "Look at %{title}: %{facts} %{titel}")

    assert_equal "Look at t: - Balance: $5,000 %{titel}", insight_dig_in_prompt(insight)
  end

  test "dig in is unavailable when the family's assistant is MCP-only" do
    use_ai_routes
    insight = build_insight("idle_cash")
    insight.family.update!(assistant_type: "mcp_only")

    assert_not insight_dig_in_available?(insight)
  end

  test "dig in is available through a configured external assistant without an LLM provider" do
    use_ai_routes(chat: %w[agent/openclaw/main])
    insight = build_insight("idle_cash")
    insight.family.update!(assistant_type: "external")

    assert insight_dig_in_available?(insight)
  end

  test "dig in is available when the external assistant serves only some of the family" do
    insight = build_insight("idle_cash")
    insight.family.update!(assistant_type: "external")
    agent = Ai::Config::Endpoint.new(name: :agent, protocol: :compatible, agent: true,
                                     agent_settings: { allowed_emails: [ insight.family.users.first.email ] })
    model = Ai::Config::Model.new(endpoint: agent, name: "openclaw/main")
    Ai::Config.override = Ai::Config.new(endpoints: [ agent ], models: [ model ], routes: { chat: [ Ai::Route.new(feature: :chat, model:) ] })

    assert insight_dig_in_available?(insight)
  end

  test "dig in is unavailable when the external assistant is not configured" do
    use_ai_routes(chat: %w[openai/gpt-4.1-mini])
    insight = build_insight("idle_cash")
    insight.family.update!(assistant_type: "external")

    assert_not insight_dig_in_available?(insight)
  end

  test "fixed commitments ratio warns, leads with the ratio and links to recurring transactions" do
    insight = build_insight("fixed_commitments_ratio", metadata: { "current_ratio" => 35.0, "previous_ratio" => 30.0 },
                                                       facts: { "current_ratio" => "35.0" })

    assert_equal :warning, insight_sentiment(insight)
    assert_equal [ "35.0%", "of income" ], insight_key_figure(insight)
    assert_equal recurring_transactions_path, insight_action(insight)[:href]
  end

  test "loan payment change reads its direction for sentiment and leads with the new payment" do
    up = build_insight("loan_payment_change",
                       metadata: { "account_id" => accounts(:loan).id, "previous_payment" => 1424.0, "new_payment" => 1616.0 },
                       facts: { "new_payment" => "$1,616.00", "effective_on" => "Dec 10", "account" => "Mortgage" })
    down = build_insight("loan_payment_change", metadata: { "previous_payment" => 1616.0, "new_payment" => 1424.0 })

    assert_equal :warning, insight_sentiment(up)
    assert_equal :positive, insight_sentiment(down)
    assert_equal [ "$1,616.00", "Dec 10" ], insight_key_figure(up)
    assert_equal account_path(accounts(:loan)), insight_action(up)[:href]
    assert_equal "Loan payment · Mortgage", insight_meta_line(up)
  end

  private
    def build_insight(insight_type, priority: "medium", metadata: {}, facts: {}, period_start: nil, period_end: nil)
      Insight.new(
        family: families(:dylan_family),
        insight_type: insight_type,
        priority: priority,
        status: "active",
        title: "t",
        body: "b",
        metadata: metadata,
        facts: facts,
        period_start: period_start,
        period_end: period_end,
        dedup_key: "#{insight_type}:test"
      )
    end
end
