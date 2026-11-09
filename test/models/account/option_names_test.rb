require "test_helper"

class Account::OptionNamesTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
  end

  test "accounts the sidebar bundles under an institution are named after it" do
    gbp = create_account("GBP", institution: "Wise")
    sgd = create_account("SGD", institution: "Wise")
    alone = create_account("Everyday", institution: "Chase")

    names = Account::OptionNames.new(@family, user: nil)

    assert_equal [ "Wise / GBP", "Wise / SGD", "Everyday" ], [ gbp, sgd, alone ].map { |account| names[account] }
  end

  test "a name that already starts with the institution's is kept" do
    named = create_account("wise USD", institution: "Wise")
    create_account("EUR", institution: "Wise")

    assert_equal "wise USD", Account::OptionNames.new(@family, user: nil)[named]
  end

  test "the institution group's own name is used when one is saved" do
    gbp = create_account("GBP", institution: "Wise")
    create_account("SGD", institution: "Wise")
    @family.institution_groups.create!(key: InstitutionGroup.key_for(gbp), name: "Wise Business")

    assert_equal "Wise Business / GBP", Account::OptionNames.new(@family, user: nil)[gbp]
  end

  # As in the sidebar, which bundles accounts within one account type.
  test "accounts of different types at one institution keep their own names" do
    cash = create_account("GBP", institution: "Wise")
    invested = create_account("Stocks", institution: "Wise", accountable: Investment.new)

    names = Account::OptionNames.new(@family, user: nil)

    assert_equal [ "GBP", "Stocks" ], [ cash, invested ].map { |account| names[account] }
  end

  test "options pair each name with the account's id, in the accounts' order" do
    gbp = create_account("GBP", institution: "Wise")
    sgd = create_account("SGD", institution: "Wise")

    assert_equal [ [ "Wise / SGD", sgd.id ], [ "Wise / GBP", gbp.id ] ],
                 Account::OptionNames.new(@family, user: nil).options_for([ sgd, gbp ])
  end

  private
    def create_account(name, institution:, accountable: Depository.new)
      @family.accounts.create!(name: name, balance: 100, currency: "USD", accountable: accountable, institution_name: institution)
    end
end
