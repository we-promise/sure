require "test_helper"

class DocumentFile::TextLayerTest < ActiveSupport::TestCase
  setup do
    @content = file_fixture("account_statements/trade_republic_it_2026_04.pdf").binread
  end

  test "returns the text of each page" do
    pages = DocumentFile::TextLayer.pages(@content)

    assert pages.any?
    assert_match(/Trade Republic/i, pages.join("\n"))
  end

  test "stops after max_pages" do
    PDF::Reader.any_instance.stubs(:pages).returns(%w[one two three].map { |text| stub(text: text) })

    assert_equal %w[one two], DocumentFile::TextLayer.pages(@content, max_pages: 2)
  end

  test "reads only the last page, when there are more than after pages" do
    first, second, third = mock("page 1"), mock("page 2"), mock("page 3")
    first.expects(:text).never
    second.expects(:text).never
    third.expects(:text).once.returns("three")
    PDF::Reader.any_instance.stubs(:pages).returns([ first, second, third ])

    assert_equal "three", DocumentFile::TextLayer.last_page(@content, after: 2)
  end

  test "returns no last page when the PDF has no more than after pages" do
    second = mock("page 2")
    second.expects(:text).never
    PDF::Reader.any_instance.stubs(:pages).returns([ stub, second ])

    assert_nil DocumentFile::TextLayer.last_page(@content, after: 2)
  end

  test "raises for content that is not a PDF" do
    assert_raises(PDF::Reader::MalformedPDFError) { DocumentFile::TextLayer.pages("not a pdf") }
  end
end
