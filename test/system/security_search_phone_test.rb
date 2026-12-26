require "application_system_test_case"

# Two listings of one fund family differ only in ticker, exchange and currency,
# so a result that cuts those off can't be told from the next one.
class SecuritySearchPhoneTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    Security.stubs(:providers).returns([ mock("security_provider") ])
    options = [
      { symbol: "VOO", name: "Vanguard S&P 500 Index Fund Exchange Traded Fund Shares", exchange_operating_mic: "ARCX", country_code: "US", currency: "USD" },
      { symbol: "VUSA", name: "Vanguard S&P 500 UCITS Exchange Traded Fund Distributing", exchange_operating_mic: "XAMS", country_code: "NL", currency: "EUR" }
    ].map { |attributes| Security::ComboboxOption.new(**attributes) }
    Security.stubs(:search_provider).returns(options.map { |option| stub(to_combobox_option: option) })
  end

  teardown { page.current_window.resize_to(1400, 1400) }

  test "each result shows its whole name, exchange and currency on a phone" do
    [ 390, 360 ].each do |width|
      page.current_window.resize_to(width, 844)
      visit new_trade_path(account_id: accounts(:investment).id)
      find(".hw-combobox__input").click
      dialog = find("dialog.hw-combobox__dialog[open]")
      dialog.find(".hw-combobox__dialog__input").send_keys("v")
      assert_equal width, page.evaluate_script("window.innerWidth")

      { "VOO" => "USD", "VUSA" => "EUR" }.each do |symbol, currency|
        dialog.assert_selector(".hw-combobox__option", text: /#{symbol} \(.*#{currency}/m)
        assert_equal [], cut_off_texts("#{symbol} ("), "#{symbol} at #{width}px"
      end
    end
  end

  test "the chosen security shows its exchange before its name" do
    page.current_window.resize_to(360, 844)
    visit new_trade_path(account_id: accounts(:investment).id)
    find(".hw-combobox__input").click
    dialog = find("dialog.hw-combobox__dialog[open]")
    dialog.find(".hw-combobox__dialog__input").send_keys("v")
    dialog.find(".hw-combobox__option", text: "VUSA (").click

    assert_no_selector "dialog.hw-combobox__dialog[open]"
    assert_match(/\AVUSA \(#{Regexp.escape(Security.exchange_name_for("XAMS"))}\) - Vanguard/, find(".hw-combobox__input").value)
  end

  private
    # The pieces of text in the option that shows `label` drawn past the edge of
    # the option, which hides what overflows it, or of its badge. One call, as the search can
    # redraw its results in between two.
    def cut_off_texts(label)
      page.evaluate_script(<<~JS)
        (() => {
          const option = [...document.querySelectorAll("dialog .hw-combobox__option")].find((node) => node.textContent.includes(#{label.to_json}));
          const walker = document.createTreeWalker(option, NodeFilter.SHOW_TEXT);
          const cut = [];
          while (walker.nextNode()) {
            const range = document.createRange();
            range.selectNodeContents(walker.currentNode);
            const text = walker.currentNode.textContent.trim();
            const box = walker.currentNode.parentElement.closest(".bg-container-inset") || option;
            if (text && range.getBoundingClientRect().right > box.getBoundingClientRect().right) cut.push(text);
          }
          return cut;
        })()
      JS
    end
end
