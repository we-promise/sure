# frozen_string_literal: true

# PreviewDeleteTransaction — shows what delete_transaction would remove,
# without changing anything, and issues the preview_token delete_transaction
# requires (see DeleteTransactionSupport and PreviewToken).
class Assistant::Function::PreviewDeleteTransaction < Assistant::Function
  include Assistant::Function::DeleteTransactionSupport

  annotate :read_only

  class << self
    def name
      "preview_delete_transaction"
    end

    def description
      <<~INSTRUCTIONS
        Shows what delete_transaction would remove, without changing anything:
        the transaction, a split's children and, for a transfer leg, the
        transfer, its other leg (which stays) and the fee transactions deleted
        with it. Returns that preview and the preview_token delete_transaction
        requires. Show the preview to the user before asking them to confirm.

        Refuses the cases delete_transaction refuses (a split child, a split
        with a part linked as a transfer, a transfer with fees in an account
        the user cannot write), without a token.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: %w[id], properties: transaction_properties)
  end

  def call(params = {})
    subject = transaction_to_delete(params)
    return subject if subject.is_a?(Hash)

    preview_result(subject.first, preview(*subject), for_tool: Assistant::Function::DeleteTransaction.name)
  end
end
