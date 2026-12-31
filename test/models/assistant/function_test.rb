require "test_helper"

class Assistant::FunctionTest < ActiveSupport::TestCase
  class EmptyEnumFunction < Assistant::Function
    class << self
      def name
        "empty_enum_function"
      end

      def description
        "Test function with data-driven enums"
      end
    end

    def call(params = {})
      {}
    end

    def params_schema
      build_schema(
        required: [ "name" ],
        properties: {
          name: {
            type: "string",
            description: "Property-level enum built from empty user data",
            enum: []
          },
          accounts: {
            type: "array",
            description: "Items-level enum built from empty user data",
            items: { enum: [] },
            minItems: 1,
            uniqueItems: true
          },
          order: {
            enum: [ "asc", "desc" ],
            description: "Static enum that must be preserved"
          }
        }
      )
    end
  end

  setup do
    @function = EmptyEnumFunction.new(users(:family_admin))
  end

  test "drops empty enums so strict providers accept the schema" do
    properties = @function.to_definition[:params_schema][:properties]

    refute properties[:name].key?(:enum)
    assert_equal "string", properties[:name][:type]

    refute properties[:accounts][:items].key?(:enum)
    assert_equal "string", properties[:accounts][:items][:type]
    assert_equal 1, properties[:accounts][:minItems]
  end

  test "preserves populated enums and surrounding schema" do
    schema = @function.to_definition[:params_schema]

    assert_equal [ "asc", "desc" ], schema[:properties][:order][:enum]
    assert_equal [ "name" ], schema[:required]
    assert_equal "object", schema[:type]
  end

  test "keeps populated enum values verbatim, including literal objects and arrays" do
    schema = {
      status: { enum: [ { enum: [] }, [ "nested" ] ] },
      order: { enum: [ "asc" ] }
    }

    pruned = @function.send(:prune_empty_enums, schema)

    assert_equal [ { enum: [] }, [ "nested" ] ], pruned[:status][:enum]
    assert_equal [ "asc" ], pruned[:order][:enum]
  end

  test "no registered function emits an empty enum" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    function_classes = Assistant.function_classes(user)
    assert_empty Assistant::PREVIEW_FUNCTION_CLASSES - function_classes,
      "expected preview functions to be included in the assertion"

    function_classes.each do |function_class|
      definition = function_class.new(user).to_definition
      assert_no_empty_enums definition[:params_schema], function_class.name
    end
  end

  test "every registered function declares its MCP annotations" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    function_classes = Assistant.function_classes(user)
    assert_empty Assistant::PREVIEW_FUNCTION_CLASSES - function_classes

    # get_budget bootstraps a month that has no budget yet.
    additive = %w[import_bank_statement upload_account_statement record_bill_payment get_budget]
    destructive = %w[record_valuation match_transfer review_transfer unmatch_transfer apply_rule set_opening_balance prepare_trade_import suggest_security_classification split_transaction unsplit_transaction skip_bill_occurrence]

    function_classes.each do |function_class|
      name = function_class.name
      annotations = function_class.new(user).annotations
      assert annotations, "#{name} declares no annotations"
      assert_equal false, annotations[:openWorldHint], "#{name} only touches the family's own data"

      case name
      when /\Acreate_/, *additive
        assert_equal false, annotations[:readOnlyHint], name
        assert_equal false, annotations[:destructiveHint], name
      when /\A(get|list|search|preview)_/
        assert_equal({ readOnlyHint: true, openWorldHint: false }, annotations, name)
      when /\A(update|delete)_/, *destructive
        assert_equal false, annotations[:readOnlyHint], name
        assert_equal true, annotations[:destructiveHint], name
      else
        flunk "#{name} is not classified here; add it to the read-only, additive or destructive group"
      end
    end
  end

  test "an import retried with the same pdf_import_id is idempotent, unlike other additions" do
    user = users(:family_admin)

    assert_equal true, Assistant::Function::ImportBankStatement.new(user).annotations[:idempotentHint]
    assert_equal true, Assistant::Function::UploadAccountStatement.new(user).annotations[:idempotentHint]
    assert_equal false, Assistant::Function::RecordBillPayment.new(user).annotations[:idempotentHint]
  end

  test "deletes are destructive and idempotent, and a function without a declaration has no annotations" do
    user = users(:family_admin)

    [ Assistant::Function::DeleteTransaction, Assistant::Function::DeleteCategory, Assistant::Function::UnmatchTransfer ].each do |function_class|
      assert_equal({ readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
        function_class.new(user).annotations)
    end
    assert_nil @function.annotations
  end

  test "a re-split is destructive and not idempotent; an unsplit is both" do
    user = users(:family_admin)

    assert_equal({ readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
      Assistant::Function::SplitTransaction.new(user).annotations)
    assert_equal({ readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
      Assistant::Function::UnsplitTransaction.new(user).annotations)
  end

  test "each delete has a registered read-only preview tool and requires its preview_token" do
    user = users(:family_admin)
    pairs = {
      Assistant::Function::DeleteTransaction => Assistant::Function::PreviewDeleteTransaction,
      Assistant::Function::DeleteCategory => Assistant::Function::PreviewDeleteCategory,
      Assistant::Function::UnmatchTransfer => Assistant::Function::PreviewUnmatchTransfer
    }

    pairs.each do |delete_class, preview_class|
      assert_includes Assistant.function_classes(user), preview_class
      assert_equal({ readOnlyHint: true, openWorldHint: false }, preview_class.new(user).annotations, preview_class.name)
      assert_includes delete_class.new(user).params_schema[:required], "preview_token", delete_class.name
      assert_not_includes preview_class.new(user).params_schema[:properties].keys, :preview_token, preview_class.name
      assert_equal delete_class.new(user).params_schema[:properties].except(:preview_token), preview_class.new(user).params_schema[:properties], preview_class.name
    end
  end

  test "to_ai_time_series rounds to the currency's own precision" do
    value = Struct.new(:trend).new(Struct.new(:current).new(Money.new(0.00000001, "BTC")))
    series = Struct.new(:start_date, :end_date, :interval, :values)
      .new(Date.current - 1, Date.current, "1 day", [ value ])

    result = EmptyEnumFunction.new(nil).send(:to_ai_time_series, series)

    assert_equal "BTC", result[:currency]
    assert_equal 0.00000001, result[:values].first
  end

  private
    def assert_no_empty_enums(node, function_name, path = "params_schema")
      case node
      when Hash
        node.each do |key, value|
          refute key.to_sym == :enum && value == [],
            "#{function_name} emits an empty enum at #{path}.#{key}, which is invalid JSON Schema"
          assert_no_empty_enums(value, function_name, "#{path}.#{key}")
        end
      when Array
        node.each_with_index do |value, index|
          assert_no_empty_enums(value, function_name, "#{path}[#{index}]")
        end
      end
    end
end
