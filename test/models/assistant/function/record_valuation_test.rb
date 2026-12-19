require "test_helper"

class Assistant::Function::RecordValuationTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @account = accounts(:other_asset)
    @function = Assistant::Function::RecordValuation.new(@user)
    @source = "Appraisal report 2024-06-30 (grade: A)"
  end

  test "records a valuation and stores the citation on the entry" do
    result = nil

    assert_difference "@account.entries.valuations.count", 1 do
      result = @function.call(params)
    end

    assert result[:success]
    assert_not result[:replaced_existing]
    assert_equal "A", result[:provenance][:grade]

    entry = Entry.find(result[:entry_id])
    assert_equal @source, entry.notes
    assert_equal 1234.56.to_d, entry.amount
  end

  test "flags when an existing valuation on the same date is replaced" do
    @function.call(params)

    result = @function.call(params(amount: 2000))

    assert result[:success]
    assert result[:replaced_existing]
  end

  test "replaces reconciliation notes without touching a same-day cash anchor" do
    anchor = @account.entries.create!(date: Date.new(2024, 6, 30), name: "Cash", amount: 10,
      currency: @account.currency, notes: "Cash baseline", entryable: Valuation.new(kind: :cash_anchor))

    first = @function.call(params(replace_notes: nil))
    assert first[:success]
    assert_not first[:replaced_existing]
    assert_not_equal anchor.id, first[:entry_id]

    result = @function.call(params(source: revised_source, replace_notes: @source))
    assert result[:success]
    assert result[:replaced_existing]
    assert_equal first[:entry_id], result[:entry_id]
    assert_equal revised_source, result[:notes]
    assert_equal "Cash baseline", anchor.reload.notes
    assert_equal 10.to_d, anchor.amount
  end

  test "preserves a human note when replacing a valuation" do
    first = @function.call(params)
    Entry.find(first[:entry_id]).update!(notes: "Appraiser said the roof needs work")

    result = @function.call(params(amount: 2000))

    notes = Entry.find(result[:entry_id]).notes
    assert_includes notes, "Appraiser said the roof needs work"
    assert_includes notes, @source
  end

  test "re-recording with the same citation does not stack it" do
    @function.call(params)
    @function.call(params(amount: 2000))
    result = @function.call(params(amount: 3000))

    notes = Entry.find(result[:entry_id]).notes
    assert_equal @source, notes
  end

  test "appends a changed citation so the provenance trail survives" do
    first = @function.call(params)
    revised = "Revised appraisal 2024-07-15 (grade: A)"

    result = @function.call(params(source: revised))

    notes = Entry.find(result[:entry_id]).notes
    assert_includes notes, @source
    assert_includes notes, revised
    assert_equal first[:entry_id], result[:entry_id]
  end

  test "rejects a citation that does not follow the grammar" do
    result = @function.call(params(source: "estimated: pulled from a spreadsheet"))

    assert_not result[:success]
    assert_equal "invalid_source_citation", result[:error]
    assert_match(/reliability grade/, result[:message])
  end

  test "rejects a missing citation" do
    result = @function.call(params(source: ""))

    assert_not result[:success]
    assert_equal "invalid_source_citation", result[:error]
  end

  test "reports a failed reconciliation and creates no entry" do
    failure = OpenStruct.new(success?: false, error_message: "Balance is invalid")
    Account.any_instance.stubs(:create_reconciliation).returns(failure)

    result = nil
    assert_no_difference "@account.entries.valuations.count" do
      result = @function.call(params)
    end

    assert_not result[:success]
    assert_equal "valuation_failed", result[:error]
    assert_equal "Balance is invalid", result[:message]
  end

  test "rejects an unparseable date" do
    result = @function.call(params(date: "June 30th"))

    assert_not result[:success]
    assert_equal "invalid_date", result[:error]
  end

  test "rejects a non-numeric amount" do
    result = @function.call(params(amount: "a lot"))

    assert_not result[:success]
    assert_equal "invalid_amount", result[:error]
  end

  test "rejects an account the user cannot write to" do
    result = Assistant::Function::RecordValuation.new(users(:family_member)).call(params)

    assert_not result[:success]
    assert_equal "account_not_found", result[:error]
  end

  test "accepts an estimated citation carrying a grade" do
    result = @function.call(params(source: "estimated: linear interpolation over 2024-01 / 2024-12 anchors (grade: C)"))

    assert result[:success]
    assert result[:provenance][:estimated]
    assert_equal "C", result[:provenance][:grade]
  end

  test "replaces the notes with the new citation when they match what was read" do
    first = @function.call(params)

    result = @function.call(params(amount: 2000, source: revised_source, replace_notes: @source))

    assert result[:success]
    assert_equal first[:entry_id], result[:entry_id]
    assert_equal revised_source, result[:notes]
    entry = Entry.find(result[:entry_id])
    assert_equal revised_source, entry.notes
    assert_equal 2000.to_d, entry.amount
  end

  test "replaces stacked citations and a person's note when they are passed back exactly" do
    first = @function.call(params)
    stored = "#{@source}\n\nOlder appraisal 2024-05-01 (grade: B)\n\nAppraiser said the roof needs work"
    Entry.find(first[:entry_id]).update!(notes: stored)

    result = @function.call(params(source: revised_source, replace_notes: "  #{stored}\n"))

    assert result[:success]
    assert_equal revised_source, Entry.find(first[:entry_id]).notes
  end

  test "matches a note saved with CRLF line endings against the same note with LF" do
    first = @function.call(params)
    Entry.find(first[:entry_id]).update!(notes: "Appraisal pending\r\nRoof needs work")

    result = @function.call(params(source: revised_source, replace_notes: "Appraisal pending\nRoof needs work"))

    assert result[:success]
    assert_equal revised_source, Entry.find(first[:entry_id]).notes
  end

  test "refuses and records nothing when a person edited the notes since they were read" do
    first = @function.call(params)
    edited = "#{@source}\n\nAppraiser said the roof needs work"
    Entry.find(first[:entry_id]).update!(notes: edited)

    result = nil
    assert_no_difference "@account.entries.valuations.count" do
      result = @function.call(params(amount: 2000, source: revised_source, replace_notes: @source))
    end

    assert_not result[:success]
    assert_equal "notes_changed", result[:error]
    assert_equal edited, result[:current_notes]
    entry = Entry.find(first[:entry_id])
    assert_equal edited, entry.notes
    assert_equal 1234.56.to_d, entry.amount
  end

  # One statement, so a note or date a person changes in between can't be
  # missed: the database re-checks the date on the locked row.
  test "finds and locks the date's valuation in one statement before comparing" do
    @function.call(params)

    assert_queries_match(/FROM "entries" WHERE .*"entries"\."date" = .* FOR UPDATE/, count: 1) do
      @function.call(params(source: revised_source, replace_notes: @source))
    end
  end

  test "refuses when a valuation with notes reaches the date after the lookup found none" do
    moved = Entry.find(@function.call(params(date: "2024-05-31"))[:entry_id])
    moved.update!(notes: "Appraiser said the roof needs work")
    @function.stubs(:find_valuation).returns(nil)
    Entry.where(id: moved.id).update_all(date: Date.new(2024, 6, 30))

    result = @function.call(params(amount: 2000, replace_notes: nil))

    assert_equal "notes_changed", result[:error]
    assert_equal "Appraiser said the roof needs work", result[:current_notes]
    moved.reload
    assert_equal "Appraiser said the roof needs work", moved.notes
    assert_equal 1234.56.to_d, moved.amount
  end

  test "a retry succeeds when the new citation contains a carriage return" do
    @function.call(params)
    replacement = params(source: "Updated appraisal\rRoof repaired (grade: A)", replace_notes: @source)
    first = @function.call(replacement)
    assert first[:success]

    result = @function.call(replacement)

    assert result[:success]
  end

  test "an empty or null replace_notes does not clear a stored note" do
    first = @function.call(params)

    [ "", nil ].each do |value|
      result = @function.call(params(source: revised_source, replace_notes: value))

      assert_equal "notes_changed", result[:error], value.inspect
      assert_equal @source, result[:current_notes]
    end

    assert_equal @source, Entry.find(first[:entry_id]).notes
  end

  test "on a date without a valuation, null records as usual and a note is refused" do
    result = nil
    assert_no_difference "@account.entries.valuations.count" do
      result = @function.call(params(replace_notes: "An old citation (grade: B)"))
    end

    assert_equal "notes_changed", result[:error]
    assert_nil result[:current_notes]
    assert_match(/no valuation on 2024-06-30/, result[:message])

    result = @function.call(params(replace_notes: nil))

    assert result[:success]
    assert_equal @source, Entry.find(result[:entry_id]).notes
  end

  test "a retried replacement succeeds once the notes already are the new citation" do
    @function.call(params)
    replacement = params(amount: 2000, source: revised_source, replace_notes: @source)
    @function.call(replacement)

    result = @function.call(replacement)

    assert result[:success]
    assert_equal revised_source, Entry.find(result[:entry_id]).notes
  end

  private
    def revised_source
      "estimated: rebased on the corrected purchase date (grade: C)"
    end

    def params(overrides = {})
      {
        "account_id" => @account.id,
        "date" => "2024-06-30",
        "amount" => 1234.56,
        "source" => @source
      }.merge(overrides.transform_keys(&:to_s))
    end
end
