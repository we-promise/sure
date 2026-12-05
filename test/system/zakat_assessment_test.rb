require "application_system_test_case"
require_relative "../support/zakat_test_data"

class ZakatAssessmentTest < ApplicationSystemTestCase
  include ZakatTestData

  setup do
    @user = users(:empty)
    @date = Date.current - 2
    enable_zakat_preview(@user)
    @account = create_zakat_cash(@user, closing_on: @date)
    sync_zakat_account(@account)
  end

  test "opens Zakat settings and saves a private quote for the selected date" do
    sign_in @user
    assert_link "Zakat", href: zakat_assessment_path
    visit zakat_assessment_path(date: @date)
    click_link "Assessment settings"

    fill_in "Price per gram", with: "10"
    fill_in "Quote currency code", with: "USD"
    find("input[name='zakat[silver_quote_on]']").set(@date.to_s)
    fill_in "Quote source", with: "Synthetic system test quote"
    click_button "Save dated confirmation"

    assert_current_path zakat_assessment_path(date: @date)
    assert_text "5,950.00"
    assert_text "Needs review"
  end

  test "the native sync toast refreshes the selected historical assessment" do
    save_zakat_period(@user, @account, @date)
    sign_in @user
    visit zakat_assessment_path(date: @date)
    assert_text "12,000.00"

    entry = @account.entries.create!(name: "Backdated spending", date: @date - 1, currency: "USD", amount: 2_000, entryable: Transaction.new)
    entry.sync_account_later
    @account.syncs.pending.ordered.first!.perform
    stream = Turbo::StreamsChannel.send(:stream_name_from, [ @user.family ])
    broadcast = ActionCable.server.pubsub.broadcasts(stream).map { |payload| JSON.parse(payload) }
      .reverse.find { |message| message.include?('target="sync-toast"') }
    assert broadcast, "expected a native family sync completion broadcast"

    # The test Cable adapter records the stream. Deliver its real message to Turbo.
    page.execute_script("Turbo.renderStreamMessage(arguments[0])", broadcast)
    assert_text "10,000.00"
    assert_current_path zakat_assessment_path(date: @date)
  end
end
