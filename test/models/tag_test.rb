require "test_helper"

class TagTest < ActiveSupport::TestCase
  test "replace and destroy moves the tag and tags nothing twice" do
    old_tag = tags(:one)
    new_tag = tags(:two)

    # The fixture transaction already carries both tags; this one carries
    # only the tag being replaced.
    already_tagged = transactions(:one)
    moved = transactions(:transfer_out)
    moved.taggings.create!(tag: old_tag)

    assert_difference [ "Tag.count", "Tagging.count" ], -1 do
      old_tag.replace_and_destroy!(new_tag)
    end

    assert_equal [ new_tag ], already_tagged.reload.tags.to_a
    assert_equal [ new_tag ], moved.reload.tags.to_a
  end

  # A concurrent writer can give an object the replacement tag after the move's
  # NOT EXISTS check reads, so the move hits the unique index. The merge must
  # retry once, seeing the new row, rather than fail the request.
  test "replace and destroy retries once when a concurrent write hits the unique index" do
    old_tag = tags(:one)
    new_tag = tags(:two)
    moved = transactions(:transfer_out)
    moved.taggings.create!(tag: old_tag)

    conflict = ActiveRecord::RecordNotUnique.new(%(duplicate key value violates unique constraint "index_taggings_unique"))
    calls = 0
    old_tag.define_singleton_method(:move_taggings_to) do |replacement|
      calls += 1
      raise conflict if calls == 1
      super(replacement)
    end

    assert_difference "Tag.count", -1 do
      old_tag.replace_and_destroy!(new_tag)
    end

    assert_equal 2, calls
    assert_equal [ new_tag ], moved.reload.tags.to_a
  end

  # The retry is bounded: a second conflict is raised, and a unique violation
  # on another index is never retried.
  test "replace and destroy retries a tagging conflict once and no other" do
    old_tag = tags(:one)
    new_tag = tags(:two)

    persistent = ActiveRecord::RecordNotUnique.new(%(duplicate key value violates unique constraint "index_taggings_unique"))
    calls = 0
    old_tag.define_singleton_method(:move_taggings_to) { |_replacement| calls += 1; raise persistent }
    assert_raises(ActiveRecord::RecordNotUnique) { old_tag.replace_and_destroy!(new_tag) }
    assert_equal 2, calls, "one retry, then the second conflict is raised"

    other = ActiveRecord::RecordNotUnique.new(%(duplicate key value violates unique constraint "index_tags_on_family_id_and_name"))
    other_calls = 0
    old_tag.define_singleton_method(:move_taggings_to) { |_replacement| other_calls += 1; raise other }
    assert_raises(ActiveRecord::RecordNotUnique) { old_tag.replace_and_destroy!(new_tag) }
    assert_equal 1, other_calls, "another index's violation is not retried"
  end

  # destroy! removes the taggings association it holds. If a caller loaded it
  # before the merge, that list still names the rows the merge just moved.
  test "replace and destroy keeps the moved rows when the source taggings were loaded first" do
    old_tag = tags(:one)
    new_tag = tags(:two)
    moved = transactions(:transfer_out)
    moved_tagging = moved.taggings.create!(tag: old_tag)
    old_tag.taggings.load

    assert_difference "Tagging.count", -1 do
      old_tag.replace_and_destroy!(new_tag)
    end

    assert Tagging.exists?(moved_tagging.id)
    assert_equal [ new_tag ], moved.reload.tags.to_a
  end

  # The unique index treats a missing taggable_type as a value, so the merge
  # has to as well, or it moves the row into a duplicate and fails.
  test "replace and destroy skips a row with no taggable type that the replacement already has" do
    old_tag = tags(:one)
    new_tag = tags(:two)
    taggable_id = transactions(:transfer_out).id
    Tagging.insert_all!([ old_tag, new_tag ].map do |tag|
      { tag_id: tag.id, taggable_id: taggable_id, taggable_type: nil, created_at: Time.current, updated_at: Time.current }
    end)

    old_tag.replace_and_destroy!(new_tag)

    assert_equal [ new_tag.id ], Tagging.where(taggable_id: taggable_id).pluck(:tag_id)
  end

  test "ids_in_use lists only the given tags that are on a transaction" do
    family = families(:dylan_family)
    ids = Tag.ids_in_use(family: family, tag_ids: [ tags(:one).id, tags(:two).id, tags(:three).id ])

    assert_equal({ tags(:one).id => true, tags(:two).id => true }, ids)
    assert_equal({}, Tag.ids_in_use(family: families(:empty), tag_ids: [ tags(:one).id ]))
    assert_equal({}, Tag.ids_in_use(family: family, tag_ids: []))
  end

  test "ids_in_use lists a tag that is only on a security, for its own family only" do
    family = families(:dylan_family)
    other_tag = families(:empty).tags.create!(name: "Their scheme")
    securities(:aapl).set_tags_for(family, [ tags(:three).id ])
    securities(:aapl).set_tags_for(families(:empty), [ other_tag.id ])

    assert_equal({ tags(:three).id => true }, Tag.ids_in_use(family: family, tag_ids: [ tags(:three).id, other_tag.id ]))
  end

  # The unique index folds a missing taggable_type to '', so the merge must
  # treat a NULL type and an empty one as the same object too, or moving the
  # row would hit the index.
  test "replace and destroy treats a missing and an empty taggable type as the same object" do
    old_tag = tags(:one)
    new_tag = tags(:two)
    taggable_id = transactions(:transfer_out).id
    Tagging.insert_all!([
      { tag_id: old_tag.id, taggable_id: taggable_id, taggable_type: nil, created_at: Time.current, updated_at: Time.current },
      { tag_id: new_tag.id, taggable_id: taggable_id, taggable_type: "", created_at: Time.current, updated_at: Time.current }
    ])

    old_tag.replace_and_destroy!(new_tag)

    assert_equal [ new_tag.id ], Tagging.where(taggable_id: taggable_id).pluck(:tag_id)
  end

  test "rejects the reserved Untagged filter sentinel as a name" do
    tag = families(:dylan_family).tags.new(name: Tag::UNTAGGED_FILTER_VALUE, color: "#e99537")

    assert_not tag.valid?
    assert_includes tag.errors[:name], "is reserved"
  end

  test "filter_value returns the sentinel for the synthetic Untagged tag and the name for real tags" do
    assert_equal Tag::UNTAGGED_FILTER_VALUE, Tag.untagged.filter_value
    assert_equal tags(:one).name, tags(:one).filter_value
  end
end
