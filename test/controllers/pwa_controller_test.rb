require "test_helper"

class PwaControllerTest < ActionDispatch::IntegrationTest
  test "manifest responds successfully for html accept headers" do
    get "/manifest", headers: { "Accept" => "text/html" }

    assert_response :success
    assert_equal "application/manifest+json", response.media_type
    assert_includes response.body, '"start_url": "/"'
    assert_includes response.body, '"display": "standalone"'
    refute_includes response.body, "display_override"
  end

  test "manifest pins the app identity to the root" do
    assert_equal "/", manifest["id"]
  end

  test "manifest shortcuts open the transaction form and list" do
    shortcuts = manifest["shortcuts"]

    assert_equal [ "/transactions/new", "/transactions" ], shortcuts.map { |s| s["url"] }
    assert_equal [ "New transaction", "Transactions" ], shortcuts.map { |s| s["name"] }
  end

  test "manifest shortcut names stay valid JSON with an apostrophe or a quote" do
    original = I18n.t("pwa.manifest").slice(:new_transaction, :transactions)
    names = { new_transaction: %(Add a "quick" payee's transaction), transactions: %(Today's "spending") }
    I18n.backend.store_translations(:en, pwa: { manifest: names })

    assert_equal names.values, manifest["shortcuts"].map { |shortcut| shortcut["name"] }
  ensure
    I18n.backend.store_translations(:en, pwa: { manifest: original })
  end

  test "manifest names stay valid JSON when the product name has an apostrophe or a quote" do
    original = Rails.configuration.x.product_name
    Rails.configuration.x.product_name = %(Jo's "Money")

    assert_equal %(Jo's "Money"), manifest["name"]
    assert_equal %(Jo's "Money"), manifest["short_name"]
    assert_equal %(Jo's "Money" is your personal finance assistant.), manifest["description"]
  ensure
    Rails.configuration.x.product_name = original
  end

  test "manifest shortcuts stay in scope and route to a GET action" do
    manifest["shortcuts"].each do |shortcut|
      assert shortcut["url"].start_with?(manifest["scope"]), "#{shortcut["url"]} is outside the manifest scope"
      route = Rails.application.routes.recognize_path(shortcut["url"], method: :get)
      assert_equal "transactions", route[:controller]
    end
  end

  test "manifest shortcut icons exist at their declared size" do
    manifest["shortcuts"].each do |shortcut|
      assert_equal 1, shortcut["icons"].size
      icon = shortcut["icons"].first
      assert_equal "image/png", icon["type"]
      width, height = icon["sizes"].split("x").map(&:to_i)
      assert_equal [ width, height ], png_size(icon["src"]), "#{icon["src"]} does not match #{icon["sizes"]}"
    end
  end

  test "head links an iOS launch image for each iPhone size in light and dark" do
    get new_session_path
    assert_response :success

    links = css_select("link[rel=apple-touch-startup-image]")
    light = links.reject { |link| link["media"].include?("prefers-color-scheme") }
    dark = links.select { |link| link["media"].include?("prefers-color-scheme: dark") }

    assert_equal 12, light.size
    assert_equal light.size + dark.size, links.size
    assert_equal light.map { |link| screen_of(link) }, dark.map { |link| screen_of(link) }
    # The dark set only takes over in dark mode when it follows the unscoped light set.
    assert_operator links.index(light.last), :<, links.index(dark.first)

    links.each do |link|
      css_width, css_height, ratio = screen_of(link)
      assert_equal [ css_width * ratio, css_height * ratio ], png_size(link["href"]), "#{link["href"]} does not fill #{link["media"]}"
    end
  end

  test "service worker responds successfully without origin or referer headers" do
    get "/service-worker", headers: {
      "Accept" => "*/*",
      "DNT" => "1",
      "Sec-GPC" => "1"
    }

    assert_response :success
    assert_equal "application/javascript", response.media_type
  end

  private
    def manifest
      @manifest ||= begin
        get "/manifest"
        JSON.parse(response.body)
      end
    end

    # Width and height from a PNG's IHDR chunk.
    def png_size(public_path)
      path = Rails.public_path.join(public_path.delete_prefix("/"))
      assert path.exist?, "#{public_path} is missing from public/"
      File.binread(path, 8, 16).unpack("NN")
    end

    def screen_of(link)
      media = link["media"]
      [
        media[/device-width: (\d+)px/, 1].to_i,
        media[/device-height: (\d+)px/, 1].to_i,
        media[/-webkit-device-pixel-ratio: (\d+)/, 1].to_i
      ]
    end
end
