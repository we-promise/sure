require "test_helper"

# The account-identity rules of the MoneyMoney wizard: an IBAN is proof that two
# accounts are the same one, a name is only ever a suggestion, and the person
# decides between linking, creating and leaving the account out.
class Import::MoneyMoneyAccountMappingTest < ActiveSupport::TestCase
  IBAN = "NL58BUNQ2070945626".freeze

  setup do
    @family = families(:empty)
    @import = @family.imports.create!(type: "MoneyMoneyImport")
  end

  test "an IBAN match preselects the bank's account even when the names differ" do
    # bunq calls it Sparkonto, MoneyMoney calls it Savings: the name never
    # matched, the IBAN always did. This is the pair that produced the duplicate.
    sparkonto = build_account("Sparkonto")
    link_provider_account(sparkonto, IBAN)
    prepare_accounts("Savings" => IBAN)

    mapping = mapping_for("Savings")

    assert_equal sparkonto, mapping.mappable, "the IBAN must preselect the account"
    assert_equal sparkonto, mapping.suggested_target
    assert_equal "iban", mapping.suggestion_source
    assert_equal "link", mapping.disposition
  end

  test "an IBAN already recorded in the account notes is matched too" do
    sparkonto = build_account("Sparkonto", notes: "IBAN #{IBAN} · BIC BUNQNL2A · Konto 2070945626")
    prepare_accounts("Savings" => IBAN)

    assert_equal sparkonto, mapping_for("Savings").mappable
  end

  # An account created by the first import only kept its IBAN in the notes, so
  # a second upload has to find it there as well.
  test "the iban comparison ignores spacing and case" do
    sparkonto = build_account("Sparkonto")
    link_provider_account(sparkonto, "NL58 BUNQ 2070 9456 26")
    prepare_accounts("Savings" => IBAN.downcase)

    assert_equal sparkonto, mapping_for("Savings").mappable
  end

  test "two accounts with the same IBAN are ambiguous and suggest nothing" do
    link_provider_account(build_account("Sparkonto"), IBAN)
    link_provider_account(build_account("Sparkonto alt"), IBAN)
    prepare_accounts("Savings" => IBAN)

    mapping = mapping_for("Savings")

    assert_nil mapping.suggested_target, "two owners are as undecidable as none"
    assert_nil mapping.mappable
  end

  test "a name match is only a suggestion, never a stored target" do
    existing = build_account("Lebensmittel")
    prepare_accounts("Lebensmittel" => nil)

    mapping = mapping_for("Lebensmittel")

    assert_equal existing, mapping.suggested_target
    assert_equal "name", mapping.suggestion_source
    assert_nil mapping.mappable, "a name is not proof of identity"
  end

  test "ignoring an account is possible even when the iban matches" do
    sparkonto = build_account("Sparkonto")
    link_provider_account(sparkonto, IBAN)
    prepare_accounts("Savings" => IBAN)
    mapping = mapping_for("Savings")

    @import.apply_account_choices!(
      { mapping.id => { disposition: "ignore", target_id: sparkonto.id.to_s } },
      target_accounts: @family.accounts
    )

    assert_equal "ignore", mapping.reload.disposition
    assert mapping.ignore?
    assert_nil mapping.mappable
    assert_nil mapping.iban_conflict, "an ignored row cannot duplicate anything"
    assert_empty @import.account_targets
    assert_equal [ mapping.key ], @import.excluded_account_source_ids
    assert_empty @import.new_account_source_ids
  end

  test "an explicit new account for an owned iban is refused, naming the account" do
    build_account("Sparkonto").tap { |account| link_provider_account(account, IBAN) }
    prepare_accounts("Savings" => IBAN)
    mapping = mapping_for("Savings")

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @import.apply_account_choices!(
        { mapping.id => { disposition: "new" } },
        target_accounts: @family.accounts
      )
    end

    assert_match "Sparkonto", error.message
    assert_match IBAN, error.message
    assert_equal "link", mapping.reload.disposition, "nothing is written when the choice is refused"
  end

  test "the conflict is reported outside the wizard too" do
    build_account("Sparkonto").tap { |account| link_provider_account(account, IBAN) }
    prepare_accounts("Savings" => IBAN)
    mapping = mapping_for("Savings")
    mapping.update!(value: mapping.choices.merge("disposition" => "new", "target" => "new"))

    assert_equal [ { "account" => "Savings", "iban" => IBAN, "conflicts_with" => "Sparkonto" } ],
      @import.iban_conflicts
  end

  test "a new account for an IBAN nobody owns stays allowed" do
    build_account("Sparkonto")
    prepare_accounts("Girokonto ING" => "DE38370190001010547168")
    mapping = mapping_for("Girokonto ING")

    @import.apply_account_choices!(
      { mapping.id => { disposition: "new" } },
      target_accounts: @family.accounts
    )

    assert_equal "new", mapping.reload.disposition
    assert_equal [ mapping.key ], @import.new_account_source_ids
    assert_empty @import.iban_conflicts
  end

  # The 12 mapping rows of the production import only know `target` and
  # `include`; they must keep their meaning.
  test "a row written before the disposition model still links" do
    sparkonto = build_account("Sparkonto")
    mapping = @import.account_mappings.create!(
      key: "mm-account-1",
      value: { "name" => "Savings", "include" => true, "target" => "existing" }
    )
    mapping.update!(mappable: sparkonto)

    assert_equal "link", mapping.disposition
    assert_equal({ "mm-account-1" => sparkonto }, @import.account_targets)
  end

  test "a row written before the disposition model still ignores" do
    mapping = @import.account_mappings.create!(
      key: "mm-account-1",
      value: { "name" => "Savings", "include" => false, "target" => nil }
    )

    assert_equal "ignore", mapping.disposition
    assert_equal [ "mm-account-1" ], @import.excluded_account_source_ids
  end

  # The IBAN lookup is not bunq-specific: every provider account that carries an
  # account number answers it, so a second bank needs no new code path.
  test "a non-bunq provider account number matches the IBAN too" do
    account = build_account("Brokerage")
    provider_account = SnaptradeAccount.create!(
      snaptrade_item: snaptrade_items(:configured_item), name: "Brokerage",
      currency: "EUR", account_number: IBAN
    )
    AccountProvider.create!(account: account, provider: provider_account)

    prepare_accounts("Savings" => IBAN)

    assert_equal account, mapping_for("Savings").mappable
  end

  # The wizard asks every row explicitly. An unanswered row must not become
  # "create an account" just because the form was submitted untouched.
  test "an unanswered row is refused instead of creating an account" do
    prepare_accounts("Lebensmittel" => nil)
    mapping = mapping_for("Lebensmittel")
    account_count = @family.accounts.count

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @import.apply_account_choices!(
        { mapping.id => { target_id: "" } },
        target_accounts: @family.accounts,
        require_disposition: true
      )
    end

    assert_match "Lebensmittel", error.message
    assert_equal account_count, @family.accounts.count
    assert_nil mapping.reload.choices["disposition"], "nothing was decided"
    assert_empty @import.new_account_source_ids
  end

  test "linking without choosing an account is refused too" do
    build_account("Sparkonto")
    prepare_accounts("Lebensmittel" => nil)
    mapping = mapping_for("Lebensmittel")

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @import.apply_account_choices!(
        { mapping.id => { disposition: "link", target_id: "" } },
        target_accounts: @family.accounts,
        require_disposition: true
      )
    end

    assert_match "Lebensmittel", error.message
    assert_equal "new", mapping.reload.disposition, "nothing is written when the row is refused"
  end

  private
    def build_account(name, notes: nil)
      @family.accounts.create!(
        name: name, currency: "EUR", balance: 0, notes: notes, accountable: Depository.new
      )
    end

    def link_provider_account(account, account_number)
      item = @family.bunq_items.create!(name: "bunq", api_key: "test_key")
      bunq_account = BunqAccount.create!(
        bunq_item: item, name: account.name, account_number: account_number, currency: "EUR"
      )
      bunq_account.ensure_account_provider!(account)
    end

    # The converter's own path: account records in, mappings out.
    def prepare_accounts(names_to_ibans)
      records = names_to_ibans.each_with_index.map do |(name, iban), index|
        {
          "type" => "Account",
          "data" => {
            "id" => "mm-account-#{index + 1}", "name" => name, "currency" => "EUR",
            "balance" => "0.0", "cash_balance" => "0.0",
            "accountable_type" => "Depository", "accountable" => {},
            "iban" => iban, "account_number" => nil, "bic" => nil,
            "institution_name" => nil, "notes" => nil, "status" => "active"
          }
        }
      end
      @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
      @import.prepare_account_mappings!
    end

    def mapping_for(name)
      @import.account_mappings.detect { |mapping| mapping.account_name == name }
    end
end
