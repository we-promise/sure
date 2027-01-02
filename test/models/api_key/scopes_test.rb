require "test_helper"

class ApiKey::ScopesTest < ActiveSupport::TestCase
  test "accepts one full-access scope or one supported scope per area" do
    [ %w[read], %w[read_write], %w[budgets:read], %w[transactions:write accounts:read] ].each do |scopes|
      assert ApiKey::Scopes.new(scopes).valid?, scopes.inspect
    end
  end

  test "rejects unknown, unsupported, repeated and mixed scopes" do
    [ nil, [], [ "" ], %w[read read_write], %w[read accounts:read], %w[admin:read], %w[accounts:admin], %w[accounts],
      %w[budgets:write], %w[accounts:read accounts:write], %w[any:read] ].each do |scopes|
      assert_not ApiKey::Scopes.new(scopes).valid?, scopes.inspect
    end
  end

  test "full-access scopes permit every area, declared or not" do
    [ nil, "accounts", "any" ].each do |area|
      assert ApiKey::Scopes.new(%w[read]).permits?(area, :read)
      assert_not ApiKey::Scopes.new(%w[read]).permits?(area, :write)
      assert ApiKey::Scopes.new(%w[read_write]).permits?(area, :read)
      assert ApiKey::Scopes.new(%w[read_write]).permits?(area, :write)
    end
  end

  test "area scopes permit only their area, and write includes read" do
    scopes = ApiKey::Scopes.new(%w[transactions:write accounts:read])

    assert scopes.permits?(:transactions, :read)
    assert scopes.permits?(:transactions, :write)
    assert scopes.permits?(:accounts, :read)
    assert_not scopes.permits?(:accounts, :write)
    assert_not scopes.permits?(:budgets, :read)
    assert_not scopes.permits?(nil, :read)
  end

  test "area scopes can read endpoints open to any key but never write there" do
    scopes = ApiKey::Scopes.new(%w[transactions:write])

    assert scopes.permits?(:any, :read)
    assert_not scopes.permits?(:any, :write)
  end

  test "scopes the app does not know permit nothing" do
    [ [], %w[retired:write], %w[accounts:admin] ].each do |scopes|
      assert_not ApiKey::Scopes.new(scopes).permits?(:accounts, :read)
      assert_not ApiKey::Scopes.new(scopes).permits?(:any, :read)
    end
  end
end
