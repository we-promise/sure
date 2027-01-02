require "test_helper"
require "socket"
require_relative "support/capybara_chrome_reset"

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  DEFAULT_VIEWPORT_WIDTH = 1400
  DEFAULT_VIEWPORT_HEIGHT = 1400

  @@warm_browser = nil

  setup do
    Capybara.default_max_wait_time = 5

    if ENV["SELENIUM_REMOTE_URL"].present?
      server_port = ENV.fetch("CAPYBARA_SERVER_PORT", 30_000 + (Process.pid % 1000)).to_i
      app_host = ENV["CAPYBARA_APP_HOST"].presence || IPSocket.getaddress(Socket.gethostname)

      Capybara.server_host = "0.0.0.0"
      Capybara.server_port = server_port
      Capybara.always_include_port = true
      Capybara.app_host = "http://#{app_host}:#{server_port}"
    end

    reset_viewport
  end

  if ENV["SELENIUM_REMOTE_URL"].present?
    Capybara.register_driver :selenium_remote_chrome do |app|
      options = Selenium::WebDriver::Chrome::Options.new
      options.add_argument("--window-size=1400,1400")
      # Headless Chrome can report no pointer; desktop tests use a mouse.
      options.add_argument("--blink-settings=primaryPointerType=4,availablePointerTypes=4")
      # Every session on the Selenium node shares one X display. A headed
      # window there also receives the display's real pointer: when another
      # session's window opens, resizes or closes over it, Chrome reports the
      # pointer leaving whatever a test is hovering, and its tooltip closes.
      # Headless sessions only receive WebDriver input. E2E_BROWSER=chrome
      # shows the browser on the node's VNC, for watching a serial run.
      options.add_argument("--headless=new") unless ENV["E2E_BROWSER"] == "chrome"

      Capybara::Selenium::Driver.new(
        app,
        browser: :remote,
        url: ENV["SELENIUM_REMOTE_URL"],
        capabilities: options
      )
    end

    driven_by :selenium_remote_chrome, screen_size: [ 1400, 1400 ]
  else
    requested_browser = ENV["E2E_BROWSER"].presence&.to_sym
    local_browser = case requested_browser
    when :headless_chrome then :chrome
    when :headless_firefox then :firefox
    else requested_browser || :chrome
    end

    headless = ENV["CI"].present? || requested_browser.in?([ :headless_chrome, :headless_firefox ]) || ENV["DISPLAY"].blank?

    Capybara.register_driver :selenium_local_chrome do |app|
      options = case local_browser
      when :firefox
        Selenium::WebDriver::Firefox::Options.new.tap do |firefox_options|
          firefox_options.add_argument("--width=1400")
          firefox_options.add_argument("--height=1400")
          firefox_options.add_argument("-headless") if headless
        end
      else
        Selenium::WebDriver::Chrome::Options.new.tap do |chrome_options|
          chrome_options.add_argument("--window-size=1400,1400")
          # Match the desktop mouse used by the remote test browser.
          chrome_options.add_argument("--blink-settings=primaryPointerType=4,availablePointerTypes=4")
          chrome_options.add_argument("--headless=new") if headless
          chrome_options.add_argument("--no-sandbox")
          chrome_options.add_argument("--disable-dev-shm-usage")
        end
      end

      Capybara::Selenium::Driver.new(
        app,
        browser: local_browser,
        options: options
      )
    end

    driven_by :selenium_local_chrome, screen_size: [ 1400, 1400 ]
  end

  def teardown
    reset_viewport
    super
  end

  private
    # SCREENSHOTS_DIR=tmp/screenshots/<name> keeps each page a test captures, for a PR.
    def capture(name)
      return unless (dir = ENV["SCREENSHOTS_DIR"].presence)

      # A settings page scrolls inside its frame, so a tall window shows all of it.
      window = page.driver.browser.manage.window
      size = window.size
      window.resize_to(size.width, 3200)
      FileUtils.mkdir_p(dir)
      page.save_screenshot(File.join(dir, "#{name}.png"))
      window.resize_to(size.width, size.height)
    end

    # Capybara retries its own matchers; a value read through evaluate_script
    # or from the database gets no such patience, so give it the same budget.
    def wait_until(timeout: Capybara.default_max_wait_time)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      sleep 0.05 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end

    # Visits a page and waits for its controllers. They load after the page does, and until then a
    # click on a switch or a menu does nothing.
    def visit_ready(path)
      visit path
      waiting = nil
      wait_until { (waiting = unconnected_controllers).empty? }
      assert_empty waiting, "controllers that didn't connect on #{path}"
    end

    def unconnected_controllers
      evaluate_script(<<~JS)
        [...document.querySelectorAll("[data-controller]")].flatMap((element) =>
          element.dataset.controller.split(/\\s+/).filter((name) =>
            name && !window.Stimulus?.getControllerForElementAndIdentifier(element, name)))
      JS
    end

    def resize_to_phone
      page.driver.browser.manage.window.resize_to(375, 812)
      wait_until { evaluate_script("window.innerWidth") <= 375 } # the browser resizes after the call returns
      assert_operator evaluate_script("window.innerWidth"), :<=, 375
    end

    def reset_viewport
      page.current_window.resize_to(DEFAULT_VIEWPORT_WIDTH, DEFAULT_VIEWPORT_HEIGHT) if page&.current_window
    end

    # Signs in with a session cookie instead of the sign-in form, which would
    # also load the dashboard. No page of the app is open afterwards, so visit
    # the one under test. mfa_verify_test and onboardings_test use the form.
    def sign_in(user)
      jar = ActionDispatch::TestRequest.create.cookie_jar
      jar.signed[:session_token] = user.sessions.create!.id

      warm_up_browser
      # A browser only takes cookies for the site it is on; this page is a static file.
      visit "/robots.txt"
      browser = page.driver.browser.manage
      browser.delete_all_cookies
      browser.add_cookie(name: "session_token", value: CGI.escape(jar[:session_token]), http_only: true)
    end

    # A new browser has no JavaScript cached, so its first page shows up before
    # the Stimulus controllers load, and a click on it does nothing. Load them
    # once per browser, on the sign-in page.
    def warm_up_browser
      return if @@warm_browser.equal?(page.driver.browser)

      visit new_session_path
      page.document.synchronize(30) do
        loaded = page.evaluate_script(<<~JS)
          (() => {
            const { imports } = JSON.parse(document.querySelector("script[type='importmap']").textContent);
            const controllers = Object.keys(imports).filter((name) => name.startsWith("controllers/") && name.endsWith("_controller"));
            return window.Stimulus?.router.modulesByIdentifier.size >= controllers.length;
          })()
        JS
        raise Capybara::ExpectationNotMet, "the Stimulus controllers did not load within 30 seconds" unless loaded
      end
      @@warm_browser = page.driver.browser
    end

    # Drags horizontally across the full width of `element`. Driven off the
    # element's own rendered width rather than fixed offsets — chart widths vary
    # with viewport and font metrics (they differ between local and CI headless
    # Chrome), and a start point outside the element never begins the gesture.
    def drag_across(element)
      inset = 20
      width = element.native.rect.width

      page.driver.browser.action
        .move_to(element.native, -(width / 2 - inset).round, 0)
        .click_and_hold
        .move_by((width - (2 * inset)).round, 0)
        .release
        .perform
    end

    # Lets a dashboard or reports test wait for a section order or collapse
    # PATCH: once it answers, <html> carries data-order-saved with the response
    # status. data-order-requests counts the PATCHes as soon as they are sent.
    # Waits for the sortable-list controller to connect first, so keys sent
    # next are handled.
    def record_saved_section_order
      page.document.synchronize do
        connected = page.evaluate_script(<<~JS)
          (() => {
            const list = document.querySelector("[data-controller~='sortable-list']");
            return !!list && !!window.Stimulus.getControllerForElementAndIdentifier(list, "sortable-list");
          })()
        JS
        raise Capybara::ExpectationNotMet, "sortable-list is not connected" unless connected
      end

      page.execute_script(<<~JS)
        const originalFetch = window.fetch;
        window.fetch = (url, init) => {
          const body = init?.body;
          if (typeof body !== "string" || !(body.includes("section_order") || body.includes("collapsed_sections"))) {
            return originalFetch(url, init);
          }
          const { dataset } = document.documentElement;
          dataset.orderRequests = Number(dataset.orderRequests || 0) + 1;
          return originalFetch(url, init).then((response) => {
            dataset.orderSaved = response.status;
            return response;
          });
        };
      JS
    end

    def login_as(user)
      sign_in(user)
    end

    def sign_out
      find("#user-menu").click
      click_button "Logout"

      # Trigger Capybara's wait mechanism to avoid timing issues with logout
      find("a", text: "Sign in")
    end

    def within_testid(testid)
      within "[data-testid='#{testid}']" do
        yield
      end
    end

    # Interact with DS::Select custom dropdown components.
    # DS::Select renders as a button + listbox — not a native <select> — so
    # Capybara's built-in `select(value, from:)` does not work with it.
    def select_ds(label_text, record)
      field_label = find("label", exact_text: label_text)
      container = field_label.ancestor("div.relative")
      container.find("button").click
      if container.has_selector?("input[type='search']", visible: true)
        container.find("input[type='search']", visible: true).set(record.name)
      end
      listbox = container.find("[role='listbox']", visible: true)
      listbox.find("[role='option'][data-value='#{record.id}']", visible: true).click
    end
end
