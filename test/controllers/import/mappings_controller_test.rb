require "test_helper"

class Import::MappingsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)

    @import = imports(:transaction)
  end

  test "updates mapping" do
    mapping = import_mappings(:one)
    new_category = categories(:income)

    patch import_mapping_path(@import, mapping), params: {
      import_mapping: {
        mappable_type: "Category",
        mappable_id: new_category.id,
        key: "Food"
      }
    }

    mapping.reload

    assert_equal new_category, mapping.mappable
    assert_equal "Food", mapping.key

    assert_redirected_to import_confirm_path(@import)
  end

  test "refuses changes once publishing has claimed the import" do
    mapping = import_mappings(:one)
    @import.update!(status: :importing)

    patch import_mapping_path(@import, mapping), params: {
      import_mapping: { mappable_id: categories(:income).id, key: "Food" }
    }

    assert_redirected_to import_path(@import)
    assert_equal "This import is being published or is already done, so it can't be changed.", flash[:alert]
    assert_not_equal categories(:income), mapping.reload.mappable
  end

  # mappable_type and type used to reach `constantize` straight from request
  # params, so any constant in the app could be resolved and have class methods
  # called on it. The mapping row decides both now, whatever the request says.
  test "ignores a mappable_type that is not an importable mapping target" do
    mapping = import_mappings(:one)

    assert_nothing_raised do
      patch import_mapping_path(@import, mapping), params: {
        import_mapping: {
          mappable_type: "User",
          mappable_id: users(:family_admin).id,
          key: "Food"
        }
      }
    end

    assert_redirected_to import_confirm_path(@import)
    assert_nil mapping.reload.mappable
  end

  test "ignores a mapping type that is not an importable mapping class" do
    mapping = import_mappings(:one)

    assert_nothing_raised do
      patch import_mapping_path(@import, mapping), params: {
        import_mapping: {
          type: "Family",
          mappable_type: "Category",
          mappable_id: categories(:income).id,
          key: "Food"
        }
      }
    end

    assert_redirected_to import_confirm_path(@import)
  end

  test "marks the mapping for creation when the picker asks for a new resource" do
    mapping = import_mappings(:one)

    patch import_mapping_path(@import, mapping), params: {
      import_mapping: {
        mappable_type: "Category",
        mappable_id: Import::Mapping::CREATE_NEW_KEY,
        key: "Food"
      }
    }

    mapping.reload
    assert mapping.create_when_empty, "the create-new sentinel must still set create_when_empty"
    assert_nil mapping.mappable
  end

  test "updating a security mapping with a combobox value resolves and assigns the mappable" do
    trade_import = imports(:trade)
    mapping = trade_import.mappings.build(key: "MICROSOFT CORP", type: "Import::SecurityMapping")
    mapping.save!(validate: false) # unresolved mappings persist without a mappable, as sync_mappings does
    msft = securities(:msft)

    patch import_mapping_path(trade_import, mapping), params: {
      import_mapping: {
        type: "Import::SecurityMapping",
        key: "MICROSOFT CORP",
        value: "MSFT|XNAS|"
      }
    }

    mapping.reload

    assert_equal "MSFT|XNAS|", mapping.value
    assert_equal msft, mapping.mappable
    assert_redirected_to import_confirm_path(trade_import)
  end

  test "selecting a different security replaces an existing selection" do
    trade_import = imports(:trade)
    mapping = trade_import.mappings.build(
      key: "MICROSOFT CORP",
      type: "Import::SecurityMapping",
      mappable: securities(:aapl),
      value: "AAPL|XNAS|"
    )
    mapping.save!
    msft = securities(:msft)

    patch import_mapping_path(trade_import, mapping), params: {
      import_mapping: { key: "MICROSOFT CORP", value: "MSFT|XNAS|" }
    }

    mapping.reload

    assert_equal "MSFT|XNAS|", mapping.value
    assert_equal msft, mapping.mappable
    assert_redirected_to import_confirm_path(trade_import)
  end

  test "a selection the provider can't confirm stays unmapped and says why" do
    trade_import = imports(:trade)
    mapping = trade_import.mappings.build(key: "NEWCO HOLDINGS", type: "Import::SecurityMapping")
    mapping.save!(validate: false)
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([])

    patch import_mapping_path(trade_import, mapping), params: {
      import_mapping: { key: "NEWCO HOLDINGS", value: "NEWCO|XNAS|twelve_data" }
    }

    assert_nil mapping.reload.mappable
    assert_redirected_to import_confirm_path(trade_import)
    assert_equal "NEWCO wasn't found on that exchange, so it wasn't mapped. Choose another result.", flash[:alert]
  end

  test "an exchange chosen for a typed ticker picks that listing" do
    trade_import = imports(:trade)
    mapping = trade_import.mappings.build(key: "ABC HOLDINGS", type: "Import::SecurityMapping", value: "ABC")
    mapping.save!(validate: false)
    Security.create!(ticker: "ABC", exchange_operating_mic: "XNAS", name: "ABC Inc")
    london = Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")

    patch import_mapping_path(trade_import, mapping), params: {
      import_mapping: { key: "ABC HOLDINGS", value: "ABC", exchange_operating_mic: "XLON" }
    }

    assert_equal london, mapping.reload.mappable
    assert_nil flash[:alert]
  end

  test "clearing a descriptive-label security selection succeeds and drops the mappable" do
    trade_import = imports(:trade)
    mapping = trade_import.mappings.build(
      key: "MICROSOFT CORP",
      type: "Import::SecurityMapping",
      mappable: securities(:msft)
    )
    mapping.save!(validate: false)

    patch import_mapping_path(trade_import, mapping), params: {
      import_mapping: { type: "Import::SecurityMapping", key: "MICROSOFT CORP", value: "" }
    }

    mapping.reload

    assert_nil mapping.mappable, "clearing must drop the stale security"
    assert_redirected_to import_confirm_path(trade_import)
  end
end
