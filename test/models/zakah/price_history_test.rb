require "test_helper"

class Zakah::PriceHistoryTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @currency = @family.primary_currency_code
    @today = Date.new(2026, 12, 4)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
  end

  test "the range starts a year back, or at an earlier hawl start, minus the quote age" do
    assert_equal @today - 1.year - 5, history.from
    assert_equal Date.new(2024, 1, 1) - 5, history(hawl_start_on: Date.new(2024, 1, 1)).from
    assert_equal @today - 1.year - 5, history(hawl_start_on: @today - 30).from
  end

  test "codes are the metals and the accessible accounts' foreign currencies" do
    assert_equal %w[XAU XAG], history.codes

    accounts(:depository).update_columns(currency: "EUR")

    assert_equal %w[XAU XAG EUR], history.codes
  end

  test "no rates at all is missing, and the page queues one import" do
    subject = history

    assert subject.missing?
    assert_enqueued_with(job: Zakah::PriceHistoryImportJob,
                         args: [ @family, %w[XAU XAG], subject.from, @today, pending_key(subject) ]) do
      assert subject.import_if_missing
    end
    assert subject.importing?

    assert_no_enqueued_jobs { assert history.import_if_missing }
  end

  test "rates near both ends of the range for every pair are not missing" do
    subject = history
    %w[XAU XAG].each do |code|
      rate(code, subject.from + 5)
      rate(code, @today - 5)
    end

    assert_not subject.missing?
    assert_no_enqueued_jobs { assert_not subject.import_if_missing }
  end

  test "a pair that stops too early, or starts too late, is missing" do
    subject = history
    rate("XAU", subject.from)
    rate("XAU", @today)
    rate("XAG", subject.from)
    rate("XAG", @today - 6)

    assert subject.missing?

    rate("XAG", @today)
    assert_not subject.missing?

    ExchangeRate.where(from_currency: "XAU", date: subject.from).delete_all
    rate("XAU", subject.from + 6)
    assert subject.missing?
  end

  test "after an import that couldn't fill the range, the page waits before trying again" do
    subject = history
    subject.import_if_missing
    Rails.cache.delete(pending_key(subject)) # the job ended

    assert_no_enqueued_jobs { assert_not subject.import_if_missing }
    assert_not subject.importing?
  end

  private
    def history(hawl_start_on: nil) = Zakah::PriceHistory.new(@user, today: @today, hawl_start_on: hawl_start_on)

    def rate(code, date) = ExchangeRate.create!(from_currency: code, to_currency: @currency, date: date, rate: 2)

    def pending_key(subject)
      [ "zakah_price_history", :pending, @family.id, @currency, subject.from, @today ].join(":")
    end
end
