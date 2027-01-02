require "rails/generators"
require "rails/generators/active_record"

# Generator for creating per-family provider integrations
#
# Usage:
#   rails g provider:family NAME field:type:secret field:type ... [--type=banking|investment]
#
# Examples:
#   rails g provider:family lunchflow api_key:text:secret base_url:string --type=banking
#   rails g provider:family my_broker access_token:text:secret --type=investment
#
# Field format:
#   name:type[:secret]
#   - name: Field name (e.g., api_key)
#   - type: Database column type (text, string, integer, boolean)
#   - secret: Optional flag indicating this field should be encrypted
#
# Provider type:
#   --type=banking    - For bank/credit card providers (transactions only, no holdings/activities)
#   --type=investment - For brokerage providers (holdings + activities) [default]
#
# This generates:
#   - Migration creating complete provider_items and provider_accounts tables
#   - Models for items, accounts, and provided concern
#   - Adapter class
#   - Manual panel view for provider settings
#   - A ProviderItemsController subclass naming its permitted params
#   - Routes, through the provider_items concern
class Provider::FamilyGenerator < Rails::Generators::NamedBase
  include Rails::Generators::Migration

  # Columns the migration template already defines on the items table. A provider whose
  # API happens to use one of these names (institution_id is the obvious one) would
  # otherwise emit a duplicate t.string and abort db:migrate with
  # "you can't define an already defined column".
  #
  # Declaring one is rejected rather than silently dropped. parsed_fields feeds eight
  # other templates (model validations and encryption, panel form inputs, controller
  # params, locale strings, adapter, SDK), so filtering it out of the migration alone
  # would leave the field generating a form input and a validation with no column of the
  # declared type behind it: `institution_id:integer` would render a numeric input over
  # the built-in string column. Rejecting keeps the generated code self-consistent.
  #
  # family_id is listed, family is NOT: the template writes `t.references :family`, which
  # creates the family_id column, so a field literally named family is not a collision.
  RESERVED_ITEM_COLUMNS = %w[
    family_id name
    institution_id institution_name institution_domain institution_url institution_color
    status scheduled_for_deletion pending_account_setup
    sync_start_date raw_payload raw_institution_payload
    created_at updated_at id
  ].freeze

  source_root File.expand_path("templates", __dir__)

  argument :fields, type: :array, default: [], banner: "field:type[:secret] field:type[:secret]"

  class_option :skip_migration, type: :boolean, default: false, desc: "Skip generating migration"
  class_option :skip_routes, type: :boolean, default: false, desc: "Skip adding routes"
  class_option :skip_view, type: :boolean, default: false, desc: "Skip generating the item views (the settings panel is always generated)"
  class_option :skip_controller, type: :boolean, default: false, desc: "Skip generating controller"
  class_option :skip_adapter, type: :boolean, default: false, desc: "Skip generating adapter"
  class_option :type, type: :string, default: "investment",
               enum: %w[banking investment],
               desc: "Provider type: banking (transactions only) or investment (holdings + activities)"

  def validate_fields
    if parsed_fields.empty?
      say "Warning: No fields specified. You'll need to add them manually later.", :yellow
    end

    reserved = parsed_fields.map { |f| f[:name] } & RESERVED_ITEM_COLUMNS
    if reserved.any?
      raise Thor::Error,
            "#{reserved.join(', ')} #{reserved.one? ? 'is' : 'are'} already provided by the " \
            "items table. Remove #{reserved.one? ? 'it' : 'them'} from the command: the " \
            "standard column serves the same purpose, and redeclaring would abort db:migrate " \
            "with \"you can't define an already defined column\"."
    end

    # Validate field types
    parsed_fields.each do |field|
      unless %w[text string integer boolean].include?(field[:type])
        raise Thor::Error, "Invalid field type '#{field[:type]}' for #{field[:name]}. Must be one of: text, string, integer, boolean"
      end
    end
  end

  def generate_migration
    return if options[:skip_migration]

    migration_template "migration.rb.tt",
                       "db/migrate/create_#{table_name}_and_accounts.rb",
                       migration_version: migration_version
  end

  def create_adapter
    return if options[:skip_adapter]

    adapter_path = "app/models/provider/#{file_name}_adapter.rb"

    if File.exist?(adapter_path)
      say "Adapter already exists: #{adapter_path}", :skip
    else
      # Create new adapter
      template "adapter.rb.tt", adapter_path
      say "Created new adapter: #{adapter_path}", :green
    end
  end

  def create_models
    # Create item model
    item_model_path = "app/models/#{file_name}_item.rb"
    if File.exist?(item_model_path)
      say "Item model already exists: #{item_model_path}", :skip
    else
      template "item_model.rb.tt", item_model_path
      say "Created item model: #{item_model_path}", :green
    end

    # Create account model
    account_model_path = "app/models/#{file_name}_account.rb"
    if File.exist?(account_model_path)
      say "Account model already exists: #{account_model_path}", :skip
    else
      template "account_model.rb.tt", account_model_path
      say "Created account model: #{account_model_path}", :green
    end

    # Create item subdirectory models/concerns
    create_item_concerns

    # Create account subdirectory models/concerns
    create_account_concerns

    # Create Family Connectable concern
    connectable_concern_path = "app/models/family/#{file_name}_connectable.rb"
    if File.exist?(connectable_concern_path)
      say "Connectable concern already exists: #{connectable_concern_path}", :skip
    else
      template "connectable_concern.rb.tt", connectable_concern_path
      say "Created Connectable concern: #{connectable_concern_path}", :green
    end
  end

  def create_provider_sdk
    return if options[:skip_adapter]

    sdk_path = "app/models/provider/#{file_name}.rb"
    if File.exist?(sdk_path)
      say "Provider SDK already exists: #{sdk_path}", :skip
    else
      template "provider_sdk.rb.tt", sdk_path
      say "Created Provider SDK: #{sdk_path}", :green
    end
  end

  def create_background_jobs
    # Activities fetch job (investment providers only)
    if investment_provider?
      activities_job_path = "app/jobs/#{file_name}_activities_fetch_job.rb"
      if File.exist?(activities_job_path)
        say "Activities fetch job already exists: #{activities_job_path}", :skip
      else
        template "activities_fetch_job.rb.tt", activities_job_path
        say "Created Activities fetch job: #{activities_job_path}", :green
      end
    end

    # Connection cleanup job (both types may need cleanup on unlink)
    cleanup_job_path = "app/jobs/#{file_name}_connection_cleanup_job.rb"
    if File.exist?(cleanup_job_path)
      say "Connection cleanup job already exists: #{cleanup_job_path}", :skip
    else
      template "connection_cleanup_job.rb.tt", cleanup_job_path
      say "Created Connection cleanup job: #{cleanup_job_path}", :green
    end
  end

  def create_tests
    # Create test directory
    test_dir = "test/models/#{file_name}_account"
    FileUtils.mkdir_p(test_dir) unless options[:pretend]

    # DataHelpers test
    data_helpers_test_path = "#{test_dir}/data_helpers_test.rb"
    if File.exist?(data_helpers_test_path)
      say "DataHelpers test already exists: #{data_helpers_test_path}", :skip
    else
      template "data_helpers_test.rb.tt", data_helpers_test_path
      say "Created DataHelpers test: #{data_helpers_test_path}", :green
    end

    # Processor test
    processor_test_path = "#{test_dir}/processor_test.rb"
    if File.exist?(processor_test_path)
      say "Processor test already exists: #{processor_test_path}", :skip
    else
      template "processor_test.rb.tt", processor_test_path
      say "Created Processor test: #{processor_test_path}", :green
    end
  end

  def update_family_model
    # Destroy keeps the Connectable concern (create_models skips existing files), so it
    # leaves Family's include alone too, and never adds one for a concern it won't create.
    return if behavior == :revoke

    family_model_path = "app/models/family.rb"
    return unless File.exist?(family_model_path)

    content = File.read(family_model_path)
    connectable_module = "#{class_name}Connectable"

    # Check if already included
    if self.class.family_includes?(content, connectable_module)
      say "Family model already includes #{connectable_module}", :skip
    elsif (updated = self.class.include_in_family(content, connectable_module))
      write_file(family_model_path, updated)
      say "Added #{connectable_module} to Family model", :green unless options[:pretend]
    else
      say "Could not find class declaration in Family model, please add manually: include #{connectable_module}", :yellow
    end
  end

  # True when an include statement in the Family model's source names
  # connectable_module itself, optionally as Family::, anywhere in its list,
  # including on a continuation line after a comma: not a longer module ending in
  # it (IndexaCapitalConnectable is not CapitalConnectable), a constant nested in
  # it, nor a comment. A parenthesised include(...) counts when its first module
  # is on the same line as the parenthesis. Not recognised: a comment inside a
  # list that continues onto the next line.
  def self.family_includes?(content, connectable_module)
    content.match?(/^[ \t]*include(?:[ \t]+|[ \t]*\([ \t]*)(?:[\w:]+[ \t]*,\s*)*(?:(?:::)?Family::)?#{Regexp.escape(connectable_module)}\b(?!::)/)
  end

  # The Family model's source with `include <connectable_module>` on a new line after
  # the class declaration, or nil when there is no class declaration. Shared with
  # provider:global, whose connections Family also has to name.
  def self.include_in_family(content, connectable_module)
    # Insert a new include line after the class declaration
    # This approach is more robust than trying to append to an existing include line
    lines = content.lines
    class_line_index = nil

    lines.each_with_index do |line, index|
      if line =~ /^\s*class\s+Family\s*<\s*ApplicationRecord/
        class_line_index = index
        break
      end
    end

    return unless class_line_index

    # Find the indentation used in the file (check next non-empty line)
    indentation = "  " # default
    ((class_line_index + 1)...lines.length).each do |i|
      if lines[i] =~ /^(\s+)\S/
        indentation = ::Regexp.last_match(1)
        break
      end
    end

    # Insert include line right after the class declaration
    new_include_line = "#{indentation}include #{connectable_module}\n"
    lines.insert(class_line_index + 1, new_include_line)
    lines.join
  end

  # Every account provider has a settings panel, so the partial its declared panel
  # renders, and the credential fields ProviderItem::PanelComponent renders inside
  # each of its forms, are written even with --skip-view.
  def create_panel_view
    template "panel.html.erb.tt",
             "app/views/settings/providers/_#{file_name}_panel.html.erb"
    template "credential_fields.html.erb.tt",
             "app/views/#{file_name}_items/_credential_fields.html.erb"
  end

  # Each view renders a provider kit component; the helper turns the provider's
  # API payloads into what the selection and setup components take.
  def create_item_views
    return if options[:skip_view]

    views = {
      "select_accounts.html.erb.tt" => "select_accounts.html.erb",
      "select_existing_account.html.erb.tt" => "select_existing_account.html.erb",
      "setup_accounts.html.erb.tt" => "setup_accounts.html.erb",
      "api_error.html.erb.tt" => "_api_error.html.erb",
      "setup_required.html.erb.tt" => "_setup_required.html.erb",
      "item_partial.html.erb.tt" => "_#{file_name}_item.html.erb"
    }
    views.each do |source, name|
      path = "app/views/#{file_name}_items/#{name}"
      if File.exist?(path)
        say "View already exists: #{path}", :skip
      else
        template source, path
      end
    end

    helper_path = "app/helpers/#{file_name}_items_helper.rb"
    if File.exist?(helper_path)
      say "Helper already exists: #{helper_path}", :skip
    else
      template "items_helper.rb.tt", helper_path
    end
  end

  def create_controller
    return if options[:skip_controller]

    controller_path = "app/controllers/#{file_name}_items_controller.rb"

    if File.exist?(controller_path)
      say "Controller already exists: #{controller_path}", :skip
    else
      # Create new controller
      template "controller.rb.tt", controller_path
      say "Created new controller: #{controller_path}", :green
    end
  end

  # The routes use the provider_items concern, so they go straight after its
  # definition: `route` would put them at the top of the block, before it.
  def add_routes
    return if options[:skip_routes]

    routes_file = "config/routes.rb"
    content = File.read(routes_file)
    if content.include?("resources :#{file_name}_items")
      say "Routes already exist for :#{file_name}_items", :skip
      return
    end

    concern = content.match(/^  concern :provider_items do\n.*?^  end\n/m)
    unless concern
      say "Could not find the provider_items route concern in #{routes_file}; add: " \
          "resources :#{file_name}_items, only: %i[create update destroy], concerns: :provider_items", :yellow
      return
    end

    line = "  resources :#{file_name}_items, only: %i[create update destroy], concerns: :provider_items\n"
    write_file(routes_file, content.dup.insert(concern.end(0), "\n#{line}"))
    say "Added routes for :#{file_name}_items", :green
  end

  # Bank sync lists a provider, with its connection row, summary and sync status, from
  # the adapter's declares_connection panel:, which the adapter template always writes.
  def add_bank_sync_entries
    warn_unless_panel_declared
  end

  # /accounts loads the provider's connections through its adapter's declaration
  # (the accounts_index list), so only the sync stats map is added here. An adapter
  # without the declaration leaves @<key>_items unset, so the added code reads it
  # nil-safe, here and in the index section.
  def update_accounts_controller
    controller_path = "app/controllers/accounts_controller.rb"
    return unless File.exist?(controller_path)

    add_accounts_controller_sync_stats_map(controller_path)
  end

  # The section renders the item partial, which --skip-view does not write, so it is
  # left for the developer to add with that partial.
  def update_accounts_index_view
    view_path = "app/views/accounts/index.html.erb"
    return unless File.exist?(view_path)

    if options[:skip_view]
      say "Skipped the /accounts section (--skip-view): write app/views/#{file_name}_items/_#{file_name}_item.html.erb, " \
          "then render @#{file_name}_items in #{view_path}", :yellow
      return
    end

    content = File.read(view_path)
    items_var = "@#{file_name}_items"

    if content.include?(items_var)
      say "Accounts index view already has #{class_name} section", :skip
      return
    end

    # The empty state (accounts_index_empty?) already counts the provider through its
    # adapter's declaration, so only its section is added, before manual_accounts.
    section = <<~ERB

    <% if #{items_var}&.any? %>
      <% #{items_var}.sort_by(&:created_at).each do |item| %>
        <%= render item, visible_accounts: visible_card_accounts(item) %>
      <% end %>
    <% end %>

    ERB

    content = content.gsub(
      /<% if @manual_accounts\.any\? %>/,
      "#{section.strip}\n\n    <% if @manual_accounts.any? %>"
    )

    write_file(view_path, content)
    say "Added #{class_name} section to accounts index view", :green
  end

  def create_locale_file
    locale_dir = "config/locales/views/#{file_name}_items"
    locale_path = "#{locale_dir}/en.yml"

    if File.exist?(locale_path)
      say "Locale file already exists: #{locale_path}", :skip
      return
    end

    FileUtils.mkdir_p(locale_dir) unless options[:pretend]
    template "locale.en.yml.tt", locale_path
    say "Created locale file: #{locale_path}", :green
  end

  def update_source_enums
    # Add the new provider to the source enum in ProviderMerchant and DataEnrichment
    # These enums track which provider created a merchant or enrichment record
    update_source_enum("app/models/provider_merchant.rb")
    update_source_enum("app/models/data_enrichment.rb")
  end

  def show_summary
    say "\n" + "=" * 80, :green
    say "Successfully generated per-family #{options[:type]} provider: #{class_name}", :green
    say "=" * 80, :green

    say "\nGenerated files:", :cyan
    say "  📋 Migration: db/migrate/xxx_create_#{table_name}_and_accounts.rb"
    say "  📦 Models:"
    say "     - app/models/#{file_name}_item.rb"
    say "     - app/models/#{file_name}_account.rb"
    say "     - app/models/#{file_name}_item/provided.rb"
    say "     - app/models/#{file_name}_item/account_flow.rb"
    say "     - app/models/#{file_name}_item/importer.rb"
    say "     - app/models/#{file_name}_account/data_helpers.rb"
    say "     - app/models/#{file_name}_account/processor.rb"
    if investment_provider?
      say "     - app/models/#{file_name}_account/holdings_processor.rb"
      say "     - app/models/#{file_name}_account/activities_processor.rb"
    end
    if banking_provider?
      say "     - app/models/#{file_name}_account/transactions/processor.rb"
    end
    say "     - app/models/family/#{file_name}_connectable.rb"
    say "  🔌 Provider:"
    say "     - app/models/provider/#{file_name}.rb (SDK wrapper)"
    say "     - app/models/provider/#{file_name}_adapter.rb"
    say "  🎮 Controller: app/controllers/#{file_name}_items_controller.rb"
    say "  🖼️  Views:"
    say "     - app/views/settings/providers/_#{file_name}_panel.html.erb"
    say "     - app/views/#{file_name}_items/ (credential fields, card, selection, error and setup views)"
    say "     - app/helpers/#{file_name}_items_helper.rb"
    say "  ⚡ Jobs:"
    if investment_provider?
      say "     - app/jobs/#{file_name}_activities_fetch_job.rb"
    end
    say "     - app/jobs/#{file_name}_connection_cleanup_job.rb"
    say "  🧪 Tests:"
    say "     - test/models/#{file_name}_account/data_helpers_test.rb"
    say "     - test/models/#{file_name}_account/processor_test.rb"
    say "  🛣️  Routes: Updated config/routes.rb"
    say "  🌐 Locale: config/locales/views/#{file_name}_items/en.yml"
    say "  ⚙️  Settings: Updated the accounts controller and Family model"

    if parsed_fields.any?
      say "\nCredential fields:", :cyan
      parsed_fields.each do |field|
        secret_flag = field[:secret] ? " (encrypted)" : ""
        default_flag = field[:default] ? " [default: #{field[:default]}]" : ""
        say "  - #{field[:name]}: #{field[:type]}#{secret_flag}#{default_flag}"
      end
    end

    say "\nDatabase tables created:", :cyan
    say "  - #{table_name} (stores per-family credentials)"
    if investment_provider?
      say "  - #{file_name}_accounts (stores individual account data with holdings/activities support)"
    else
      say "  - #{file_name}_accounts (stores individual account data with transactions support)"
    end

    say "\nNext steps:", :yellow
    say "  1. Run migrations:"
    say "     rails db:migrate"
    say ""
    say "  2. Implement the provider SDK in:"
    say "     app/models/provider/#{file_name}.rb"
    say "     - Add API client initialization"
    if investment_provider?
      say "     - Implement list_accounts, get_holdings, get_activities methods"
    else
      say "     - Implement list_accounts, get_transactions methods"
    end
    say ""
    say "  3. Customize the Importer class:"
    say "     app/models/#{file_name}_item/importer.rb"
    say "     - Map API response fields to account fields"
    say ""
    say "  4. Implement the account flow:"
    say "     app/models/#{file_name}_item/account_flow.rb"
    say "     - Implement each private hook; they raise NotImplementedError until then"
    say ""
    say "  5. Customize the Processors:"
    if investment_provider?
      say "     app/models/#{file_name}_account/holdings_processor.rb"
      say "     app/models/#{file_name}_account/activities_processor.rb"
      say "     - Map provider field names to Sure fields"
      say "     - Customize activity type mappings"
    else
      say "     app/models/#{file_name}_account/transactions/processor.rb"
      say "     - Map provider transaction format to Sure entries"
    end
    say ""
    say "  6. Test the integration:"
    say "     Visit /settings/providers and configure credentials"
    say ""
    say "  📚 See docs/PER_FAMILY_PROVIDER_GUIDE.md for detailed documentation"
  end

  # Required for Rails::Generators::Migration
  def self.next_migration_number(dirname)
    ActiveRecord::Generators::Base.next_migration_number(dirname)
  end

  # Adds `name` to the `enum :source, { ... }` hash in `content`, before the first entry
  # that sorts after it, so the alphabetical list stays sorted; after the last entry
  # when none does. Returns the updated source, or nil when no such hash is present.
  #
  # Pure string transformation, extracted from the generator so the comma and
  # indentation handling can be tested directly. Both are easy to get wrong and fail as
  # a SyntaxError in an unrelated file rather than anything pointing back here:
  #
  #   - appending before the closing brace of a MULTI-LINE hash puts the entry on its own
  #     line after Ruby has already ended the expression
  #   - a hash written with a TRAILING COMMA already supplies the separator, so adding
  #     another yields `redbark: "redbark",,`
  #   - an EMPTY hash needs no separator, so adding one yields `{, gocardless: "..."}`
  def self.append_source_enum_entry(content, name)
    match = content.match(/(enum :source, \{)([^}]*)(\})/m)
    return nil unless match

    prefix, body, suffix = match[1], match[2], match[3]

    trailing = body[/\s*\z/] || ""
    core = body[0...(body.length - trailing.length)]
    entry = "#{name}: \"#{name}\""
    # The body with its comments blanked out, at the same offsets: text after a `#` is
    # not an entry however much it looks like one, and a comma placed there is swallowed.
    code = core.gsub(/#[^\n]*/) { |comment| " " * comment.length }

    following = code.to_enum(:scan, /(\w+):/).map { Regexp.last_match }.find { |key| key[1] > name }
    if following
      at = following.begin(0)
      # A comment on the lines above the following entry belongs to it, so insert above it.
      while (comment = core[0...at].match(/\n[ \t]*(#[^\n]*\n[ \t]*)\z/))
        at = comment.begin(1)
      end
      # Multi-line, the entry takes a line of its own at the following entry's indentation.
      line_start = core[0...at][/\n[ \t]*\z/]
      separator = line_start ? ",#{line_start}" : ", "
      new_body = "#{core[0...at]}#{entry}#{separator}#{core[at..]}#{trailing}"
      return content.sub(/(enum :source, \{)([^}]*)(\})/m) { prefix + new_body + suffix }
    end

    # A hash written with a trailing comma already supplies the separator, and an empty
    # hash needs none at all. Emitting one regardless yields `redbark: "redbark",,` or
    # `{, gocardless: "gocardless"}`: the same class of syntax error this method exists
    # to prevent.
    code_end = code.rstrip.length
    separator = (code_end.zero? || code[code_end - 1] == ",") ? "" : ","
    # The separator goes straight after the last entry, ahead of any comment that follows it.
    core = core.dup.insert(code_end, separator)

    new_body =
      if trailing.include?("\n")
        # Multi-line: indent to match the last entry, not the closing brace.
        indent = core[/\n([ \t]*)[^\n]*\z/, 1] || "    "
        "#{core}\n#{indent}#{entry}#{trailing}"
      else
        "#{core} #{entry}#{trailing}"
      end

    # Block form: a string replacement would interpret any backslash sequence in the
    # captured hash body as a backreference.
    content.sub(/(enum :source, \{)([^}]*)(\})/m) { prefix + new_body + suffix }
  end

  # True when an adapter's source declares the connection with a settings panel,
  # which is what lists the provider in Bank sync.
  def self.panel_declared?(adapter_source, key:)
    adapter_source.match?(/^\s*declares_connection key: "#{Regexp.escape(key)}"[^\n]*\bpanel:/)
  end

  private

    # An adapter that already existed, or was skipped, never got the template's
    # declaration, so the derived Bank sync lists would leave the provider out.
    def warn_unless_panel_declared
      adapter_path = "app/models/provider/#{file_name}_adapter.rb"
      source = File.exist?(adapter_path) ? File.read(adapter_path) : ""
      return if self.class.panel_declared?(source, key: file_name)

      kinds = investment_provider? ? "Investment" : "Bank"
      say "Bank sync will not list #{file_name} until #{adapter_path} declares " \
          "`declares_connection key: \"#{file_name}\", name: \"#{class_name.titleize}\", panel: true, " \
          "metadata: { region: \"Global\", kinds: %w[#{kinds}], maturity: :alpha, logo_text: \"#{class_name.first(2).upcase}\" }`", :yellow
    end

    def update_source_enum(model_path)
      return unless File.exist?(model_path)

      content = File.read(model_path)
      model_name = File.basename(model_path, ".rb").camelize

      # Check if provider is already in the enum
      if content.include?("#{file_name}: \"#{file_name}\"")
        say "#{model_name} source enum already includes #{file_name}", :skip
        return
      end

      updated = self.class.append_source_enum_entry(content, file_name)

      if updated
        write_file(model_path, updated)
        say "Added #{file_name} to #{model_name} source enum", :green
      else
        say "Could not find source enum in #{model_name}", :yellow
      end
    end

    def add_accounts_controller_sync_stats_map(controller_path)
      content = File.read(controller_path)
      stats_var = "@#{file_name}_sync_stats_map"

      if content.include?(stats_var)
        say "Accounts controller already has #{stats_var}", :skip
        return
      end

      # Find the build_sync_stats_maps method and add our stats map before the closing 'end'
      sync_stats_block = <<~RUBY

      # #{class_name} sync stats
      #{stats_var} = {}
      @#{file_name}_items&.each do |item|
        latest_sync = item.syncs.ordered.first
        #{stats_var}[item.id] = latest_sync&.sync_stats || {}
      end
      RUBY

      lines = content.lines
      method_start = nil
      method_end = nil
      indent_level = 0

      lines.each_with_index do |line, index|
        if line.include?("def build_sync_stats_maps")
          method_start = index
          indent_level = line[/^\s*/].length
        elsif method_start && line =~ /^#{' ' * indent_level}end\s*$/
          method_end = index
          break
        end
      end

      if method_end
        lines.insert(method_end, sync_stats_block)
        write_file(controller_path, lines.join)
        say "Added #{stats_var} to build_sync_stats_maps", :green
      else
        say "Could not find build_sync_stats_maps method end", :yellow
      end
    end

    def create_item_concerns
      # Create item subdirectory
      item_dir = "app/models/#{file_name}_item"
      FileUtils.mkdir_p(item_dir) unless options[:pretend]

      # Provided concern
      provided_concern_path = "#{item_dir}/provided.rb"
      if File.exist?(provided_concern_path)
        say "Provided concern already exists: #{provided_concern_path}", :skip
      else
        template "provided_concern.rb.tt", provided_concern_path
        say "Created Provided concern: #{provided_concern_path}", :green
      end

      # Account flow: the hooks ProviderItem::AccountFlow needs to list and link accounts
      account_flow_path = "#{item_dir}/account_flow.rb"
      if File.exist?(account_flow_path)
        say "Account flow already exists: #{account_flow_path}", :skip
      else
        template "account_flow.rb.tt", account_flow_path
        say "Created account flow: #{account_flow_path}", :green
      end

      # Importer class
      importer_path = "#{item_dir}/importer.rb"
      if File.exist?(importer_path)
        say "Importer class already exists: #{importer_path}", :skip
      else
        template "importer.rb.tt", importer_path
        say "Created Importer class: #{importer_path}", :green
      end
    end

    def create_account_concerns
      # Create account subdirectory
      account_dir = "app/models/#{file_name}_account"
      FileUtils.mkdir_p(account_dir) unless options[:pretend]

      # DataHelpers concern (both types benefit from parse_decimal, parse_date, extract_currency)
      data_helpers_path = "#{account_dir}/data_helpers.rb"
      if File.exist?(data_helpers_path)
        say "DataHelpers concern already exists: #{data_helpers_path}", :skip
      else
        template "data_helpers.rb.tt", data_helpers_path
        say "Created DataHelpers concern: #{data_helpers_path}", :green
      end

      # Processor class
      processor_path = "#{account_dir}/processor.rb"
      if File.exist?(processor_path)
        say "Processor class already exists: #{processor_path}", :skip
      else
        template "account_processor.rb.tt", processor_path
        say "Created Processor class: #{processor_path}", :green
      end

      if investment_provider?
        # HoldingsProcessor class (investment only)
        holdings_processor_path = "#{account_dir}/holdings_processor.rb"
        if File.exist?(holdings_processor_path)
          say "HoldingsProcessor class already exists: #{holdings_processor_path}", :skip
        else
          template "holdings_processor.rb.tt", holdings_processor_path
          say "Created HoldingsProcessor class: #{holdings_processor_path}", :green
        end

        # ActivitiesProcessor class (investment only)
        activities_processor_path = "#{account_dir}/activities_processor.rb"
        if File.exist?(activities_processor_path)
          say "ActivitiesProcessor class already exists: #{activities_processor_path}", :skip
        else
          template "activities_processor.rb.tt", activities_processor_path
          say "Created ActivitiesProcessor class: #{activities_processor_path}", :green
        end
      end

      if banking_provider?
        # TransactionsProcessor class (banking only)
        transactions_dir = "#{account_dir}/transactions"
        FileUtils.mkdir_p(transactions_dir) unless options[:pretend]

        transactions_processor_path = "#{transactions_dir}/processor.rb"
        if File.exist?(transactions_processor_path)
          say "TransactionsProcessor class already exists: #{transactions_processor_path}", :skip
        else
          template "transactions_processor.rb.tt", transactions_processor_path
          say "Created TransactionsProcessor class: #{transactions_processor_path}", :green
        end
      end
    end

    # Helper to write files while respecting --pretend flag
    def write_file(path, content)
      if options[:pretend]
        say "Would modify: #{path}", :yellow
        return
      end
      File.write(path, content)
    end

    def table_name
      "#{file_name}_items"
    end

    def migration_version
      "[#{Rails::VERSION::MAJOR}.#{Rails::VERSION::MINOR}]"
    end

    def banking_provider?
      options[:type] == "banking"
    end

    def investment_provider?
      options[:type] == "investment"
    end


    def parsed_fields
      @parsed_fields ||= fields.map do |field_def|
        # Handle default values with colons (like URLs) by extracting them first
        # Format: field:type[:secret][:default=value]
        default_match = field_def.match(/default=(.+)$/)
        default_value = nil
        if default_match
          default_value = default_match[1]
          # Remove the default part for further parsing
          field_def = field_def.sub(/:?default=.+$/, "")
        end

        parts = field_def.split(":")
        field = {
          name: parts[0],
          type: parts[1] || "string",
          secret: parts.include?("secret"),
          default: default_value
        }

        field
      end
    end
end
