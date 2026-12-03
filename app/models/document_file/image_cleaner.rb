# A photo made safe and small enough to send: upright, at most 2,000 px a side, as a JPEG with
# its metadata stripped. Phones store rotation in EXIF, iPhones shoot HEIC (which some providers
# refuse), and EXIF carries where the photo was taken. Ported from #5703's
# ReceiptScan::ImageNormalizer.
#
# libvips decodes the photo in this process, as Active Storage's variants do, so only the loaders
# below may open it: libvips picks a loader by sniffing the bytes whatever the upload declared,
# and some of its loaders (SVG, PDF, Matlab, ...) aren't ones to run on an upload.
module DocumentFile::ImageCleaner
  LOADERS = {
    "image/jpeg" => "jpegload",
    "image/png" => "pngload",
    "image/webp" => "webpload",
    "image/heic" => "heifload",
    "image/heif" => "heifload"
  }.freeze
  # Larger than any phone camera's; guards against decompression bombs.
  MAX_PIXELS = 50_000_000
  MAX_SIDE = 2_000
  JPEG_QUALITY = 85
  CONTENT_TYPE = "image/jpeg".freeze

  module_function

  def accepts?(content_type) = LOADERS.key?(content_type)

  # The cleaned JPEG's bytes. Raises DocumentFile::Error: :unsupported for a type not taken or
  # bytes that aren't that type, :too_large past MAX_PIXELS.
  def call(data, content_type:)
    unless accepts?(content_type)
      raise DocumentFile::Error.new("not an image Sure takes: #{content_type.presence || "unknown"}", code: :unsupported)
    end

    Tempfile.create([ "photo", ".#{content_type.split("/").last}" ], binmode: true) do |source|
      source.write(data)
      source.flush
      check!(source.path, content_type)

      output = convert(source.path)
      begin
        File.binread(output.path)
      ensure
        output.close!
      end
    end
  end

  # The loader libvips would pick is checked before anything opens the file, then only the header
  # is read, for the size.
  def check!(path, content_type)
    loader = LOADERS.fetch(content_type)
    unless Vips.vips_foreign_find_load(path).to_s.downcase.start_with?("vipsforeignload#{loader.delete_suffix("load")}")
      raise DocumentFile::Error.new("the file isn't a #{content_type} image", code: :unsupported)
    end

    header = Vips::Image.new_from_file(path, access: :sequential)
    unless header.get("vips-loader").to_s.start_with?(loader)
      raise DocumentFile::Error.new("the file isn't a #{content_type} image", code: :unsupported)
    end
    if header.width * header.height > MAX_PIXELS
      raise DocumentFile::Error.new("the image is #{header.width}x#{header.height}, over #{MAX_PIXELS / 1_000_000} million pixels", code: :too_large)
    end
  rescue Vips::Error
    raise DocumentFile::Error.new("the file isn't a readable #{content_type} image", code: :unsupported)
  end

  # libvips decodes pixels lazily, so a readable header doesn't mean the image converts.
  def convert(path)
    ImageProcessing::Vips
      .source(path)
      .autorot
      .resize_to_limit(MAX_SIDE, MAX_SIDE)
      .convert("jpg")
      .saver(quality: JPEG_QUALITY, strip: true)
      .call
  rescue Vips::Error
    raise DocumentFile::Error.new("the image couldn't be decoded", code: :unsupported)
  end
  private_class_method :check!, :convert
end
