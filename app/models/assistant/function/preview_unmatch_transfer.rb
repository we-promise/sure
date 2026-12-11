# frozen_string_literal: true

# PreviewUnmatchTransfer — shows what unmatch_transfer would undo, fee
# deletions included, without changing anything, and issues the preview_token
# unmatch_transfer requires (see UnmatchTransferSupport and PreviewToken).
class Assistant::Function::PreviewUnmatchTransfer < Assistant::Function
  include Assistant::Function::UnmatchTransferSupport

  annotate :read_only

  class << self
    def name
      "preview_unmatch_transfer"
    end

    def description
      <<~INSTRUCTIONS
        Shows what unmatch_transfer would do, without changing anything: the
        transfer and its two transactions, the fee transactions that would be
        deleted with it, and whether the pairing would be rejected for
        auto-match. Returns that preview and the preview_token
        unmatch_transfer requires. Show the preview to the user before asking
        them to confirm.

        Pass the id of either transaction in the transfer (get_transactions
        marks them is_transfer), or the transfer_id, and the same reject you
        will pass to unmatch_transfer.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(properties: transfer_properties)
  end

  def call(params = {})
    subject = transfer_to_unmatch(params)
    return subject if subject.is_a?(Hash)

    preview_result(subject.first, preview(*subject), for_tool: Assistant::Function::UnmatchTransfer.name)
  end
end
