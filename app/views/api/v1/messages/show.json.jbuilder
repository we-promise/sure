# frozen_string_literal: true

json.id @message.id
json.chat_id @message.chat_id
json.type "user_message"
json.role "user"
json.content @message.content
json.created_at @message.created_at.iso8601
json.updated_at @message.updated_at.iso8601

# Note: AI response will be processed asynchronously
json.ai_response_status "pending"
json.ai_response_message "AI response is being generated"
