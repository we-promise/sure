require "test_helper"

class RecurringOccurrencesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @family = @user.family
    @series = recurring_transactions(:netflix_subscription)
    @occurrence = @series.recurring_occurrences.create!(
      family: @family,
      original_due_on: Date.current + 5,
      due_on: Date.current + 5,
      currency: "USD"
    )
    ensure_tailwind_build
  end

  # Resolving a payment is the ACT surface, so it owns the drawer slot -- the
  # same one transactions, trades and transfers use. The bill opens in that
  # same slot, so View bill swaps one for the other instead of stacking two.
  test "show renders the occurrence dialog in a single drawer frame" do
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_equal 1, response.body.scan(/<turbo-frame[^>]*id="drawer"/).size
  end

  # A manual payment is typed into the same boxed money and date fields as
  # every other form, in the bill's own currency, which can't be changed here.
  test "the manual payment form uses the app's money and date fields" do
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_select "form[action=?]", recurring_occurrence_allocations_path(@occurrence) do
      assert_select ".form-field[data-controller~='money-field'] input[name=amount][value=?]", "15.99"
      assert_select "input.privacy-sensitive.privacy-sensitive-interactive[name=amount]"
      assert_select "select[name=currency][disabled] option[selected][value=?]", "USD"
      assert_select ".form-field input[type=date][name=paid_on]"
    end
  end

  # DS::Button renders type="button" unless told otherwise, so Record payment
  # did nothing when clicked; only Enter in a field submitted the form.
  test "record payment submits the manual payment form" do
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_select "form[action=?]", recurring_occurrence_allocations_path(@occurrence) do
      assert_select "button[type=submit]", text: /Record payment/
    end
  end

  # A whole-unit currency steps by 1. With a 0.01 minimum as the step base,
  # every whole amount was off-step and the browser refused to submit it.
  test "the manual payment steps from its minimum in the bill's currency" do
    @occurrence.update!(currency: "JPY")

    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    # The amount is a text field (it accepts expressions), so the minimum is
    # enforced by money_field_controller rather than a native min attribute.
    assert_select ".form-field[data-money-field-min-value='1.0'] input[name=amount][step='1.0']"
  end

  # Turbo caches the page as it was left, so a drawer still open when the user
  # navigated away would come back from Back as a stray dialog.
  # Visited directly, the dialog is the page, and Back has to restore it.
  test "the dialog is left out of Turbo's page cache in the drawer, not on a direct visit" do
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }
    assert_select "turbo-frame#drawer > dialog[data-turbo-temporary]", count: 1

    # Scoped to the frame: the layout's own confirm dialog is a <dialog> too.
    get recurring_occurrence_url(@occurrence)
    assert_select "turbo-frame#drawer > dialog", count: 1
    assert_select "turbo-frame#drawer > dialog[data-turbo-temporary]", count: 0
  end

  # Pause redirects back to the page it was pressed on. Fetched for the drawer
  # frame, that page has no drawer frame in it, so the drawer would read
  # "Content missing" instead of the list updating behind it.
  test "the dialog's pause submits to the whole page" do
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_select "form[action=?] button[data-turbo-frame=_top]", toggle_status_recurring_transaction_path(@series)
  end

  # Like every other link into the bill's drawer, a hover doesn't render the
  # bill ahead of a click that may never come.
  test "View bill swaps to the bill's drawer without a hover prefetch" do
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_select "a[href=?][data-turbo-frame=drawer][data-turbo-prefetch=false]", bill_path(@series, occurrence: @occurrence.id)
  end

  test "recurring occurrence feedback is localized in German" do
    @user.update!(locale: "de")

    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success

    translations = {
      "history_status.paid" => "Bezahlt",
      "history_status.skipped" => "Übersprungen",
      "history_status.missed" => "Verpasst",
      "history_status.scheduled" => "Offen",
      "show.paid_of" => "%{paid} von %{expected} bezahlt",
      "show.paid_headline" => "%{amount} bezahlt",
      "show.remaining" => "%{amount} ausstehend",
      "show.overpaid" => "mehr als erwartet",
      "show.skipped" => "Übersprungen",
      "show.missed" => "Als verpasst markiert",
      "show.payments" => "Zahlungen",
      "show.manual_payment" => "Manuelle Zahlung",
      "show.unlink" => "Verknüpfung aufheben",
      "show.review_heading" => "Zahlung prüfen",
      "show.find_heading" => "Zahlung finden",
      "show.add_heading" => "Weitere Zahlung hinzufügen",
      "show.other_matches" => "Weitere mögliche Treffer",
      "show.no_ranked_candidates" => "Derzeit sieht hier keine Transaktion nach einer Zahlung für diese Rechnung aus.",
      "show.search_all" => "Alle Transaktionen durchsuchen",
      "show.search_placeholder" => "Transaktionen suchen",
      "show.no_candidates" => "Keine passenden Transaktionen in zeitlicher Nähe gefunden.",
      "show.no_search_results" => "Keine Treffer für „%{query}“.",
      "show.link_payment" => "Zahlung verknüpfen",
      "show.not_this_one" => "Nicht diese Transaktion",
      "show.cant_find" => "Transaktion nicht gefunden?",
      "show.manual_explainer" => "Erfasse eine tatsächlich erfolgte Zahlung, wenn hier keine passende Transaktion dabei ist.",
      "show.manual_amount_label" => "Betrag",
      "show.manual_date_label" => "Datum",
      "show.record_payment" => "Zahlung erfassen",
      "show.mark_paid" => "Als bezahlt markieren",
      "show.mark_paid_hint" => "Markiert den Restbetrag als bezahlt, ohne eine Transaktion zu erfassen.",
      "show.skip" => "Überspringen",
      "show.snooze_week" => "Um eine Woche verschieben",
      "show.reopen" => "Wieder öffnen",
      "show.view_bill" => "Rechnung anzeigen",
      "mark_paid.success" => "Rechnung als bezahlt markiert",
      "skip.success" => "Rechnung übersprungen",
      "reopen.success" => "Rechnung wieder geöffnet",
      "snooze.success" => "Bis %{date} verschoben",
      "snooze.invalid_date" => "Das Datum konnte nicht erkannt werden",
      "override_amount.success" => "Erwarteter Betrag aktualisiert"
    }

    translations.each do |key, text|
      assert_equal text, I18n.t("recurring_occurrences.#{key}", locale: :de, fallback: false)
    end

    due_label_translations = {
      "overdue.one" => "Seit 1 Tag überfällig · fällig am %{date}",
      "overdue.other" => "Seit %{count} Tagen überfällig · fällig am %{date}",
      "today" => "Heute fällig",
      "settled" => "War am %{date} fällig",
      "due_since" => "Fällig am %{date}",
      "snoozed" => "Verschoben bis %{date}",
      "upcoming.one" => "Morgen fällig · %{date}",
      "upcoming.other" => "In %{count} Tagen fällig · %{date}"
    }

    due_label_translations.each do |key, text|
      assert_equal text, I18n.t("bills.due_label.#{key}", locale: :de, fallback: false)
    end

    days_until_due = (@occurrence.effective_due_on - Date.current).to_i
    date_format = @occurrence.effective_due_on.year == Date.current.year ? :short : :short_with_year
    localized_due_date = I18n.l(@occurrence.effective_due_on, locale: :de, format: date_format).strip
    german_due_label = I18n.t("bills.due_label.upcoming", count: days_until_due,
      date: localized_due_date, locale: :de, fallback: false)
    english_due_label = I18n.t("bills.due_label.upcoming", count: days_until_due,
      date: localized_due_date, locale: :en)

    assert_select "h2 + p", text: german_due_label
    assert_select "h2 + p", text: english_due_label, count: 0

    assert_select "p", text: /ausstehend/
    assert_select "p", text: translations.fetch("show.find_heading")
    assert_select "summary", text: translations.fetch("show.search_all")
    assert_select "input[placeholder=?]", translations.fetch("show.search_placeholder")
    assert_select "summary", text: translations.fetch("show.cant_find")
    assert_select "a", text: translations.fetch("show.mark_paid")
    assert_select "p", text: translations.fetch("show.mark_paid_hint")
    assert_select "a", text: translations.fetch("show.view_bill")
  end

  # The dialog used to list the fifteen most RECENT transactions in the window.
  # On a real bill that hid every plausible match behind unrelated larger
  # charges, so the exact payment was invisible.
  test "the transaction list leads with the closest amount, not the most recent" do
    # Older than every distractor, so date order pushes it past the fifteen-row
    # cut. Everything sits in the past, because the window is clipped at today.
    exact = accounts(:depository).entries.create!(
      date: @occurrence.due_on - 35, amount: 15.99, currency: "USD",
      name: "Netflix charge", entryable: Transaction.new
    )
    20.times do |i|
      accounts(:depository).entries.create!(
        date: @occurrence.due_on - 6 - i, amount: 500 + i, currency: "USD",
        name: "Unrelated big charge #{i}", entryable: Transaction.new
      )
    end

    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_match exact.name, response.body,
      "the transaction matching the bill amount must survive the fifteen-row cut"
  end

  test "the picker ranks a payment carrying the bill's reference whatever its name or date" do
    series = @family.recurring_transactions.create!(
      name: "Strom", account: accounts(:depository), amount: 80, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current, status: "active",
      manual: true, dedup_scope: "ref-picker", matcher_hints: { "bank_reference" => "VN 4711" }
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    far = accounts(:depository).entries.create!(
      date: Date.current - 70, amount: 131.4, currency: "USD", name: "Example Energy", notes: "VN 4711 Abschlag", entryable: Transaction.new
    )

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_includes @controller.view_assigns["ranked_candidates"].map { |entry, _| entry.id }, far.id
  end

  test "the picker ranks a payment of the merchant a bill is named after, with one merchant lookup" do
    series = @family.recurring_transactions.create!(
      name: merchants(:netflix).name, account: accounts(:depository), amount: 15.99, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current, status: "active",
      manual: true, dedup_scope: "merchant-name-picker"
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    by_merchant = accounts(:depository).entries.create!(
      date: Date.current, amount: 15.99, currency: "USD", name: "CARD 123 NFLX", entryable: Transaction.new(merchant: merchants(:netflix))
    )
    by_name = accounts(:depository).entries.create!(
      date: Date.current - 1, amount: 15.99, currency: "USD", name: "Netflix", entryable: Transaction.new(merchant: merchants(:amazon))
    )
    unbranded = accounts(:depository).entries.create!(
      date: Date.current - 2, amount: 15.99, currency: "USD", name: "Netflix", entryable: Transaction.new
    )

    merchant_queries = []
    counter = ->(*, payload) { merchant_queries << payload[:sql] if payload[:sql].match?(/\ASELECT "merchants"/) }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }
    end

    ranked = @controller.view_assigns["ranked_candidates"].map { |entry, _| entry.id }
    assert_includes ranked, by_merchant.id
    assert_includes ranked, by_name.id
    assert_includes ranked, unbranded.id
    assert_equal 1, merchant_queries.size
  end

  test "the picker compares merchant names the way the matcher does" do
    series = @family.recurring_transactions.create!(
      name: "Acme Energy", account: accounts(:depository), amount: 80, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current, status: "active",
      manual: true, dedup_scope: "merchant-name-normalised"
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    spaced = accounts(:depository).entries.create!(
      date: Date.current, amount: 80, currency: "USD", name: "CARD 9 ACME",
      entryable: Transaction.new(merchant: @family.merchants.create!(name: "ACME  Energy"))
    )

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_includes @controller.view_assigns["ranked_candidates"].map { |entry, _| entry.id }, spaced.id
  end

  test "searching the fallback list finds a payment by its note" do
    series = @family.recurring_transactions.create!(
      name: "Strom", account: accounts(:depository), amount: 80, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current, status: "active",
      manual: true, dedup_scope: "ref-search"
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 55, currency: "USD", name: "Example Energy", notes: "contract 998877", entryable: Transaction.new
    )

    get recurring_occurrence_url(occurrence, q: "998877"), headers: { "Turbo-Frame" => "drawer" }

    assert_includes @controller.view_assigns["other_entries"].map(&:id), entry.id
  end

  test "the picker's reference candidates are the ones nearest the occurrence when there are more than it scans" do
    series = @family.recurring_transactions.create!(
      name: "Strom", account: accounts(:depository), amount: 80, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current, status: "active",
      manual: true, dedup_scope: "ref-limit", matcher_hints: { "bank_reference" => "VN 4711" }
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    with_scan_limit(2) do
      accounts(:depository).entries.create!(date: occurrence.due_on - 300, amount: 80, currency: "USD", name: "old a", notes: "VN 4711", entryable: Transaction.new)
      accounts(:depository).entries.create!(date: occurrence.due_on - 280, amount: 80, currency: "USD", name: "old b", notes: "VN 4711", entryable: Transaction.new)
      near = accounts(:depository).entries.create!(date: [ occurrence.due_on, Date.current ].min, amount: 80, currency: "USD", name: "near", notes: "VN 4711", entryable: Transaction.new)

      get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }

      assert_includes @controller.view_assigns["ranked_candidates"].map { |entry, _| entry.id }, near.id
    end
  end

  test "the ranked list shows a reference payment ahead of better-scoring ordinary matches" do
    series = @family.recurring_transactions.create!(
      name: "Strom", account: accounts(:depository), amount: 80, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current, status: "active",
      manual: true, dedup_scope: "ref-rank", matcher_hints: { "bank_reference" => "VN 4711" }
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    8.times do
      accounts(:depository).entries.create!(date: [ occurrence.due_on, Date.current ].min, amount: 80, currency: "USD", name: "Strom", entryable: Transaction.new)
    end
    ref = accounts(:depository).entries.create!(date: Date.current - 60, amount: 131.4, currency: "USD", name: "Example Energy", notes: "VN 4711", entryable: Transaction.new)

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_equal ref.id, @controller.view_assigns["ranked_candidates"].first.first.id
  end

  # The mission's own example. The picker ranked by amount distance and nothing
  # else, so a $6.44 Twitch charge scored exactly as well as the $6.44 7-Eleven
  # charge for a 7-Eleven bill. It now asks the matcher, whose identity filter
  # rules the others out entirely rather than merely ranking them lower.
  test "the suggested payment is the one the matcher would have picked" do
    seven_eleven = merchants(:netflix)
    series = @family.recurring_transactions.create!(
      name: "7-Eleven Gold Pass", merchant: seven_eleven, account: accounts(:depository),
      amount: 6.44, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current,
      next_expected_date: Date.current, status: "active", manual: true,
      dedup_scope: "gold-pass"
    )
    occurrence = series.recurring_occurrences.order(:due_on).first

    match = accounts(:depository).entries.create!(
      date: occurrence.due_on, amount: 6.44, currency: "USD",
      name: "7-ELEVEN GOLD PASS TM", entryable: Transaction.new(merchant: seven_eleven)
    )
    decoys = [ "Twitch", "Grok", "Steam" ].map do |name|
      accounts(:depository).entries.create!(
        date: occurrence.due_on, amount: 6.44, currency: "USD",
        name: "#{name} subscription", entryable: Transaction.new
      )
    end

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }
    assert_response :success

    ranked = @controller.view_assigns["ranked_candidates"]
    assert_equal [ match.id ], ranked.map { |entry, _| entry.id },
      "only the 7-Eleven charge belongs to a 7-Eleven bill"

    fallback = @controller.view_assigns["other_entries"].map(&:id)
    decoys.each { |decoy| assert_includes fallback, decoy.id, "unrelated charges stay browsable, just not suggested" }

    # And the reasons are the matcher's own, not a percentage.
    assert_match I18n.t("bills.match.same_merchant"), response.body
    assert_match I18n.t("bills.match.exact_amount"), response.body
  end

  # Corrections are permanently sticky in the matcher. The picker never checked
  # the rejection table, so a transaction the user had already dismissed could
  # come straight back to the top of the list.
  test "a rejected pairing never returns as a suggestion" do
    series = @family.recurring_transactions.create!(
      name: "CITY WATER", account: accounts(:depository), amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    entry = accounts(:depository).entries.create!(
      date: occurrence.due_on, amount: 80, currency: "USD",
      name: "CITY WATER", entryable: Transaction.new
    )

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }
    assert_equal [ entry.id ], @controller.view_assigns["ranked_candidates"].map { |candidate, _| candidate.id }

    RecurringMatchRejection.create!(recurring_transaction: series, entry: entry)

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }
    assert_empty @controller.view_assigns["ranked_candidates"]
  end

  # The picker ranks with the matcher, so it must offer what the matcher would
  # link: a split charge's parent is excluded by the split, not by the user.
  test "a split charge is still offered, an excluded one is not" do
    series = @family.recurring_transactions.create!(
      name: "MORTGAGE", account: accounts(:depository), amount: 1000, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    occurrence = series.recurring_occurrences.order(:due_on).first
    split, excluded = 2.times.map do
      accounts(:depository).entries.create!(
        date: occurrence.due_on, amount: 1000, currency: "USD",
        name: "MORTGAGE", entryable: Transaction.new
      )
    end
    split.split!([ { name: "Interest", amount: 400 }, { name: "Principal", amount: 600 } ])
    excluded.update!(excluded: true)

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_equal [ split.id ], @controller.view_assigns["ranked_candidates"].map { |candidate, _| candidate.id }
  end

  # One transaction can legitimately pay more than one bill, which is why the
  # Allocator guards capacity at write time rather than at read time. Excluding
  # every entry that already has a confirmed allocation would have quietly
  # deleted split payments from the picker.
  test "an entry already allocated to another bill is still offered here" do
    first, second = [ "a", "b" ].map do |scope|
      @family.recurring_transactions.create!(
        name: "WATSON PROPERTY", account: accounts(:depository), amount: 500, currency: "USD",
        expected_day_of_month: Date.current.day, anchor_date: Date.current,
        last_occurrence_date: Date.current, next_expected_date: Date.current,
        status: "active", manual: true, dedup_scope: scope
      ).recurring_occurrences.order(:due_on).first
    end

    entry = accounts(:depository).entries.create!(
      date: first.due_on, amount: 500, currency: "USD",
      name: "WATSON PROPERTY", entryable: Transaction.new
    )
    RecurringTransaction::Allocator.new(first).allocate!(entry: entry, amount: 200)

    get recurring_occurrence_url(second), headers: { "Turbo-Frame" => "drawer" }

    assert_includes @controller.view_assigns["ranked_candidates"].map { |candidate, _| candidate.id }, entry.id,
      "the rest of that charge can still pay another bill; over-allocation is refused when it is written"
  end

  test "a transaction another bill partly uses shows what is left of it" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 25, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )
    earlier = @series.recurring_occurrences.create!(
      family: @family, original_due_on: Date.current - 25, due_on: Date.current - 25, currency: "USD"
    )
    RecurringTransaction::Allocator.new(earlier).allocate!(entry: entry, amount: 10)

    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_select "span", text: I18n.t("recurring_occurrences.show.amount_left", amount: "$15.00")
    assert_select "form[action=?] button:not([disabled])", recurring_occurrence_allocations_path(@occurrence, entry_id: entry.id)
  end

  test "a transaction other bills use in full is shown but cannot be linked" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 10, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )
    earlier = @series.recurring_occurrences.create!(
      family: @family, original_due_on: Date.current - 25, due_on: Date.current - 25, currency: "USD"
    )
    RecurringTransaction::Allocator.new(earlier).allocate!(entry: entry, amount: 10)

    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_select "form[action=?] button[disabled]", recurring_occurrence_allocations_path(@occurrence, entry_id: entry.id)
    assert_select "span", text: I18n.t("recurring_occurrences.show.used_up")
  end

  test "searching looks past the date window" do
    old = accounts(:depository).entries.create!(
      date: @occurrence.due_on - 300, amount: 15.99, currency: "USD",
      name: "Ancient Netflix charge", entryable: Transaction.new
    )

    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }
    assert_no_match old.name, response.body, "outside the window it is not offered by default"

    get recurring_occurrence_url(@occurrence, q: "Ancient"), headers: { "Turbo-Frame" => "drawer" }
    assert_match old.name, response.body, "a search must be able to reach it"
  end

  test "mark_paid settles the occurrence" do
    post mark_paid_recurring_occurrence_url(@occurrence)

    assert_redirected_to bills_url
    @occurrence.reload
    assert @occurrence.paid?
    assert_equal "user", @occurrence.closed_source
    assert_equal @occurrence.expected_amount, @occurrence.allocations.sum(:allocated_amount)
  end

  test "mark_paid records a past cycle on the day it was marked" do
    past = @series.recurring_occurrences.create!(
      family: @family, original_due_on: 2.months.ago.to_date, due_on: 2.months.ago.to_date,
      currency: "USD", historical: true
    )

    post mark_paid_recurring_occurrence_url(past)

    assert_equal Date.current, past.reload.allocations.sole.paid_on
  end

  test "the manual payment form defaults to today" do
    past = @series.recurring_occurrences.create!(
      family: @family, original_due_on: 2.months.ago.to_date, due_on: 2.months.ago.to_date,
      currency: "USD", historical: true
    )

    get recurring_occurrence_url(past), headers: { "Turbo-Frame" => "drawer" }

    assert_select "input[name=paid_on][value=?]", Date.current.iso8601
  end

  test "skip and reopen round trip" do
    post skip_recurring_occurrence_url(@occurrence)
    assert @occurrence.reload.skipped?

    post reopen_recurring_occurrence_url(@occurrence)
    assert @occurrence.reload.scheduled?
  end

  test "snooze postpones the effective due date" do
    patch snooze_recurring_occurrence_url(@occurrence, until: (Date.current + 12).iso8601)

    assert_equal Date.current + 12, @occurrence.reload.snoozed_until
  end

  # until[]=... makes params.require(:until) an Array, which Date.parse
  # rejects with TypeError rather than ArgumentError. Same user mistake, same
  # invalid-date redirect; never a 500.
  test "a non-scalar until parameter is an invalid date, not a 500" do
    patch snooze_recurring_occurrence_url(@occurrence), params: { until: [ (Date.current + 12).iso8601 ] }

    assert_response :redirect
    assert_nil @occurrence.reload.snoozed_until
  end

  test "override amount sets and clears the per-occurrence expectation" do
    patch override_amount_recurring_occurrence_url(@occurrence, amount: "42.50")
    assert_equal 42.50, @occurrence.reload.expected_amount

    patch override_amount_recurring_occurrence_url(@occurrence, amount: "")
    assert_nil @occurrence.reload.expected_amount
  end

  test "another family's occurrence is unreachable" do
    other_family = families(:empty)
    other_series = other_family.recurring_transactions.create!(
      name: "Foreign bill", amount: 10, currency: "USD", expected_day_of_month: 1,
      last_occurrence_date: Date.current, next_expected_date: 1.month.from_now.to_date,
      status: "active", manual: true
    )
    foreign = other_series.recurring_occurrences.order(:due_on).first ||
              other_series.recurring_occurrences.create!(
                family: other_family, original_due_on: Date.current,
                due_on: Date.current, currency: "USD"
              )

    get recurring_occurrence_url(foreign)
    assert_response :not_found
  end

  test "allocating an entry applies its amount toward the occurrence" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 10, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )

    post recurring_occurrence_allocations_url(@occurrence, entry_id: entry.id)

    allocation = @occurrence.allocations.sole
    assert_equal entry.id, allocation.entry_id
    assert_equal 10, allocation.allocated_amount
    assert @occurrence.reload.partially_paid?
  end

  test "a custom amount records an entry-less payment" do
    post recurring_occurrence_allocations_url(@occurrence), params: { amount: "5.00" }

    allocation = @occurrence.allocations.sole
    assert_nil allocation.entry_id
    assert allocation.from_user_created?
    assert_equal 5, allocation.allocated_amount
  end

  test "over-allocating an entry is refused with an explanation" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 10, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )

    post recurring_occurrence_allocations_url(@occurrence, entry_id: entry.id), params: { amount: "25" }

    assert_equal 0, @occurrence.allocations.count
    assert_equal I18n.t("recurring_allocations.over_allocation"), flash[:alert]
  end

  # The picker keeps offering entries other cycles have used up (one charge
  # can pay two bills), so linking one must say why it is refused.
  test "linking a transaction another cycle already used up says so" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 10, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )
    earlier = @series.recurring_occurrences.create!(
      family: @family, original_due_on: Date.current - 25, due_on: Date.current - 25, currency: "USD"
    )
    RecurringTransaction::Allocator.new(earlier).allocate!(entry: entry, amount: 10)

    post recurring_occurrence_allocations_url(@occurrence, entry_id: entry.id)

    assert_equal 0, @occurrence.allocations.count
    assert_equal I18n.t("recurring_allocations.entry_exhausted"), flash[:alert]
  end

  # A double submit, or a tab left open after the first link went through.
  test "linking again a transaction this cycle already used up says it is on this bill" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 10, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )
    post recurring_occurrence_allocations_url(@occurrence, entry_id: entry.id)
    assert_equal 1, @occurrence.allocations.count

    post recurring_occurrence_allocations_url(@occurrence, entry_id: entry.id)

    assert_equal 1, @occurrence.allocations.count
    assert_equal I18n.t("recurring_allocations.already_allocated"), flash[:alert]
  end

  # Sharing is per account. A member with no share on the brokerage must not be
  # able to settle a bill with a transaction from it, which would both spend an
  # obligation against money they cannot see and echo the charge back to them.
  test "a member cannot pay a bill with a transaction from an account they were never given" do
    hidden = accounts(:investment).entries.create!(
      date: Date.current, amount: 15.99, currency: "USD", name: "PRIVATE BROKERAGE FEE",
      entryable: Transaction.new
    )
    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member

    post recurring_occurrence_allocations_url(@occurrence, entry_id: hidden.id), params: { amount: "15.99" }

    assert_response :not_found
    assert_equal 0, @occurrence.reload.allocations.count
  end

  test "confirming and rejecting suggestions from the queue" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 15.99, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )
    suggestion = RecurringTransaction::Allocator.new(@occurrence).allocate_matched!(
      entry: entry, state: "suggested", confidence: 0.7, signals: { name: 0.35 }
    )

    post confirm_recurring_allocation_url(suggestion)
    assert suggestion.reload.allocation_confirmed?
    assert @occurrence.reload.paid?

    # Removed without a rejection (Unlink would record one), so the rejection
    # asserted below comes from rejecting the suggestion.
    RecurringTransaction::Allocator.new(@occurrence).unallocate!(suggestion.reload)
    other = RecurringTransaction::Allocator.new(@occurrence.reload).allocate_matched!(
      entry: entry, state: "suggested", confidence: 0.7, signals: { name: 0.35 }
    )
    post reject_recurring_allocation_url(other)

    assert_not RecurringAllocation.exists?(other.id)
    assert RecurringMatchRejection.exists?(recurring_transaction: @series, entry: entry)
  end

  test "a linked payment on an account the viewer cannot reach is shown as manual" do
    paid_on = Date.current - 47.days
    hidden_entry = accounts(:investment).entries.create!(
      date: paid_on, amount: 61, currency: "USD", name: "Brokerage secret fee",
      entryable: Transaction.new
    )
    @occurrence.allocations.create!(
      entry: hidden_entry, allocated_amount: 61, paid_on: paid_on,
      currency: "USD", source: "user_confirmed", state: "confirmed"
    )
    @occurrence.close!("paid", source: "user")

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_no_match "Brokerage secret fee", response.body
    assert_no_match "$61.00", response.body, "a hidden payment's allocation amount must not show through"
    assert_no_match I18n.l(paid_on, format: :short_with_year), response.body
    assert_match I18n.t("recurring_occurrences.show.manual_payment"), response.body
    assert_match I18n.t("recurring_occurrences.show.settled"), response.body
    assert_no_match I18n.t("recurring_occurrences.show.paid_of", paid: "$0.00", expected: "$15.99"), response.body
    assert_no_match "$15.99", response.body, "hidden-payment remainders must not leak expected totals"
    assert_select "input[name=amount][value='15.99']", count: 0
  end

  test "a pending suggestion on an account the viewer cannot reach hides its amount and date" do
    due_on = @occurrence.due_on
    paid_on = Date.current - 47.days
    hidden_entry = accounts(:investment).entries.create!(
      date: paid_on, amount: 61, currency: "USD", name: "Brokerage secret fee",
      entryable: Transaction.new
    )
    @occurrence.allocations.create!(
      entry: hidden_entry, allocated_amount: 61, paid_on: paid_on,
      currency: "USD", source: "auto_matched", state: "suggested",
      match_confidence: 0.7, match_signals: { name: 0.35, reference: "SECRET-REF-991" }
    )

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member
    get recurring_occurrence_url(@occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_no_match "Brokerage secret fee", response.body
    assert_no_match "$61.00", response.body, "a hidden suggestion's amount must not show through"
    assert_no_match I18n.l(paid_on, format: :short_with_year), response.body
    assert_no_match "SECRET-REF-991", response.body
    assert_match I18n.t("recurring_occurrences.show.manual_payment"), response.body
    assert_equal due_on, @occurrence.reload.due_on
  end

  test "unlinking a payment reopens an auto-closed occurrence" do
    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 15.99, currency: "USD", name: "Netflix charge",
      entryable: Transaction.new(merchant: merchants(:netflix))
    )
    post recurring_occurrence_allocations_url(@occurrence, entry_id: entry.id)
    assert @occurrence.reload.paid?

    delete recurring_allocation_url(@occurrence.allocations.sole)

    assert @occurrence.reload.scheduled?
    assert_equal 0, @occurrence.allocations.count
  end

  test "the drawer redirects when the family has turned recurring transactions off" do
    @family.update!(recurring_transactions_disabled: true)

    get recurring_occurrence_url(@occurrence)

    assert_redirected_to root_path
  end

  # Sharing is per account. An accountless bill is visible family-wide, but
  # its candidate list must still show only entries from accounts the viewer
  # can reach, or the drawer leaks names and amounts from unshared accounts.
  test "an accountless bill's candidates exclude entries from unshared accounts" do
    accountless = @family.recurring_transactions.create!(
      name: "Water Utility", amount: 60, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    occurrence = accountless.recurring_occurrences.order(:due_on).first

    hidden = accounts(:investment).entries.create!(
      date: occurrence.due_on, amount: 60, currency: "USD",
      name: "Broker service fee", entryable: Transaction.new
    )
    visible = accounts(:depository).entries.create!(
      date: occurrence.due_on, amount: 60, currency: "USD",
      name: "Shared checking charge", entryable: Transaction.new
    )

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member
    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_no_match hidden.name, response.body,
      "an entry on an account never shared with the viewer must not render"
    assert_match visible.name, response.body,
      "positive control: the same-shaped entry on a shared account must render"
  end

  # A transfer into investment is hidden from family_member, who sees only
  # depository. What it took from a depository charge must not show through.
  test "usage by a bill the viewer cannot see does not badge the transaction" do
    visible = @family.recurring_transactions.create!(
      name: "Gym", account: accounts(:depository), amount: 30, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true, dedup_scope: "visible"
    ).recurring_occurrences.order(:due_on).first
    hidden = @family.recurring_transactions.create!(
      name: "To brokerage", account: accounts(:depository), destination_account: accounts(:investment),
      amount: 20, currency: "USD", expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true, dedup_scope: "hidden"
    ).recurring_occurrences.order(:due_on).first

    entry = accounts(:depository).entries.create!(
      date: Date.current, amount: 50, currency: "USD", name: "Gym and brokerage", entryable: Transaction.new
    )
    RecurringTransaction::Allocator.new(hidden).allocate!(entry: entry, amount: 20)
    left = I18n.t("recurring_occurrences.show.amount_left", amount: "$30.00")

    get recurring_occurrence_url(visible, q: entry.name), headers: { "Turbo-Frame" => "drawer" }
    assert_select "span", text: left

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member
    get recurring_occurrence_url(visible, q: entry.name), headers: { "Turbo-Frame" => "drawer" }

    assert_response :success
    assert_match entry.name, response.body
    assert_select "span", text: left, count: 0
  end

  # credit_card is shared read-only with family_member in the fixtures; a
  # read-only share can look at the bill but never move its payment state.
  test "a read-only account share cannot mutate an occurrence" do
    occurrence = credit_card_occurrence

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member

    post mark_paid_recurring_occurrence_url(occurrence)
    assert_response :not_found
    assert occurrence.reload.scheduled?, "a read-only share must not settle the bill"

    post skip_recurring_occurrence_url(occurrence)
    assert_response :not_found

    patch override_amount_recurring_occurrence_url(occurrence, amount: "1")
    assert_response :not_found
    assert_nil occurrence.reload.expected_amount

    get recurring_occurrence_url(occurrence), headers: { "Turbo-Frame" => "drawer" }
    assert_response :success, "reading the shared bill stays allowed"
  end

  test "the account owner still settles the same occurrence" do
    occurrence = credit_card_occurrence

    post mark_paid_recurring_occurrence_url(occurrence)

    assert occurrence.reload.paid?
  end

  private
    def credit_card_occurrence
      series = @family.recurring_transactions.create!(
        name: "Card Annual Fee", account: accounts(:credit_card), amount: 95,
        currency: "USD", expected_day_of_month: Date.current.day,
        anchor_date: Date.current, last_occurrence_date: Date.current,
        next_expected_date: Date.current, status: "active", manual: true
      )
      series.recurring_occurrences.order(:due_on).first
    end

    def with_scan_limit(limit)
      original = RecurringOccurrencesController::RANKED_SCAN_LIMIT
      RecurringOccurrencesController.send(:remove_const, :RANKED_SCAN_LIMIT)
      RecurringOccurrencesController.const_set(:RANKED_SCAN_LIMIT, limit)
      yield
    ensure
      RecurringOccurrencesController.send(:remove_const, :RANKED_SCAN_LIMIT)
      RecurringOccurrencesController.const_set(:RANKED_SCAN_LIMIT, original)
    end
end
