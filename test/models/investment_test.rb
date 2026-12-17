require "test_helper"

class InvestmentTest < ActiveSupport::TestCase
  # Tax treatment derivation tests

  test "tax_treatment returns tax_deferred for US retirement accounts" do
    %w[401k 403b 457b tsp ira sep_ira simple_ira].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  test "tax_treatment returns tax_exempt for Roth accounts" do
    %w[roth_401k roth_ira].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_exempt, investment.tax_treatment, "Expected #{subtype} to be tax_exempt"
    end
  end

  test "tax_treatment covers Polish IKE and IKZE wrappers" do
    assert_equal :tax_exempt, Investment.new(subtype: "ike").tax_treatment
    assert_equal :tax_deferred, Investment.new(subtype: "ikze").tax_treatment
  end

  test "tax_treatment returns tax_advantaged for special accounts" do
    %w[529_plan hsa].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_advantaged, investment.tax_treatment, "Expected #{subtype} to be tax_advantaged"
    end
  end

  test "tax_treatment returns taxable for standard accounts" do
    %w[brokerage cash_management mutual_fund angel trust ugma utma other].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :taxable, investment.tax_treatment, "Expected #{subtype} to be taxable"
    end
  end

  test "tax_treatment returns taxable for nil subtype" do
    investment = Investment.new(subtype: nil)
    assert_equal :taxable, investment.tax_treatment
  end

  test "tax_treatment returns taxable for unknown subtype" do
    investment = Investment.new(subtype: "unknown_type")
    assert_equal :taxable, investment.tax_treatment
  end

  # UK account types

  test "tax_treatment returns tax_exempt for UK ISA accounts" do
    %w[isa lisa].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_exempt, investment.tax_treatment, "Expected #{subtype} to be tax_exempt"
    end
  end

  test "tax_treatment returns tax_deferred for UK pension accounts" do
    %w[sipp workplace_pension_uk].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  # Canadian account types

  test "tax_treatment returns tax_deferred for Canadian retirement accounts" do
    %w[rrsp lira rrif].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  test "tax_treatment returns tax_exempt for Canadian TFSA" do
    investment = Investment.new(subtype: "tfsa")
    assert_equal :tax_exempt, investment.tax_treatment
  end

  test "tax_treatment returns tax_advantaged for Canadian RESP" do
    investment = Investment.new(subtype: "resp")
    assert_equal :tax_advantaged, investment.tax_treatment
  end

  # Australian account types

  test "tax_treatment returns tax_deferred for Australian super accounts" do
    %w[super smsf].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  # European account types

  test "tax_treatment returns tax_deferred for European pension accounts" do
    %w[pillar_3a riester].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  test "tax_treatment returns tax_advantaged for French PEA" do
    investment = Investment.new(subtype: "pea")
    assert_equal :tax_advantaged, investment.tax_treatment
  end

  # French account types

  test "tax_treatment returns tax_exempt for French regulated savings accounts" do
    %w[livret_a ldds lee lep livret_jeune].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_exempt, investment.tax_treatment, "Expected #{subtype} to be tax_exempt"
    end
  end

  test "tax_treatment returns tax_advantaged for French tax-advantaged plans" do
    %w[assurance_vie contrat_de_capitalisation pea pea_pme pee peg pel].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_advantaged, investment.tax_treatment, "Expected #{subtype} to be tax_advantaged"
    end
  end

  test "tax_treatment returns tax_deferred for French retirement plans" do
    %w[per per_individuel per_collectif per_obligatoire].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  test "tax_treatment returns taxable for French taxable accounts" do
    investment = Investment.new(subtype: "cto")
    assert_equal :taxable, investment.tax_treatment
  end

  # Generic account types

  test "tax_treatment returns tax_deferred for generic pension and retirement" do
    %w[pension retirement].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_deferred, investment.tax_treatment, "Expected #{subtype} to be tax_deferred"
    end
  end

  # Subtype metadata tests

  test "all subtypes have required metadata keys" do
    Investment::SUBTYPES.each do |key, metadata|
      assert metadata.key?(:short), "Subtype #{key} missing :short key"
      assert metadata.key?(:long), "Subtype #{key} missing :long key"
      assert metadata.key?(:tax_treatment), "Subtype #{key} missing :tax_treatment key"
      assert metadata.key?(:region), "Subtype #{key} missing :region key"
    end
  end

  test "all subtypes have valid tax_treatment values" do
    valid_treatments = %i[taxable tax_deferred tax_exempt tax_advantaged]

    Investment::SUBTYPES.each do |key, metadata|
      assert_includes valid_treatments, metadata[:tax_treatment],
        "Subtype #{key} has invalid tax_treatment: #{metadata[:tax_treatment]}"
    end
  end

  test "all subtypes have valid region values" do
    valid_regions = [ "us", "uk", "ca", "au", "eu", "fr", "in", nil ]

    Investment::SUBTYPES.each do |key, metadata|
      assert_includes valid_regions, metadata[:region],
        "Subtype #{key} has invalid region: #{metadata[:region]}"
    end
  end

<<<<<<< HEAD
  # India account types

  test "India pension subtypes have tax_advantaged treatment" do
    %w[nps apy epf].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :tax_advantaged, investment.tax_treatment, "Expected #{subtype} to be tax_advantaged"
    end
  end

  test "EPF is an India subtype available to INR users" do
    assert_equal "in", Investment::SUBTYPES.dig("epf", :region)
    assert_equal "Employees' Provident Fund", Investment::SUBTYPES.dig("epf", :long)

    india_group = Investment.subtypes_grouped_for_select(currency: "INR").first[1]
    assert_includes india_group.map(&:last), "epf"
  end

  test "India equity subtypes are taxable" do
    %w[indian_stocks indian_equity indian_etf].each do |subtype|
      investment = Investment.new(subtype: subtype)
      assert_equal :taxable, investment.tax_treatment, "Expected #{subtype} to be taxable"
    end
  end

  test "life insurance is tax_advantaged" do
    investment = Investment.new(subtype: "life_insurance")
    assert_equal :tax_advantaged, investment.tax_treatment
  end

  test "India subtypes all belong to the 'in' region" do
    india_keys = Investment::SUBTYPES.keys.select { |k| Investment::SUBTYPES.dig(k, :region) == "in" }
    assert india_keys.any?, "Expected at least one India subtype"
    india_keys.each do |key|
      assert_equal "in", Investment::SUBTYPES.dig(key, :region), "Expected #{key} to have region 'in'"
    end
  end

  test "subtypes_grouped_for_select places India region first for INR users" do
    grouped = Investment.subtypes_grouped_for_select(currency: "INR")
    assert grouped.any?, "grouped should not be empty"
    first_group_label = grouped.first[0]
    assert_equal I18n.t("accounts.subtype_regions.in"), first_group_label
  end

<<<<<<< HEAD
  test "subtypes_grouped_for_select includes France region when country is FR" do
    grouped = Investment.subtypes_grouped_for_select(currency: "EUR", country: "FR")
    labels = grouped.map(&:first)
    france_label = I18n.t("accounts.subtype_regions.fr")

    assert_includes labels, france_label
    assert_equal france_label, labels.first
  end

  test "subtypes_grouped_for_select prioritizes currency when no country given" do
    grouped = Investment.subtypes_grouped_for_select(currency: "EUR")
    labels = grouped.map(&:first)
    eu_label = I18n.t("accounts.subtype_regions.eu")

    assert_includes labels, eu_label
    assert_equal eu_label, labels.first
  end

  test "subtypes_grouped_for_select includes generic subtypes regardless of country or currency" do
    generic_label = I18n.t("accounts.subtype_regions.generic")

    # FR country, EUR currency
    grouped_fr = Investment.subtypes_grouped_for_select(currency: "EUR", country: "FR")
    assert_includes grouped_fr.map(&:first), generic_label

    # US country, USD currency
    grouped_us = Investment.subtypes_grouped_for_select(currency: "USD", country: "US")
    assert_includes grouped_us.map(&:first), generic_label

    # No country, no currency
    grouped_none = Investment.subtypes_grouped_for_select
    assert_includes grouped_none.map(&:first), generic_label
  end
end
