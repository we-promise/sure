# frozen_string_literal: true

json.partial! "chat", chat: @chat

json.messages @messages do |message|
  json.id message.id
  json.type "#{message.role}_message"
  json.role message.role
  json.content message.content
  json.model message.ai_model if message.role == "assistant"
  json.created_at message.created_at.iso8601
  json.updated_at message.updated_at.iso8601

  # The tools the assistant called on the way to this answer.
  if (tool_calls = @tool_calls[message.id]).present?
    json.tool_calls tool_calls do |tool_call|
      json.id tool_call.id
      json.function_name tool_call.name
      json.function_arguments tool_call.arguments
      json.function_result tool_call.result&.tool_result
      json.created_at tool_call.created_at.iso8601
    end
  end
end

if @pagy
  json.pagination do
    json.page @pagy.page
    json.per_page @pagy.vars[:items]
    json.total_count @pagy.count
    json.total_pages @pagy.pages
  end
end
