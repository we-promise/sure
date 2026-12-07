# Gives back the texts of messages taken back from a chat's queue: into the composer with Turbo,
# or on the chat page itself without JavaScript, since the session cookie can't hold a long one.
module RendersWithdrawnMessages
  private
    def render_withdrawn(chat, texts)
      respond_to do |format|
        format.turbo_stream { render "chats/withdrawn", locals: { chat:, texts: } }
        format.html { @withdrawn = texts; render "chats/show" }
      end
    end
end
