require "test_helper"

class ImportProfileTest < ActiveSupport::TestCase
  # Every setting a profile stores, each at a value no import starts with.
  SETTINGS = {
    "date_col_label" => "Booked", "amount_col_label" => "Value", "name_col_label" => "Payee",
    "category_col_label" => "Group", "tags_col_label" => "Labels", "account_col_label" => "Wallet",
    "qty_col_label" => "Units", "ticker_col_label" => "Symbol", "price_col_label" => "Rate",
    "entity_type_col_label" => "Direction", "notes_col_label" => "Memo", "currency_col_label" => "Ccy",
    "exchange_operating_mic_col_label" => "Venue",
    "date_format" => "%d.%m.%Y", "signage_convention" => "inflows_negative", "number_format" => "1.234,56",
    "rows_to_skip" => 2,
    "amount_type_strategy" => "custom_column", "amount_type_identifier_value" => "Card", "amount_type_inflow_value" => "Credit"
  }.freeze

  setup do
    @family = families(:dylan_family)
    @source = @family.imports.create!(type: "TransactionImport", account: accounts(:depository), **SETTINGS)
  end

  test "a profile saved from one import sets all 20 settings on an import into another account" do
    profile = save_profile
    target = @family.imports.create!(type: "TransactionImport", account: accounts(:credit_card))
    SETTINGS.each { |key, value| assert_not_equal value, target[key], "precondition: #{key} differs" }

    target.apply_profile!(profile.reload)

    assert_equal 20, SETTINGS.size
    assert_equal SETTINGS, target.reload.attributes.slice(*SETTINGS.keys)
    assert_equal accounts(:credit_card), target.account
  end

  test "a setting the profile's import left empty clears the target's" do
    blank = @family.imports.create!(type: "TransactionImport", date_col_label: "Booked")
    profile = save_profile(import: blank)
    target = @family.imports.create!(type: "TransactionImport", **SETTINGS)

    target.apply_profile!(profile)

    assert_nil target.reload.notes_col_label
    assert_equal "signed_amount", target.amount_type_strategy
  end

  test "a profile leaves the target's column separator and value mappings alone" do
    @source.update!(col_sep: ";")
    Import::CategoryMapping.create!(import: @source, key: "Food", mappable: categories(:food_and_drink))
    target = @family.imports.create!(type: "TransactionImport")
    mapping = Import::CategoryMapping.create!(import: target, key: "Eating out", mappable: categories(:food_and_drink))

    assert_no_changes -> { target.mappings.reload.map(&:attributes) } do
      target.apply_profile!(save_profile)
    end

    assert_equal [ mapping ], target.mappings.to_a
    assert_equal ",", target.reload.col_sep
  end

  test "a later change to the import it was saved from does not change the profile" do
    profile = save_profile

    @source.update!(date_col_label: "Settled")
    assert_equal "Booked", profile.reload.settings["date_col_label"]

    @source.destroy!
    assert ImportProfile.exists?(profile.id)
  end

  test "a Sure export keeps its own settings whichever profile is applied" do
    target = @family.imports.create!(type: "TransactionImport", raw_file_str: <<~CSV)
      Date,account_name,amount,name,category,tags,notes,currency
      2024-05-15,Checking,42.5,Grocery,,,,USD
      2024-05-16,Checking,10,Cafe,,,,USD
      2024-05-17,Checking,12,Bakery,,,,USD
    CSV

    target.apply_profile!(save_profile(settings: { "signage_convention" => "inflows_positive" }))

    target.reload
    TransactionImport::SURE_EXPORT_SETTINGS.each { |key, value| assert_equal value, target[key], key }
    assert_equal "Date", target.date_col_label
    assert_equal "amount", target.amount_col_label
  end

  test "another bank's file takes the profile's settings" do
    target = @family.imports.create!(type: "TransactionImport", raw_file_str: <<~CSV)
      Statement
      May
      Booked,Value,Payee,Direction
      15.05.2024,"42,50",Grocery,Debit
    CSV

    target.apply_profile!(save_profile)

    assert_equal SETTINGS, target.reload.attributes.slice(*SETTINGS.keys)
  end

  test "a profile applies to other import types too" do
    source = @family.imports.create!(type: "TradeImport", qty_col_label: "Units", signage_convention: "inflows_negative")
    target = imports(:trade)

    target.apply_profile!(save_profile(import: source))

    assert_equal "Units", target.reload.qty_col_label
    assert_equal "inflows_negative", target.signage_convention
  end

  # A row keeps its amount as the file had it and takes its sign from the
  # import, so rows kept across a change of convention would publish flipped.
  test "rows read with the old settings are dropped, so the import cannot be published until it is configured again" do
    target = configured_import
    assert target.publishable?
    assert_equal(-10, target.rows.sole.signed_amount)

    source = @family.imports.create!(type: "TransactionImport", date_col_label: "date", amount_col_label: "amount",
                                     date_format: "%Y-%m-%d", signage_convention: "inflows_negative")
    target.apply_profile!(save_profile(import: source))

    assert_empty target.reload.rows
    assert_equal 0, target.rows_count
    assert_not target.publishable?
    assert_raises(Import::NotPublishableError) { target.publish_later(user: users(:family_admin)) }

    target.generate_rows_from_csv
    assert_equal 10, target.reload.rows.sole.signed_amount
  end

  test "an import that has already read its file reads it again with the profile's skipped rows" do
    target = @family.imports.create!(type: "TransactionImport", name_col_label: "name", raw_file_str: "Exported,May\ndate,amount,name\n2024-05-15,10,Cafe\n")
    headers = target.csv_headers.compact
    target.csv_sample
    target.generate_rows_from_csv
    source = @family.imports.create!(type: "TransactionImport", name_col_label: "name", rows_to_skip: 1, date_format: "%Y-%m-%d")

    target.apply_profile!(save_profile(import: source))
    target.generate_rows_from_csv

    assert_equal %w[Exported May], headers
    assert_equal %w[date amount name], target.csv_headers
    assert_equal "Cafe", target.csv_sample.sole["name"]
    assert_equal [ "Cafe" ], target.rows.reload.map(&:name)
  end

  test "a profile the import cannot take leaves its rows and settings alone" do
    target = configured_import

    assert_no_changes -> { [ target.reload.attributes, target.rows.ids ] } do
      assert_raises(ActiveRecord::RecordInvalid) { target.apply_profile!(save_profile) }
    end
  end

  test "a profile applies only before the import is published" do
    source = @family.imports.create!(type: "TransactionImport", date_col_label: "Booked")
    profile = save_profile(import: source)

    Import.statuses.each_key do |status|
      target = configured_import
      target.update!(status: status)

      if status.in?(%w[pending failed])
        target.apply_profile!(profile)
        assert_equal "Booked", target.reload.date_col_label, status
      else
        assert_no_changes -> { [ target.reload.attributes, target.rows.ids ] }, status do
          assert_raises(Import::AlreadyClaimedError, status) { target.apply_profile!(profile) }
        end
      end
    end
  end

  test "an import claimed by another request since it was loaded is refused" do
    profile = save_profile(import: @family.imports.create!(type: "TransactionImport"))
    target = configured_import
    Import.find(target.id).update!(status: :importing)
    assert target.pending?, "precondition: the loaded copy is stale"

    assert_no_changes -> { Import.find(target.id).attributes } do
      assert_raises(Import::AlreadyClaimedError) { target.apply_profile!(profile) }
    end
  end

  test "a profile for another import type is refused" do
    profile = save_profile

    assert_no_changes -> { imports(:trade).reload.attributes } do
      assert_raises(ArgumentError) { imports(:trade).apply_profile!(profile) }
    end
  end

  test "another family's profile is refused" do
    target = families(:empty).imports.create!(type: "TransactionImport")

    assert_no_changes -> { target.reload.attributes } do
      assert_raises(ArgumentError) { target.apply_profile!(save_profile) }
    end
  end

  test "a name is used once per family and import type" do
    save_profile(name: "Broker A")

    duplicate = ImportProfile.from_import(@source, name: " Broker A ")
    assert_not duplicate.valid?
    assert duplicate.errors.of_kind?(:name, :taken)

    assert ImportProfile.from_import(imports(:trade), name: "Broker A").valid?
    assert ImportProfile.from_import(families(:empty).imports.create!(type: "TransactionImport"), name: "Broker A").valid?
  end

  test "the database refuses a duplicate name" do
    save_profile(name: "Broker A")

    assert_raises(ActiveRecord::RecordNotUnique) do
      ImportProfile.from_import(@source, name: "Broker A").save!(validate: false)
    end
  end

  test "a name is required and at most 100 characters" do
    assert_not ImportProfile.from_import(@source, name: " ").valid?
    assert_not ImportProfile.from_import(@source, name: "a" * 101).valid?
    assert ImportProfile.from_import(@source, name: "a" * 100).valid?
  end

  test "only import types with columns to configure have profiles" do
    with_columns = Dir[Rails.root.join("app/views/import/configurations/_*_import.html.erb")].select { |path| File.read(path).include?("form.select") }
    assert_equal with_columns.map { |path| File.basename(path, ".html.erb").delete_prefix("_").camelize }.sort, ImportProfile::IMPORT_TYPES.sort

    [ "Import", "PdfImport", nil ].each do |type|
      assert_not ImportProfile.new(family: @family, name: "Broker A", import_type: type).valid?, type.inspect
    end
    assert ImportProfile.new(family: @family, name: "Broker A", import_type: "TradeImport").valid?
  end

  # Their columns are fixed, so there is nothing to choose and nothing to save.
  %w[RuleImport CategoryImport MerchantImport].each do |type|
    test "a #{type} cannot be saved as a profile" do
      profile = ImportProfile.from_import(@family.imports.create!(type: type), name: "Broker A")

      assert_not profile.save
      assert profile.errors.of_kind?(:import_type, :inclusion)
    end
  end

  test "deleting a family deletes its profiles" do
    family = Family.create!(name: "Profiles", currency: "USD")
    profile = save_profile(import: family.imports.create!(type: "TransactionImport"))

    family.destroy!

    assert_not ImportProfile.exists?(profile.id)
  end

  private
    # One row of 10.00 coming in, ready to publish.
    def configured_import
      import = @family.imports.create!(type: "TransactionImport", account: accounts(:depository), date_format: "%Y-%m-%d",
                                       date_col_label: "date", amount_col_label: "amount", raw_file_str: "date,amount\n2024-05-15,10\n")
      import.generate_rows_from_csv
      import.sync_mappings
      import.reload
    end

    def save_profile(import: @source, name: "Broker A", settings: {})
      ImportProfile.from_import(import, name: name).tap do |profile|
        profile.settings = profile.settings.merge(settings)
        profile.save!
      end
    end
end
