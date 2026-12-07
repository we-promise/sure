require "test_helper"

class ImageProcessingCompatibilityTest < ActiveSupport::TestCase
  test "profile image small variant can be processed with the installed backend" do
    user = users(:family_admin)
    user.profile_image.attach(
      io: file_fixture("profile_image.png").open,
      filename: "profile_image.png",
      content_type: "image/png"
    )

    variant = user.profile_image.variant(:small).processed
    image = Vips::Image.new_from_buffer(variant.download, "")

    assert_equal 72, image.width
    assert_equal 72, image.height
  end
end
