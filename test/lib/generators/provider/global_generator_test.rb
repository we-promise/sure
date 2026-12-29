require "test_helper"
require "generators/provider/global/global_generator"

# Every hand-written *_item.rb / *_account.rb model in app/models encrypts its raw
# provider payload columns (they hold full API responses, which can contain secrets).
# This template generates the starting point for every *new* global provider, so a gap
# here means every future global provider ships with unencrypted payloads until someone
# notices. Mirrors the equivalent family_generator_test.rb coverage for the family flow.
class Provider::GlobalGeneratorTest < ActiveSupport::TestCase
  def template_path(name)
    File.expand_path("../../../../../lib/generators/provider/global/templates/#{name}", __FILE__)
  end

  test "item model template includes Encryptable and encrypts raw payload columns" do
    template = File.read(template_path("global_item_model.rb.tt"))

    assert_includes template, "Encryptable"
    encryption_block = template[/if encryption_ready\?.*?\n  end/m]

    assert encryption_block, "expected an `if encryption_ready?` block in global_item_model.rb.tt"
    assert_includes encryption_block, "encrypts :raw_payload"
    assert_includes encryption_block, "encrypts :raw_institution_payload"
  end

  test "account model template includes Encryptable and encrypts raw payload columns" do
    template = File.read(template_path("global_account_model.rb.tt"))

    assert_includes template, "Encryptable"
    encryption_block = template[/if encryption_ready\?.*?\n  end/m]

    assert encryption_block, "expected an `if encryption_ready?` block in global_account_model.rb.tt"
    assert_includes encryption_block, "encrypts :raw_payload"
    assert_includes encryption_block, "encrypts :raw_transactions_payload"
  end

  # Runs the whole generator in dir, against a copy of the app's Family model made
  # on the first run, and returns what it printed.
  def run_generator(dir, *options, name: "acmeglobal", behavior: :invoke)
    family_path = File.join(dir, "app/models/family.rb")
    FileUtils.mkdir_p(File.dirname(family_path))
    FileUtils.cp(Rails.root.join("app/models/family.rb"), family_path) unless File.exist?(family_path)
    capture_io { Dir.chdir(dir) { Provider::GlobalGenerator.start([ name, "api_key:string:secret", *options ], destination_root: dir, behavior: behavior) } }.first
  end

  def generated(dir, path)
    File.read(File.join(dir, path))
  end

  # ProviderConnectionStatus and Provider::Metadata read every account provider from
  # its adapter's declares_connection. Global credentials live in the instance-wide
  # settings, so, like Plaid, the connection has no family panel, and the generator
  # writes no /accounts section, so the connection stays off /accounts.
  test "the generated adapter declares its connection and metadata, off /accounts and without a panel" do
    Dir.mktmpdir do |dir|
      run_generator(dir)
      adapter = generated(dir, "app/models/provider/acmeglobal_adapter.rb")
      declaration = adapter[/^  declares_connection .*?\}\n/m]

      assert declaration, "the generated adapter does not declare its connection"
      assert_includes declaration, %(declares_connection key: "acmeglobal", name: "Acmeglobal",\n)
      assert_no_match(/panel:/, declaration)
      assert_includes declaration, "lists: { accounts_index: nil }"
      metadata = eval(declaration[/metadata: (\{.*\})/, 1])
      %i[region kinds maturity logo_text].each { |field| assert metadata[field].present?, "metadata has no #{field}" }
    end
  end

  # The declaration names Family's has_many for the item model, which the item
  # model's belongs_to :family does not add.
  test "the generator gives Family the connection's has_many, once" do
    Dir.mktmpdir do |dir|
      assert_includes run_generator(dir), "Added AcmeglobalConnectable to Family model"
      family = generated(dir, "app/models/family.rb")

      assert_equal Rails.root.join("app/models/family.rb").read.sub("class Family < ApplicationRecord\n", "\\0  include AcmeglobalConnectable\n"), family
      assert_includes generated(dir, "app/models/family/acmeglobal_connectable.rb"), "has_many :acmeglobal_items, dependent: :destroy\n"

      run_generator(dir)
      assert_equal family, generated(dir, "app/models/family.rb")
    end
  end

  # The adapter's declaration names the has_many, so Family gets it whenever the
  # adapter is written, even with the models skipped.
  test "--skip-models still gives Family the has_many the adapter declares" do
    Dir.mktmpdir do |dir|
      run_generator(dir, "--skip-models")

      assert_includes generated(dir, "app/models/family.rb"), "  include AcmeglobalConnectable\n"
      assert_includes generated(dir, "app/models/family/acmeglobal_connectable.rb"), "has_many :acmeglobal_items, dependent: :destroy\n"
    end
  end

  test "--skip-models with --skip-adapter leaves Family alone" do
    Dir.mktmpdir do |dir|
      run_generator(dir, "--skip-models", "--skip-adapter")

      assert_equal Rails.root.join("app/models/family.rb").read, generated(dir, "app/models/family.rb")
      assert_not File.exist?(File.join(dir, "app/models/family/acmeglobal_connectable.rb"))
    end
  end

  # Destroy on an app with neither the include nor the concern must not add an
  # include whose concern does not exist.
  test "destroying a scaffold made before the declaration leaves Family alone" do
    Dir.mktmpdir do |dir|
      output = run_generator(dir, "--skip-migration", behavior: :revoke)

      assert_equal Rails.root.join("app/models/family.rb").read, generated(dir, "app/models/family.rb")
      assert_not File.exist?(File.join(dir, "app/models/family/acmeglobal_connectable.rb"))
      assert_not_includes output, "Added AcmeglobalConnectable to Family model"
    end
  end

  test "destroying a current scaffold keeps Family's include and its concern" do
    Dir.mktmpdir do |dir|
      run_generator(dir, "--skip-migration")
      family = generated(dir, "app/models/family.rb")

      run_generator(dir, "--skip-migration", behavior: :revoke)

      assert_equal family, generated(dir, "app/models/family.rb")
      assert File.exist?(File.join(dir, "app/models/family/acmeglobal_connectable.rb"))
    end
  end

  test "--pretend leaves Family unchanged and says it would modify it" do
    Dir.mktmpdir do |dir|
      output = run_generator(dir, "--pretend")

      assert_equal Rails.root.join("app/models/family.rb").read, generated(dir, "app/models/family.rb")
      assert_not_includes output, "Added AcmeglobalConnectable to Family model"
      assert_includes output, "Would modify: app/models/family.rb"
    end
  end

  # Family already includes IndexaCapitalConnectable, which is not CapitalConnectable.
  test "includes a concern whose name ends another Family include" do
    Dir.mktmpdir do |dir|
      run_generator(dir, name: "capital")

      assert_includes generated(dir, "app/models/family.rb"), "  include CapitalConnectable\n"
    end
  end

  test "a commented-out include does not count as Family including the concern" do
    Dir.mktmpdir do |dir|
      family_path = File.join(dir, "app/models/family.rb")
      FileUtils.mkdir_p(File.dirname(family_path))
      File.write(family_path, "class Family < ApplicationRecord\n  # include AcmeglobalConnectable\nend\n")

      run_generator(dir)

      assert_equal "class Family < ApplicationRecord\n  include AcmeglobalConnectable\n  # include AcmeglobalConnectable\nend\n", generated(dir, "app/models/family.rb")
    end
  end

  test "an include counts wherever the concern sits in its list, qualified, parenthesised or on a continuation line, and a comment does not" do
    [ "AcmeglobalConnectable", "AcmeglobalConnectable, PlaidConnectable", "PlaidConnectable, AcmeglobalConnectable",
      "PlaidConnectable, AcmeglobalConnectable, Syncable", "Family::AcmeglobalConnectable", "::Family::AcmeglobalConnectable",
      "PlaidConnectable,\n          AcmeglobalConnectable", "PlaidConnectable,\n          Family::AcmeglobalConnectable" ].each do |modules|
      assert Provider::FamilyGenerator.family_includes?("  include #{modules}\n", "AcmeglobalConnectable"), modules
    end
    [ "  include(AcmeglobalConnectable)\n", "  include( AcmeglobalConnectable )\n",
      "  include(Syncable, Family::AcmeglobalConnectable)\n" ].each do |source|
      assert Provider::FamilyGenerator.family_includes?(source, "AcmeglobalConnectable"), source
    end
    [ "  # include AcmeglobalConnectable\n", "  include PlaidConnectable # AcmeglobalConnectable\n",
      "  include IndexaAcmeglobalConnectable\n", "  include AcmeglobalConnectable::Other\n",
      "  include PlaidConnectable, AcmeglobalConnectable::Other\n", "  include Other::AcmeglobalConnectable\n",
      "  include OtherFamily::AcmeglobalConnectable\n", "  include Family::IndexaAcmeglobalConnectable\n",
      "  include PlaidConnectable\n  AcmeglobalConnectable\n", "  # include(AcmeglobalConnectable)\n",
      "  include(IndexaAcmeglobalConnectable)\n", "  include(PlaidConnectable) # AcmeglobalConnectable\n" ].each do |source|
      assert_not Provider::FamilyGenerator.family_includes?(source, "AcmeglobalConnectable"), source
    end
  end

  # bin/rails sets destination_root to the app root but keeps the working
  # directory it was run from.
  test "the generator edits the Family model under its destination root" do
    Dir.mktmpdir do |dir|
      Dir.mktmpdir do |elsewhere|
        FileUtils.mkdir_p(File.join(dir, "app/models"))
        FileUtils.cp(Rails.root.join("app/models/family.rb"), File.join(dir, "app/models/family.rb"))

        capture_io { Dir.chdir(elsewhere) { Provider::GlobalGenerator.start([ "acmeglobal", "api_key:string:secret" ], destination_root: dir) } }

        assert_includes generated(dir, "app/models/family.rb"), "  include AcmeglobalConnectable\n"
        assert_empty Dir.children(elsewhere)
      end
    end
  end

  test "a re-run from another directory skips the files under its destination root" do
    Dir.mktmpdir do |dir|
      Dir.mktmpdir do |elsewhere|
        run_generator(dir)

        output = capture_io { Dir.chdir(elsewhere) { Provider::GlobalGenerator.start([ "acmeglobal", "api_key:string:secret", "--skip-migration" ], destination_root: dir) } }.first

        [ "Item model already exists: app/models/acmeglobal_item.rb",
          "Account model already exists: app/models/acmeglobal_account.rb",
          "Provided concern already exists: app/models/acmeglobal_item/provided.rb",
          "Adapter already exists: app/models/provider/acmeglobal_adapter.rb",
          "Connectable concern already exists: app/models/family/acmeglobal_connectable.rb" ].each do |message|
          assert_includes output, message
        end
      end
    end
  end

  test "without a Family model the generator says to add the include by hand" do
    Dir.mktmpdir do |dir|
      output = capture_io { Dir.chdir(dir) { Provider::GlobalGenerator.start([ "acmeglobal", "api_key:string:secret" ], destination_root: dir) } }.first

      assert_includes output, "please add manually: include AcmeglobalConnectable"
    end
  end

  test "the Family include needs Family's class declaration" do
    assert_nil Provider::FamilyGenerator.include_in_family("module Family\nend\n", "AcmeglobalConnectable")
  end

  test "the summary does not claim the Family include it could not add" do
    Dir.mktmpdir do |dir|
      family_path = File.join(dir, "app/models/family.rb")
      FileUtils.mkdir_p(File.dirname(family_path))
      File.write(family_path, "module Family\nend\n")

      output = run_generator(dir)

      assert_includes output, "please add manually: include AcmeglobalConnectable"
      assert_includes output, "- app/models/family/acmeglobal_connectable.rb\n"
      assert_not_includes output, "(included in Family)"
    end
  end

  test "the summary says to exempt the provider from the family panel test" do
    Dir.mktmpdir do |dir|
      output = run_generator(dir)

      assert_includes output, "test/controllers/settings/providers_controller_test.rb"
      assert_includes output, %(Add "acmeglobal" to the\n     providers exempt from a family panel)
      assert_includes output, "test/controllers/accounts_controller_test.rb"
    end
  end

  test "the summary says to add the classes each connection's sync needs" do
    Dir.mktmpdir do |dir|
      assert_includes run_generator(dir), "Add AcmeglobalItem::Syncer and AcmeglobalItem::SyncCompleteEvent"
    end
  end

  # What the connection lists and the family sync read, run on the generated code against its own
  # migrated tables (rolled back with the test): ProviderConnectionStatus reaches
  # the family's items through the declared association, and /accounts skips them.
  # Family::Syncer calls `syncable` on that association for every family.
  test "a generated global provider's connection is listed through its declaration and can be synced" do
    providers = ProviderConnectionStatus::PROVIDERS
    Dir.mktmpdir do |dir|
      run_generator(dir)
      Provider::Factory.stubs(:register)
      # configurable.rb defines the registry, so autoloading needs the concern first.
      Provider::Configurable
      Provider::ConfigurationRegistry.stubs(:register)
      Object.const_set(:AcmeglobalItem, Class.new(ApplicationRecord))
      %w[acmeglobal_item/provided acmeglobal_item acmeglobal_account provider/acmeglobal_adapter].each do |path|
        Object.class_eval(generated(dir, "app/models/#{path}.rb"))
      end

      declaration = Provider::AcmeglobalAdapter.connection_declaration
      assert declaration, "Provider::AcmeglobalAdapter declares no connection"

      Object.class_eval(generated(dir, "app/models/family/acmeglobal_connectable.rb"))
      family_class = Class.new(ApplicationRecord) do
        self.table_name = "families"
        def self.name = "Family"
      end
      family_class.include(Family::AcmeglobalConnectable)

      Object.class_eval(File.read(Dir[File.join(dir, "db/migrate/*_create_acmeglobal_items_and_accounts.rb")].sole))
      ActiveRecord::Migration.suppress_messages { CreateAcmeglobalItemsAndAccounts.new.migrate(:up) }
      family = family_class.find(families(:dylan_family).id)
      item = AcmeglobalItem.create!(family_id: family.id, name: "Acme connection")

      assert_nil declaration[:lists][:accounts_index]
      assert_equal [ item ], family.public_send(declaration[:association]).to_a
      Family.stubs(:reflect_on_all_associations).with(:has_many).returns(family_class.reflect_on_all_associations(:has_many))
      assert_equal [ declaration[:association] ], Family::Syncer.syncable_item_associations
      item.update!(scheduled_for_deletion: true)
      assert_empty family.public_send(declaration[:association]).syncable
      item.update!(scheduled_for_deletion: false)
      assert_equal [ item ], family.public_send(declaration[:association]).syncable.to_a
      ProviderConnectionStatus.send(:remove_const, :PROVIDERS)
      ProviderConnectionStatus.const_set(:PROVIDERS, [ declaration ])
      assert_equal [ [ "acmeglobal", item.id ] ], ProviderConnectionStatus.for_family(family).map { |status| status.values_at(:provider, :id) }
    end
  ensure
    unless ProviderConnectionStatus::PROVIDERS.equal?(providers)
      ProviderConnectionStatus.send(:remove_const, :PROVIDERS)
      ProviderConnectionStatus.const_set(:PROVIDERS, providers)
    end
    %w[acmeglobal_items acmeglobal_accounts].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) }
    Provider.send(:remove_const, :AcmeglobalAdapter) if Provider.const_defined?(:AcmeglobalAdapter, false)
    Family.send(:remove_const, :AcmeglobalConnectable) if Family.const_defined?(:AcmeglobalConnectable, false)
    %i[AcmeglobalItem AcmeglobalAccount CreateAcmeglobalItemsAndAccounts].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
  end
end
