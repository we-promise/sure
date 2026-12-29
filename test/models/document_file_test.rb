require "test_helper"

class DocumentFileTest < ActiveSupport::TestCase
  test "a PDF with a text layer" do
    file = DocumentFile.new(file_fixture("account_statements/trade_republic_it_2026_04.pdf").binread, filename: "statement.pdf")

    assert file.pdf?
    assert_not file.image?
    assert_operator file.page_count, :>, 0
    assert file.text_layer?
    assert_match(/Trade Republic/i, file.text_pages.join("\n"))
  end

  test "a scanned PDF has pages but no text layer" do
    file = DocumentFile.new(file_fixture("statements/impact_scanned.pdf").binread)

    assert_operator file.page_count, :>, 0
    assert_not file.text_layer?
  end

  test "a PDF whose text is only zero-width characters has no text layer" do
    file = DocumentFile.new("%PDF")

    DocumentFile::TextLayer.stubs(:pages).returns([ "\u200B\u2060\uFEFF\n", " \u200B " ])
    assert_not file.text_layer?

    file = DocumentFile.new("%PDF")
    DocumentFile::TextLayer.stubs(:pages).returns([ "\u200B", "\uFEFFOpening balance" ])
    assert file.text_layer?
  end

  test "a photo is one page with no text layer, sent as its cleaned copy" do
    file = DocumentFile.new(photo("rotated.jpg"), content_type: "image/jpeg", filename: "receipt.jpg")

    assert file.image?
    assert_equal 1, file.page_count
    assert_equal [], file.text_pages

    page = file.page_images.sole
    assert_equal [ 1, "image/jpeg", "page-1.jpg" ], [ page.number, page.content_type, page.filename ]
    assert_equal file.clean_image, page.data
  end

  test "a photo uploaded without a usable content type is sniffed" do
    [ "", "application/octet-stream" ].each do |declared|
      assert_equal "image/jpeg", DocumentFile.new(photo("rotated.jpg"), content_type: declared, filename: "receipt.jpg").content_type
    end
    assert DocumentFile.new(file_fixture("statements/impact_scanned.pdf").binread, content_type: "application/octet-stream").pdf?
  end

  test "a PDF renders only the pages asked for, as numbered PNGs" do
    DocumentFile::PageImages.expects(:render).with("%PDF", pages: [ 2, 4 ]).returns(%w[png2 png4])
    file = DocumentFile.new("%PDF")
    file.stubs(:page_count).returns(5)

    pages = file.page_images(pages: [ 4, 2 ])

    assert_equal [ [ 2, "png2", "page-2.png" ], [ 4, "png4", "page-4.png" ] ], pages.map { [ _1.number, _1.data, _1.filename ] }
  end

  test "a file that's neither a PDF nor a photo Sure takes is unsupported" do
    file = DocumentFile.new("hello", content_type: "text/plain", filename: "a.txt")

    assert_not file.pdf?
    assert_not file.image?
    assert_equal :unsupported, assert_raises(DocumentFile::Error) { file.page_count }.code
    assert_equal :unsupported, assert_raises(DocumentFile::Error) { file.clean_image }.code
  end

  test "pages past the last aren't rendered, so each image keeps its own page number" do
    DocumentFile::PageImages.expects(:render).with("%PDF", pages: [ 2 ]).returns(%w[png2])
    file = DocumentFile.new("%PDF")
    file.stubs(:page_count).returns(2)

    assert_equal [ [ 2, "png2" ] ], file.page_images(pages: [ 0, 2, 3 ]).map { [ _1.number, _1.data ] }
    assert_equal :unreadable, assert_raises(DocumentFile::Error) { file.page_images(pages: [ 3 ]) }.code
  end

  test "a photo has only page 1" do
    file = DocumentFile.new(photo("rotated.jpg"), content_type: "image/jpeg")

    assert_equal :unreadable, assert_raises(DocumentFile::Error) { file.page_images(pages: [ 2 ]) }.code
  end

  test "a PDF the reader can't open has no text layer and an unreadable page count" do
    file = DocumentFile.new("not a pdf")

    assert_not file.text_layer?
    assert_equal :unreadable, assert_raises(DocumentFile::Error) { file.page_count }.code
  end

  private
    def photo(name) = file_fixture("photos/#{name}").binread
end
