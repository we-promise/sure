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

  test "is offered after a dismissed sync toast took its slot away" do
    # Closing a sync toast removes it, and with it the #sync-toast slot.
    page.execute_script("document.getElementById('sync-toast').remove()")

    resume_after(minutes: 6)

    assert_selector "#sync-toast", text: PROMPT
  end

  test "a sync toast still arrives after the prompt was dismissed" do
    resume_after(minutes: 6)
    find("#sync-toast button[aria-label='#{I18n.t("defaults.common.close")}']").click
    assert_no_text PROMPT

    # What Family::SyncCompleteEvent broadcasts when a sync finishes.
    page.execute_script(<<~JS, sync_toast_stream)
      Turbo.renderStreamMessage(arguments[0]);
    JS

    assert_selector "#sync-toast", text: I18n.t("shared.sync_toast.message")
  end

  test "waits behind an open dialog, like the sync toast" do
    click_on "New transaction"
    assert_selector "dialog[open]"

    resume_after(minutes: 6)
    assert_no_text PROMPT

    find("dialog[open]").send_keys(:escape)
    assert_no_selector "dialog[open]"
    assert_text PROMPT
  end

  test "is offered again after the dialog it waited behind left without closing" do
    click_on "New transaction"
    assert_selector "dialog[open]"
    resume_after(minutes: 6)

    # A frame replacement can take the dialog away without a close event.
    page.execute_script("document.querySelector('dialog[open]').remove()")
    assert_no_selector "dialog[open]"
    assert_no_text PROMPT

    resume_after(minutes: 6)

    assert_selector "#sync-toast", text: PROMPT
  end

  test "a second long absence behind the same dialog still waits, and shows one prompt" do
    click_on "New transaction"
    assert_selector "dialog[open]"
    resume_after(minutes: 6)

    resume_after(minutes: 6)
    assert_no_text PROMPT

    find("dialog[open]").send_keys(:escape)
    assert_no_selector "dialog[open]"
    assert_selector "#sync-toast [role='status']", count: 1, text: PROMPT
  end

  test "is offered after a sync toast hidden behind a dialog lost its dialog" do
    click_on "New transaction"
    assert_selector "dialog[open]"
    # The sync toast takes the slot's place and waits for the dialog.
    page.execute_script(<<~JS, sync_toast_stream)
      Turbo.renderStreamMessage(arguments[0]);
    JS
    assert_selector "#sync-toast[data-controller~='sync-toast']", visible: :hidden
    page.execute_script("document.querySelector('dialog[open]').remove()")
    assert_no_selector "dialog[open]"

    resume_after(minutes: 6)

    assert_selector "#sync-toast", text: PROMPT
    assert_selector "#sync-toast", count: 1, visible: :all
    assert_no_selector "[data-controller~='sync-toast']", visible: :hidden
  end

  test "a sync toast waiting behind an open dialog keeps its place" do
    record_visits
    click_on "New transaction"
    assert_selector "dialog[open]"
    page.execute_script(<<~JS, sync_toast_stream)
      Turbo.renderStreamMessage(arguments[0]);
    JS
    assert_selector "#sync-toast[data-controller~='sync-toast']", visible: :hidden

    resume_after(minutes: 6)
    assert_no_text PROMPT
    assert_selector "#sync-toast", count: 1, visible: :all

    find("dialog[open]").send_keys(:escape)
    assert_no_selector "dialog[open]"
    assert_selector "#sync-toast", text: I18n.t("shared.sync_toast.message")
    assert_no_text PROMPT
  end

  test "a visible sync toast is kept on a long absence" do
    # Kept on screen: an idle page would otherwise refresh away under it.
    page.execute_script(<<~JS, sync_toast_stream(auto_refresh: false))
      Turbo.renderStreamMessage(arguments[0]);
    JS
    assert_selector "#sync-toast", text: I18n.t("shared.sync_toast.message")

    resume_after(minutes: 6)

    assert_selector "#sync-toast", text: I18n.t("shared.sync_toast.message")
    assert_no_text PROMPT
  end

  test "counts the absence from a page that loaded while hidden" do
    connect_while_hidden

    resume_after(minutes: 6, hide: false)

    assert_selector "#sync-toast", text: PROMPT
  end

  test "offers nothing after less than five minutes from a page that loaded while hidden" do
    # The test above shows the clock starts at connect; this one pins the threshold from there.
    connect_while_hidden

    resume_after(minutes: 4.9, hide: false)

    assert_no_text PROMPT
  end

  test "is not brought back from Turbo's page cache" do
    resume_after(minutes: 6)
    assert_text PROMPT

    page.execute_script("Turbo.visit('#{root_path}')")
    assert_no_selector "#q_search"
    page.go_back

    assert_selector "#q_search"
    assert_no_text PROMPT
  end

  test "a second long absence keeps the prompt already showing" do
    resume_after(minutes: 6)
    find("#sync-toast [role='status']").execute_script("this.dataset.first = 'true'")

    resume_after(minutes: 6)

    assert_selector "#sync-toast [role='status']", count: 1
    assert_selector "#sync-toast [role='status'][data-first='true']", text: PROMPT
  end

  private

    # Hides the page (unless it is hidden already), moves the clock on by
    # `minutes` and shows it again, then puts the stubbed matchMedia and
    # visibilityState back.
    def resume_after(minutes:, standalone: true, hide: true)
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
          if (#{hide}) show("hidden");
          Date.now = () => now() + #{minutes} * 60 * 1000;
          show("visible");
        } finally {
          Date.now = now;
          window.matchMedia = matchMedia;
          delete document.visibilityState;
        }
      JS
    end

    # Reconnects the controller while the page is in the background, as on a
    # load that happens there. Stimulus reconnects the same controller
    # instance when its identifier comes back, but no visibility change has
    # reached it yet in these tests, so it holds no earlier hidden time.
    def connect_while_hidden
      page.execute_script(<<~JS)
        Object.defineProperty(document, "visibilityState", { value: "hidden", configurable: true });
        document.documentElement.dataset.controller = "theme viewport";
      JS
      page.execute_script(<<~JS)
        document.documentElement.dataset.controller = "theme viewport resume-refresh";
      JS
    end

    def sync_toast_stream(**locals)
      html = ApplicationController.render(partial: "shared/notifications/sync_toast", locals: locals)
      %(<turbo-stream action="replace" target="sync-toast"><template>#{html}</template></turbo-stream>)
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
