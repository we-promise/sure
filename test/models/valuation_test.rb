require "test_helper"

class ValuationTest < ActiveSupport::TestCase
  test "localizes generated valuation names when rendering" do
    entry = Entry.new(name: "Manual value update", account: accounts(:investment))
    valuation = Valuation.new(kind: "reconciliation")

    I18n.with_locale(:fr) do
      assert_equal "Mise à jour manuelle de la valeur", valuation.display_name(entry)
    end
  end

  test "names a reconciliation on a linked account after the sync that left it" do
    entry = Entry.new(name: "Manual balance update", account: accounts(:connected))
    valuation = Valuation.new(kind: "reconciliation")

    assert_equal "Balance synced from Plaid", valuation.display_name(entry)
  end

  test "a locale without the provider wording keeps its own synced name" do
    entry = Entry.new(name: "Manual balance update", account: accounts(:connected))

    I18n.with_locale(:fr) do
      assert_equal "Solde synchronisé", Valuation.new(kind: "reconciliation").display_name(entry)
    end
  end

  test "names the provider by its brand, on an account linked through a provider connection" do
    account = accounts(:investment)
    AccountProvider.create!(account: account, provider: snaptrade_accounts(:fidelity_401k))

    entry = Entry.new(name: "Manual value update", account: account.reload)
    assert_equal "Value synced from SnapTrade", Valuation.new(kind: "reconciliation").display_name(entry)
  end

  # Unlinking keeps the balance history, so a row from before the current link
  # may have come from another provider: it isn't credited to this one.
  test "keeps the plain synced name on a row from before the account's link" do
    account = accounts(:investment)
    AccountProvider.create!(account: account, provider: snaptrade_accounts(:fidelity_401k))

    entry = Entry.new(name: "Manual value update", account: account.reload, created_at: 1.day.ago)
    assert_equal "Synced value", Valuation.new(kind: "reconciliation").display_name(entry)
  end

  test "keeps the plain synced name when the account has more than one link" do
    account = accounts(:investment)
    AccountProvider.create!(account: account, provider: snaptrade_accounts(:fidelity_401k))
    AccountProvider.create!(account: account, provider: trading212_accounts(:main_account))

    entry = Entry.new(name: "Manual value update", account: account.reload)
    assert_equal "Synced value", Valuation.new(kind: "reconciliation").display_name(entry)
  end

  test "every provider has a brand name" do
    Provider::Factory.registered_adapters.each do |adapter|
      name = adapter.allocate.provider_name
      assert Provider::Metadata.for(name)[:name].present?, "#{adapter} declares no name for #{name}"
    end
  end

  test "keeps the manual name on a manual account and the anchor names on a linked one" do
    assert_equal "Manual balance update",
      Valuation.new(kind: "reconciliation").display_name(Entry.new(name: "Manual balance update", account: accounts(:depository)))
    assert_equal "Current balance",
      Valuation.new(kind: "current_anchor").display_name(Entry.new(name: "Current balance", account: accounts(:connected)))
  end

  test "preserves custom valuation names when rendering" do
    entry = Entry.new(name: "Réévaluation annuelle", account: accounts(:investment))
    valuation = Valuation.new(kind: "reconciliation")

    assert_equal "Réévaluation annuelle", valuation.display_name(entry)
  end

  test "uses the existing localized opening balance when the new name is unavailable" do
    entry = Entry.new(name: "Opening balance", account: accounts(:depository))
    valuation = Valuation.new(kind: "opening_anchor")

    I18n.with_locale(:de) do
      assert_equal "Eröffnungssaldo", valuation.display_name(entry)
    end
  end
end
