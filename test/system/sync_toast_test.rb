require "application_system_test_case"

class SyncToastTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
  end

  # Each sync that finishes sends a toast. A refresh started while the last one
  # was loading only dropped the response: the server rendered both pages.
  test "syncs that finish while the page refreshes lead to one more refresh, after it" do
    visit accounts_path
    assert_selector "#sync-toast", visible: :all
    count_accounts_renders

    finish_sync
    assert_eventually { @renders.value == 1 }

    2.times { finish_sync }
    sleep 1.5
    assert_equal 1, @renders.value, "the page was requested again while it was loading"

    @gate.push(:go)
    assert_eventually { @renders.value == 2 }
    # The render counted above has started, not finished: under load the new
    # page can take longer than Capybara's default wait to replace this one.
    assert_no_selector "#sync-toast[data-controller]", wait: 10
    sleep 1.5
    assert_equal 2, @renders.value
  end

  test "a page opened before the sync finished refreshes once it has loaded" do
    visit feedback_path
    assert_selector "#sync-toast", visible: :all
    count_accounts_renders

    page.execute_script("Turbo.visit(arguments[0])", accounts_path)
    assert_eventually { @renders.value == 1 }
    finish_sync
    sleep 1
    assert_equal 1, @renders.value

    @gate.push(:go)
    assert_eventually { @renders.value == 2 }
    assert_current_path accounts_path
    # The render counted above has started, not finished: under load the new
    # page can take longer than Capybara's default wait to replace this one.
    assert_no_selector "#sync-toast[data-controller]", wait: 10
  end

  # Submitting the form cancels the visit the toast was waiting for. A refresh
  # then would stop the submission, and drop its response.
  test "a form submitted while the page loads is not cut off by the refresh" do
    visit feedback_path
    assert_selector "#sync-toast", visible: :all
    count_accounts_renders
    transactions = hold_first_render("TransactionsController")

    page.execute_script("Turbo.visit(arguments[0])", accounts_path)
    assert_eventually { @renders.value == 1 }
    finish_sync
    sleep 1

    page.execute_script(<<~JS, transactions_path)
      const form = document.createElement("form");
      form.action = arguments[0];
      form.method = "get";
      document.body.append(form);
      form.requestSubmit();
    JS
    assert_eventually { transactions[:renders].value == 1 }
    sleep 1.5
    transactions[:gate].push(:go)

    assert_current_path transactions_path, wait: 10
    assert_equal 1, @renders.value, "the page was refreshed instead of showing the form's response"
  end

  teardown do
    @held&.each { |held| held[:gate].close }
    @held&.each { |held| ActiveSupport::Notifications.unsubscribe(held[:subscriber]) }
  end

  private
    # Counts the accounts page's renders from here on, and holds the first one
    # until the gate opens. The subscriber runs on the request's own thread.
    def count_accounts_renders
      held = hold_first_render("AccountsController")
      @renders = held[:renders]
      @gate = held[:gate]
    end

    def hold_first_render(controller)
      held = { renders: Concurrent::AtomicFixnum.new, gate: Queue.new }
      held[:subscriber] = ActiveSupport::Notifications.subscribe("start_processing.action_controller") do |event|
        next unless event.payload[:controller] == controller && event.payload[:action] == "index"

        held[:gate].pop(timeout: 15) if held[:renders].increment == 1
      end
      (@held ||= []) << held
      held
    end

    def assert_eventually(timeout: Capybara.default_max_wait_time)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      sleep 0.05 until (met = yield) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      assert met, "the condition was not met within #{timeout} s"
    end

    # The stream Family::SyncCompleteEvent broadcasts. The test cable adapter
    # does not reach the browser.
    def finish_sync
      toast = ApplicationController.render(partial: "shared/notifications/sync_toast", formats: [ :html ])
      page.execute_script("Turbo.renderStreamMessage(arguments[0])", <<~HTML)
        <turbo-stream action="replace" target="sync-toast"><template>#{toast}</template></turbo-stream>
      HTML
    end
end
