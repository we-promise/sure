require "test_helper"

class TransactionAttachmentLinksControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @transaction = entries(:transaction).entryable
    @url = "https://docs.example.com/documents/42"
  end

  test "adds a link and lists it in the drawer" do
    post transaction_attachment_links_path(@transaction), params: { url: @url, title: "Invoice 42" }
    assert_redirected_to transaction_path(@transaction.entry)
    assert_equal "Link added", flash[:notice]

    follow_redirect!
    assert_select "#transaction_attachments_#{@transaction.id}" do
      assert_select "p", text: "Invoice 42"
      assert_select "p", text: "docs.example.com"
      assert_select "a[href='#{@url}'][target=_blank][rel='noopener noreferrer'][aria-label='Open Invoice 42 (opens in new tab)']"
      assert_select "[aria-label='Remove Invoice 42']"
      assert_select "p", text: "No attachments yet", count: 0
    end
  end

  test "escapes the title" do
    @transaction.attach_link(url: @url, title: "<script>alert(1)</script>")

    get transaction_path(@transaction.entry)
    assert_not_includes response.body, "<script>alert(1)</script>"
  end

  test "adds and removes a link via turbo_stream" do
    post transaction_attachment_links_path(@transaction), params: { url: @url }, as: :turbo_stream
    assert_response :success
    assert_match(/turbo-stream action="replace" target="transaction_attachments_#{@transaction.id}"/, response.body)
    assert_match "Link added", response.body

    delete transaction_attachment_link_path(@transaction, @transaction.attachment_links.sole), as: :turbo_stream
    assert_response :success
    assert_match "Link removed", response.body
    assert_empty @transaction.attachment_links.reload
  end

  test "names the problem with a refused address" do
    post transaction_attachment_links_path(@transaction), params: { url: "javascript:alert(1)" }

    assert_equal "URL must be a full http or https address", flash[:alert]
    assert_empty @transaction.attachment_links
  end

  test "hides the form and refuses another link at the limit" do
    Transaction::AttachmentLink::MAX_PER_TRANSACTION.times { |i| @transaction.attach_link(url: "#{@url}/#{i}") }

    get transaction_path(@transaction.entry)
    assert_select "form[action='#{transaction_attachment_links_path(@transaction)}']", count: 0

    post transaction_attachment_links_path(@transaction), params: { url: @url }
    assert_equal "Cannot exceed 10 links per transaction", flash[:alert]
  end

  test "a read_write share can add but not remove, a read_only share can do neither" do
    link = @transaction.attach_link(url: @url)
    share = account_shares(:depository_shared_with_member)
    sign_in users(:family_member)

    share.update!(permission: "read_only")
    assert_no_difference "Transaction::AttachmentLink.count" do
      post transaction_attachment_links_path(@transaction), params: { url: "#{@url}/2" }
      assert_redirected_to transaction_path(@transaction.entry)
      delete transaction_attachment_link_path(@transaction, link)
    end

    share.update!(permission: "read_write")
    assert_difference "Transaction::AttachmentLink.count", 1 do
      post transaction_attachment_links_path(@transaction), params: { url: "#{@url}/2" }
      delete transaction_attachment_link_path(@transaction, link)
    end
  end

  test "does not find another family's transaction" do
    sign_in users(:empty)

    post transaction_attachment_links_path(@transaction), params: { url: @url }
    assert_response :not_found
    assert_empty @transaction.attachment_links
  end
end
