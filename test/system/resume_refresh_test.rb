require "application_system_test_case"

# A home-screen app on iOS keeps the page alive in the background and has no
# reload control, so after a long absence it offers a refresh. The browser
# cannot be backgrounded from a test: each test fakes standalone display mode,
# the hidden/visible transition and the elapsed time.
class ResumeRefreshTest < ApplicationSystemTestCase
  PROMPT = I18n.t("layouts.shared.notification_tray.page_out_of_date")

  setup do
    sign_in users(:family_admin)
    visit transactions_url
    assert_selector "#q_search"
  end

  test "offers a refresh after five minutes away" do
    resume_after(minutes: 5)

    assert_selector "#sync-toast", text: PROMPT
  end

  test "offers nothing after less than five minutes away" do
    resume_after(minutes: 4.9)

    assert_no_text PROMPT
  end

  test "offers nothing in a browser tab" do
    resume_after(minutes: 6, standalone: false)

    assert_no_text PROMPT
  end

  test "offers a refresh in an iOS home-screen app, which reports navigator.standalone" do
    page.execute_script("Object.defineProperty(navigator, 'standalone', { value: true, configurable: true })")
    resume_after(minutes: 6, standalone: false)

    assert_selector "#sync-toast", text: PROMPT
  end

  test "does not refresh without a tap" do
    record_visits
    resume_after(minutes: 6)
    assert_text PROMPT

    sleep 1 # longer than the sync toast's own auto-refresh delay
    assert_empty page.evaluate_script("window.recordedVisits")
  end

  test "tapping Refresh shows data that changed while the app was away" do
    account = accounts(:depository)
    assert_text account.name
    account.update!(name: "Renamed while away")
    resume_after(minutes: 6)

    within("#sync-toast") { click_on I18n.t("shared.sync_toast.refresh") }

    assert_text "Renamed while away"
    assert_no_text PROMPT
  end

  test "can be dismissed, and is offered again after the next long absence" do
    resume_after(minutes: 6)
    find("#sync-toast button[aria-label='#{I18n.t("defaults.common.close")}']").click
    assert_no_text PROMPT

    resume_after(minutes: 6)

    assert_selector "#sync-toast", text: PROMPT
  end

  test "a second long absence keeps the prompt already showing" do
    resume_after(minutes: 6)
    find("#sync-toast").execute_script("this.dataset.first = 'true'")

    resume_after(minutes: 6)

    assert_selector "#sync-toast", count: 1
    assert_selector "#sync-toast[data-first='true']", text: PROMPT
  end

  private

    # Hides the page, moves the clock on by `minutes` and shows it again,
    # then puts the stubbed matchMedia and visibilityState back.
    def resume_after(minutes:, standalone: true)
      page.execute_script(<<~JS)
        const matchMedia = window.matchMedia;
        window.matchMedia = (query) =>
          query === "(display-mode: standalone)" ? { matches: #{standalone} } : matchMedia.call(window, query);
        const show = (state) => {
          Object.defineProperty(document, "visibilityState", { value: state, configurable: true });
          document.dispatchEvent(new Event("visibilitychange"));
        };
        const now = Date.now;
        try {
          show("hidden");
          Date.now = () => now() + #{minutes} * 60 * 1000;
          show("visible");
        } finally {
          Date.now = now;
          window.matchMedia = matchMedia;
          delete document.visibilityState;
        }
      JS
    end

    # Records, and cancels, every visit Turbo is asked to make from now on.
    def record_visits
      page.execute_script(<<~JS)
        window.recordedVisits = [];
        document.addEventListener("turbo:before-visit", (event) => {
          window.recordedVisits.push(event.detail.url);
          event.preventDefault();
        });
      JS
    end
end
