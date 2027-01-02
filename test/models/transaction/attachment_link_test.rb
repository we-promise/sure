require "test_helper"

class Transaction::AttachmentLinkTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @entry = create_transaction(account: accounts(:depository), name: "Hardware store", amount: 150)
    @transaction = @entry.transaction
  end

  test "keeps the address as given and an optional title" do
    link = @transaction.attach_link(url: " https://docs.example.com/documents/42/details?x=1#page=2 ", title: "  ")

    assert_equal "https://docs.example.com/documents/42/details?x=1#page=2", link.url
    assert_nil link.title
    assert_equal link.url, link.label
    assert_equal "docs.example.com", link.host
  end

  test "accepts plain http and addresses inside the network" do
    assert @transaction.attach_link(url: "http://192.168.1.10:8000/documents/42").persisted?
  end

  test "refuses anything that is not a full http or https address" do
    [ "", "receipt", "/documents/42", "https://", "javascript:alert(1)", "data:text/html,x", "mailto:foo",
      "file:///etc/passwd", "https://example.com/a b", "https://example.com/\njavascript:alert(1)",
      "https://example.com/\0a" ].each do |url|
      assert_raises(ActiveRecord::RecordInvalid, "accepted #{url.inspect}") { @transaction.attach_link(url: url) }
    end
    assert_empty @transaction.attachment_links.reload
  end

  test "refuses a title the database cannot store" do
    assert_raises(ActiveRecord::RecordInvalid) { @transaction.attach_link(url: "https://docs.example.com/1", title: "Re\0ceipt") }
  end

  # A merge locks the transactions first, so removing a link must not start with the link.
  test "removing a link locks the transaction before the link" do
    link = @transaction.attach_link(url: "https://docs.example.com/1")

    queries = capture_sql_queries { @transaction.remove_link(link.id) }

    lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/m) }
    delete = queries.index { |sql| sql.start_with?('DELETE FROM "transaction_attachment_links"') }
    assert_operator lock, :<, delete
    assert_empty @transaction.attachment_links.reload
  end

  test "attaching the same address again returns the first link" do
    first = @transaction.attach_link(url: "https://docs.example.com/1", title: "Receipt")

    assert_no_difference -> { @transaction.attachment_links.count } do
      assert_equal first, @transaction.attach_link(url: "https://docs.example.com/1", title: "Other")
    end
  end

  test "stops at the limit but still returns a link that is already there" do
    links = Array.new(Transaction::AttachmentLink::MAX_PER_TRANSACTION) { |i| @transaction.attach_link(url: "https://docs.example.com/#{i}") }

    assert_raises(Transaction::AttachmentLink::LimitReached) { @transaction.attach_link(url: "https://docs.example.com/more") }
    assert_equal links.first, @transaction.attach_link(url: links.first.url)
  end

  test "adding and removing a link touches the entry" do
    @entry.update_columns(updated_at: 1.day.ago)
    link = nil
    assert_changes(-> { @entry.reload.updated_at }) { link = @transaction.attach_link(url: "https://docs.example.com/1") }
    @entry.update_columns(updated_at: 1.day.ago)
    assert_changes(-> { @entry.reload.updated_at }) { link.destroy! }
  end

  test "goes with its transaction" do
    link = @transaction.attach_link(url: "https://docs.example.com/1")
    @entry.destroy!

    assert_not Transaction::AttachmentLink.exists?(link.id)
  end

  test "counts as context for the weekly cleanup" do
    detector = -> { WeeklyCleanup::Detectors::MissingContext.new(@entry.account.family).generate&.count.to_i }

    assert_difference(detector, -1) { @transaction.attach_link(url: "https://docs.example.com/1") }
  end

  test "counts as context for the lines of a split transaction" do
    entry = create_transaction(account: accounts(:depository), name: "Furniture", amount: 300)
    entry.split!([ { name: "Desk", amount: 150 }, { name: "Chair", amount: 150 } ])
    detector = -> { WeeklyCleanup::Detectors::MissingContext.new(entry.account.family).generate&.count.to_i }

    assert_difference(detector, -2) { entry.transaction.attach_link(url: "https://docs.example.com/1") }
  end
end
