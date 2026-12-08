require "test_helper"

# Ported from #5703's ReceiptScan::ImageNormalizer tests, with its fixtures.
class DocumentFile::ImageCleanerTest < ActiveSupport::TestCase
  test "a phone photo comes out upright, resized and without its EXIF or GPS location" do
    original = Vips::Image.new_from_buffer(photo("rotated.jpg"), "")
    assert original.get_fields.grep(/exif|GPS/).any?, "the fixture carries EXIF and a location"

    assert_upright_clean_jpeg clean(photo("rotated.jpg"), "image/jpeg")
  end

  test "a HEIC photo comes out as a JPEG" do
    skip "libvips can't decode HEIC here" unless heic_decodable?

    assert_upright_clean_jpeg clean(photo("rotated.heic"), "image/heic")
  end

  test "bytes that aren't the declared type are refused before libvips opens them" do
    Vips::Image.expects(:new_from_file).never

    error = assert_raises(DocumentFile::Error) { clean(file_fixture("statements/impact_scanned.pdf").binread, "image/jpeg") }
    assert_equal :unsupported, error.code
  end

  test "an SVG declared as a PNG is refused" do
    svg = '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>'

    assert_equal :unsupported, assert_raises(DocumentFile::Error) { clean(svg, "image/png") }.code
  end

  test "a type it doesn't take is refused" do
    assert_equal :unsupported, assert_raises(DocumentFile::Error) { clean("hello", "text/plain") }.code
  end

  test "an image over the pixel cap is refused" do
    png = Vips::Image.black(9000, 6000).pngsave_buffer(compression: 9)

    assert_equal :too_large, assert_raises(DocumentFile::Error) { clean(png, "image/png") }.code
  end

  test "an image whose pixels can't be decoded is unsupported, not a crash" do
    ImageProcessing::Builder.any_instance.stubs(:call).raises(Vips::Error, "VipsJpeg: Premature end of JPEG file")

    assert_equal :unsupported, assert_raises(DocumentFile::Error) { clean(photo("rotated.jpg"), "image/jpeg") }.code
  end

  private
    def photo(name) = file_fixture("photos/#{name}").binread

    def clean(data, content_type) = DocumentFile::ImageCleaner.call(data, content_type:)

    # Some libvips builds list .heic but have no HEVC decoder, so only decoding pixels tells.
    def heic_decodable?
      Vips.get_suffixes.include?(".heic") && Vips::Image.new_from_buffer(photo("rotated.heic"), "").avg.present?
    rescue Vips::Error
      false
    end

    def assert_upright_clean_jpeg(jpeg)
      image = Vips::Image.new_from_buffer(jpeg, "")
      assert_equal "jpegload_buffer", image.get("vips-loader")
      assert_operator image.height, :>, image.width
      assert_equal DocumentFile::ImageCleaner::MAX_SIDE, [ image.width, image.height ].max
      assert_empty image.get_fields.grep(/exif|GPS/)
    end
end
