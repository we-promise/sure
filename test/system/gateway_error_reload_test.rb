require "application_system_test_case"

# A proxy's 502/503/504 page reached through a Turbo Drive visit is reloaded
# as a full page load, which the service worker can answer with the offline
# page. Here the app itself answers 503. A worker may or may not be active by
# the time of the click (on localhost it registers after load; over plain
# http to another host it never does), so the full load shows either the
# offline page or the app's 503. The stand-in controller makes the reload
# fire whatever the real worker's state. The test accepts either page and
# proves the full load by a mark on window that only an in-place render
# keeps. The worker's own answer is covered in service_worker_offline_test.mjs.
class GatewayErrorReloadTest < ApplicationSystemTestCase
  class GatewayDown < StandardError; end
  class AppFailure < StandardError; end

  setup do
    sign_in users(:family_admin)
    ActionDispatch::ExceptionWrapper.rescue_responses[GatewayDown.name] = :service_unavailable
    ActionDispatch::ExceptionWrapper.rescue_responses[AppFailure.name] = :internal_server_error
  end

  teardown do
    ActionDispatch::ExceptionWrapper.rescue_responses.delete(GatewayDown.name)
    ActionDispatch::ExceptionWrapper.rescue_responses.delete(AppFailure.name)
  end

  test "a Drive visit answered with 503 is loaded again in full" do
    visit root_path
    # Only the page Turbo rendered into keeps this; a full load drops it.
    execute_script("window.keptAcrossVisits = true")
    execute_script("Object.defineProperty(navigator, 'serviceWorker', { value: { controller: {} }, configurable: true })")
    TransactionsController.any_instance.stubs(:index).raises(GatewayDown)

    click_link "Transactions"

    assert_text(/GatewayDown|technical difficulties/)
    assert_current_path transactions_path
    assert_nil evaluate_script("window.keptAcrossVisits")
  end

  test "a Drive visit answered with the app's own 500 is left to Turbo" do
    visit root_path
    execute_script("window.keptAcrossVisits = true")
    execute_script("Object.defineProperty(navigator, 'serviceWorker', { value: { controller: {} }, configurable: true })")
    TransactionsController.any_instance.stubs(:index).raises(AppFailure)

    click_link "Transactions"

    assert_text "AppFailure"
    assert_equal true, evaluate_script("window.keptAcrossVisits")
  end
end
