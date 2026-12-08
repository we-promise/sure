require "test_helper"

class MerchantLogosControllerTest < ActionDispatch::IntegrationTest
  setup do
    @merchant = families(:dylan_family).merchants.create!(name: "Logo capability")
    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
  end

  test "an anonymous token holder receives only the small image without a redirect" do
    get merchant_logo_url(token: @merchant.logo_access_token)

    assert_response :success
    assert_equal "image/webp", response.media_type
    assert_equal "WEBP", response.body.byteslice(8, 4)
    assert_nil response.headers["Location"]
    assert_includes response.headers["Cache-Control"], "private"
    assert_includes response.headers["Cache-Control"], "max-age=60"
    image = Vips::Image.new_from_buffer(response.body, "")
    assert_equal [ 128, 128 ], [ image.width, image.height ]
  end

  test "tampered expired and wrong-purpose tokens are rejected" do
    token = @merchant.logo_access_token
    get merchant_logo_url(token: token + "tampered")
    assert_response :not_found

    get merchant_logo_url(token: Rails.application.message_verifier("other").generate([ @merchant.logo_attachment.id, @merchant.logo.blob_id ]))
    assert_response :not_found

    travel Merchant::LOGO_TOKEN_LIFETIME + 1.second do
      get merchant_logo_url(token: token)
      assert_response :not_found
    end
  end

  test "removing or replacing the logo revokes the old attachment token" do
    token = @merchant.logo_access_token
    @merchant.logo.detach
    get merchant_logo_url(token: token)
    assert_response :not_found

    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "new.png", content_type: "image/png")
    get merchant_logo_url(token: @merchant.logo_access_token)
    assert_response :success
  end

  test "a signed token for a transaction attachment cannot serve its contents" do
    transaction = transactions(:one)
    transaction.attachments.attach(io: file_fixture("profile_image.png").open, filename: "receipt.png", content_type: "image/png")
    attachment = transaction.attachments.last
    get merchant_logo_url(token: Merchant.logo_verifier.generate([ attachment.id, attachment.blob_id ]))
    assert_response :not_found
  end

  test "ordinary Active Storage routes still require browser authentication" do
    get rails_representation_url(@merchant.logo.variant(:small))
    assert_redirected_to new_session_url
  end
end
