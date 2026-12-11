# frozen_string_literal: true

# Signed tokens that split a write into preview and confirmation. A preview
# issues a token bound to the tool that accepts it (its purpose: the issuing
# tool's own name unless it previews for another tool), the user, the target
# record and the state the preview showed. A tool reads only tokens issued for
# its own name, and the write runs only with a token that still matches. So the
# preview can't be skipped, and a token can't be replayed on another tool or
# record, by another user, after the target changed, or after PREVIEW_TOKEN_TTL.
#
# Used by apply_rule (see RuleSupport) and by the tools that delete or undo
# data (delete_transaction, delete_category, unmatch_transfer). Each of those
# has a read-only preview tool (preview_result) that issues the token, and
# makes its change only with that token (confirm_with_preview), after checking
# the caller's access again under its locks.
module Assistant::Function::PreviewToken
  PREVIEW_TOKEN_TTL = 30.minutes

  private
    def issue_preview_token(target, state, for_tool: name)
      preview_token_verifier.generate(
        { "target_id" => target.id, "user_id" => user.id, "state" => state },
        purpose: for_tool, expires_in: PREVIEW_TOKEN_TTL
      )
    end

    # The token's payload, or nil when it is missing, forged, expired, or
    # issued to another user, target or tool.
    def read_preview_token(token, target)
      payload = preview_token_verifier.verified(token.to_s, purpose: name) if token.present?
      return nil unless payload.is_a?(Hash)
      return nil unless payload["target_id"] == target.id && payload["user_id"] == user.id

      payload
    end

    # What a preview tool returns: the preview, and a token for it that only
    # +for_tool+ accepts. Changes nothing.
    def preview_result(target, preview, for_tool:)
      {
        success: true,
        preview: preview,
        preview_token: issue_preview_token(target, preview_digest(preview), for_tool: for_tool),
        message: "Nothing was changed. Show the user this preview; only if they confirm, call #{for_tool} with the same arguments and this preview_token (it expires after #{PREVIEW_TOKEN_TTL.inspect})."
      }
    end

    # Runs the change only with a token +preview_tool+ issued for this tool,
    # this target and this exact preview; otherwise changes nothing and answers
    # preview_required. +resolve+ finds what the call acts on and checks the
    # caller's access: it returns the subject (the target first, then the rest
    # of what +preview+ takes) or an error hash. +preview+ builds the preview
    # from the subject. Inside the transaction +lock+ receives the subject and
    # locks the rows whose writers would change the preview, in their lock
    # order; then +resolve+ runs again, so access lost since the token was
    # checked gets the ordinary refusal before any preview is rebuilt or
    # returned. The block gets the rebuilt preview and the subject, so it acts
    # on the state the user was shown.
    def confirm_with_preview(params, preview_tool:, resolve:, preview:, lock: ->(target, *) { target.lock! })
      subject = resolve.call
      return subject if subject.is_a?(Hash)

      token = read_preview_token(params["preview_token"], subject.first)
      unless token
        return {
          success: false,
          error: "preview_required",
          preview_tool: preview_tool,
          message: "Nothing was changed: #{name} needs the preview_token #{preview_tool} returns for the same arguments, and this call had none, or one that expired or was issued for something else. Call #{preview_tool}, show the user the preview, and call #{name} with its preview_token only if they confirm."
        }
      end

      # Uncached: the request's query cache may hold reads from before the lock.
      ApplicationRecord.uncached do
        ApplicationRecord.transaction do
          lock.call(*subject)
          subject = resolve.call
          next subject if subject.is_a?(Hash)

          current = preview.call(*subject)
          next stale_preview(subject.first, current) unless token["state"] == preview_digest(current)

          yield current, *subject
        end
      end
    rescue ActiveRecord::RecordNotFound
      { success: false, error: "not_found", message: "It no longer exists. Nothing was changed." }
    end

    # The fresh preview, with a token this tool accepts.
    def stale_preview(target, preview)
      preview_result(target, preview, for_tool: name).merge(
        success: false,
        error: "preview_stale",
        message: "What the call would change is different since that preview. Nothing was changed; show the user this preview and, if they confirm, retry with its preview_token."
      )
    end

    # The preview_token parameter of a tool that confirms with preview_tool.
    def preview_token_property(preview_tool)
      {
        type: "string",
        description: "preview_token from #{preview_tool} with the same arguments. Nothing changes without it."
      }
    end

    def preview_digest(preview)
      Digest::SHA256.hexdigest(preview.to_json)
    end

    def preview_token_verifier
      Rails.application.message_verifier("assistant/preview")
    end
end
