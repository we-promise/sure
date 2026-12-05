require "test_helper"

# The static error pages are all an installed app shows when a request fails,
# and it has no address bar or back button to leave them by.
class PublicErrorPagesTest < ActionDispatch::IntegrationTest
  %w[404 422 500].each do |code|
    test "the #{code} page links back to the app" do
      get "/#{code}.html"

      assert_response :success
      assert_select "a[href='/']", 1
    end
  end
end
