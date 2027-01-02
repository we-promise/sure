require "test_helper"

class GoalsHelperTest < ActionView::TestCase
  include GoalsHelper

  setup do
    @family = families(:dylan_family)
    @account = Account.create!(
      family: @family, accountable: Depository.new,
      name: "Helper Savings", currency: "USD", balance: 6_000
    )
  end

  test "sums the fixed earmarks other goals hold on the account" do
    build_goal("A", 2_000)
    build_goal("B", 1_500)

    assert_equal BigDecimal("3500"), earmarked_by_other_goals(@account, pooled: pooled)
  end

  # The whole point of the helper: reopening a goal must not count itself.
  test "excludes the goal currently being edited" do
    mine = build_goal("Mine", 5_000)
    build_goal("Theirs", 500)

    assert_equal BigDecimal("500"), earmarked_by_other_goals(@account, pooled: pooled, current_goal: mine)
  end

  test "a goal that does not exist yet excludes nothing" do
    build_goal("Existing", 2_000)
    unsaved = @family.goals.new(name: "New", target_amount: 1_000, currency: "USD")

    assert_equal BigDecimal("2000"), earmarked_by_other_goals(@account, pooled: pooled, current_goal: unsaved)
  end

  test "whole-balance links reserve no fixed slice" do
    build_goal("Whole", nil)

    assert_equal BigDecimal("0"), earmarked_by_other_goals(@account, pooled: pooled)
  end

  test "an account no goal touches has nothing earmarked" do
    untouched = Account.create!(
      family: @family, accountable: Depository.new,
      name: "Untouched", currency: "USD", balance: 1_000
    )

    assert_equal BigDecimal("0"), earmarked_by_other_goals(untouched, pooled: pooled)
  end

  # Depends on Lot B1: both released states drop out of the pool, so neither
  # can inflate the headroom warning.
  test "archived and completed goals are absent from the pool" do
    archived = build_goal("Archived", 1_000)
    completed = build_goal("Completed", 1_000)
    build_goal("Live", 750)

    archived.archive!
    completed.complete!

    assert_equal BigDecimal("750"), earmarked_by_other_goals(@account, pooled: pooled)
  end


  # A whole-account link carries a nil allocation, so it sums to zero — the
  # figure alone cannot tell "nobody else claims this account" from "another
  # goal claims all of it". The second refuses a blank allocation at the door,
  # so a form that reads them the same way promises something it cannot keep.
  test "a whole-account claim is invisible to the sum but not to the predicate" do
    build_goal("Whole", nil)

    assert_equal BigDecimal("0"), earmarked_by_other_goals(@account, pooled: pooled)
    assert whole_account_claimed_by_other_goals?(@account, pooled: pooled)
  end

  test "fixed earmarks alone leave the account unclaimed as a whole" do
    build_goal("A", 2_000)

    assert_not whole_account_claimed_by_other_goals?(@account, pooled: pooled)
  end

  # The goal being edited never counts against itself, on either reading.
  test "the goal being edited is excluded from the whole-account check" do
    mine = build_goal("Mine", nil)

    assert_not whole_account_claimed_by_other_goals?(@account, pooled: pooled, current_goal: mine)
  end

  test "the account count comes with the locale that supplied it" do
    with_translations(
      en: { one: "1 account", other: "%{count} accounts" },
      vi: { other: "%{count} translated" }
    ) do
      I18n.with_locale(:vi) do
        assert_equal({ locale: :vi, forms: { other: "%{count} translated" } }, goal_account_count_translation)
      end
    end
  end

  test "an untranslated account count falls back to English forms and rules" do
    with_translations(en: { one: "1 account", other: "%{count} accounts" }, vi: nil) do
      I18n.with_locale(:vi) do
        assert_equal(
          { locale: :en, forms: { one: "1 account", other: "%{count} accounts" } },
          goal_account_count_translation
        )
      end
    end
  end

  test "the account count skips a fallback parent that is not an available locale" do
    with_translations(en: { one: "1 account", other: "%{count} accounts" }, "pt-BR": nil) do
      assert_includes I18n.fallbacks[:"pt-BR"], :pt
      assert_not_includes I18n.available_locales, :pt

      I18n.with_locale(:"pt-BR") do
        assert_equal :en, goal_account_count_translation[:locale]
      end
    end
  end

  # The hint fills {accounts} with the whole phrase, noun included.
  test "the pace hint does not repeat the account noun around the count" do
    { tr: "hesap", uk: "рахунк" }.each do |locale, noun|
      hint = I18n.t("goals.form.suggested_with_date", locale: locale, fallback: false)

      assert_includes hint, "{accounts}"
      assert_not_includes hint, noun
    end
  end

  private
    # A catalog of its own, so translating the real files can't change what
    # these tests cover. A nil value is a locale without the account forms.
    def with_translations(forms_by_locale)
      original_backend, original_locales = I18n.backend, I18n.available_locales
      # Without this, the first lookup also loads the real locale files.
      backend = I18n::Backend::Simple.new
      backend.define_singleton_method(:init_translations) { }
      forms_by_locale.each do |locale, forms|
        goal_card = forms ? { accounts: forms } : { left: "left" }
        backend.store_translations(locale, goals: { goal_card: goal_card })
      end
      I18n.backend, I18n.available_locales = backend, forms_by_locale.keys
      yield
    ensure
      I18n.backend, I18n.available_locales = original_backend, original_locales
    end

    def build_goal(name, allocated)
      @family.goals.create!(name: name, target_amount: 10_000, currency: "USD") do |g|
        g.goal_accounts.build(account: @account, allocated_amount: allocated)
      end
    end

    def pooled
      Goal.pooled_allocations_for(@family)
    end
end
