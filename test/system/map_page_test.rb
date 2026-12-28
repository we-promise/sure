require "application_system_test_case"

class MapPageTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "renders a map with a marker for a located transaction" do
    create_transaction(
      account: accounts(:depository),
      name: "Travelodge Malaga",
      amount: 100
    ).update!(location_lat: 36.72, location_lng: -4.42, location_name: "Malaga, Spain")

    visit map_path

    assert_selector ".leaflet-container"
    # One point gets a plain marker, not a cluster, and the icon image has to
    # resolve from the locally vendored asset rather than Leaflet's CDN default.
    marker = find(".leaflet-marker-icon:not(.marker-cluster)")
    wait_until { page.evaluate_script("arguments[0].complete && arguments[0].naturalWidth > 0", marker) }
    assert_equal true, page.evaluate_script("arguments[0].complete && arguments[0].naturalWidth > 0", marker)

    marker.click
    assert_link "Travelodge Malaga", href: transaction_path(Entry.find_by(location_name: "Malaga, Spain"))

    within "main" do
      assert_link "Travelodge Malaga", href: transaction_path(Entry.find_by(location_name: "Malaga, Spain")), count: 2
    end
  end

  test "a cluster shows what its transactions add up to" do
    [ [ "Hotel Malaga", 100 ], [ "Tapas Malaga", 50 ] ].each do |name, amount|
      entry = create_transaction(account: accounts(:depository), name:, amount:)
      entry.update!(location_lat: 36.72, location_lng: -4.42, location_name: "Hotel, Calle Larios")
      entry.update_columns(location_address: { "city" => "Málaga", "state" => "Andalucía", "country" => "Spain" })
    end

    visit map_path

    assert_selector ".marker-cluster", text: "2"
    assert_selector ".marker-cluster p", text: "$150"
    # Named after the city both share, not either transaction's place name.
    assert_selector "li[data-map-group]", text: /Málaga, Spain\s*\$150/

    assert_no_selector ".leaflet-overlay-pane path"
    find("li[data-map-group]").hover
    assert_selector ".leaflet-overlay-pane path"
  end

  test "hovering a list row highlights its location on the map" do
    create_transaction(
      account: accounts(:depository),
      name: "Travelodge Malaga",
      amount: 100
    ).update!(location_lat: 36.72, location_lng: -4.42, location_name: "Malaga, Spain")

    visit map_path

    # The highlight is an SVG circle in the overlay pane, distinct from the
    # marker icons (img elements in the marker pane) already on the page.
    assert_no_selector ".leaflet-overlay-pane path"

    find("li", text: "Travelodge Malaga").hover
    assert_selector ".leaflet-overlay-pane path"

    page.find("body").hover
    assert_no_selector ".leaflet-overlay-pane path"
  end

  test "keyboard focus on a list row highlights its location, same as hover" do
    create_transaction(
      account: accounts(:depository),
      name: "Travelodge Malaga",
      amount: 100
    ).update!(location_lat: 36.72, location_lng: -4.42, location_name: "Malaga, Spain")

    visit map_path

    assert_no_selector ".leaflet-overlay-pane path"

    link = find_link("Travelodge Malaga")
    page.execute_script("arguments[0].focus()", link.native)
    assert_selector ".leaflet-overlay-pane path"

    page.execute_script("arguments[0].blur()", link.native)
    assert_no_selector ".leaflet-overlay-pane path"
  end

  test "the map rebuilds after a morph refresh" do
    create_transaction(account: accounts(:depository), name: "Travelodge Malaga", amount: 100)
      .update!(location_lat: 36.72, location_lng: -4.42, location_name: "Malaga, Spain")

    visit map_path
    assert_selector ".leaflet-marker-icon"

    page.execute_script(<<~JS)
      document.addEventListener("turbo:morph", () => { window.morphed = true }, { once: true });
      Turbo.session.refresh(window.location.href);
    JS
    wait_until { page.evaluate_script("window.morphed === true") }
    assert page.evaluate_script("window.morphed === true"), "the refresh never morphed the page"

    assert_selector ".leaflet-marker-icon"
  end

  test "the map follows its container when the container resizes" do
    create_transaction(account: accounts(:depository), name: "Travelodge Malaga", amount: 100)
      .update!(location_lat: 36.72, location_lng: -4.42, location_name: "Malaga, Spain")

    visit map_path
    assert_selector ".leaflet-marker-icon"

    width_js = <<~JS
      (() => {
        const el = document.querySelector("[data-controller~='map']");
        return Stimulus.getControllerForElementAndIdentifier(el, "map").map.getSize().x;
      })()
    JS
    page.execute_script("document.querySelector(\"[data-map-target='container']\").style.width = '300px'")

    wait_until { page.evaluate_script(width_js) == 300 }
    assert_equal 300, page.evaluate_script(width_js)
  end
end
