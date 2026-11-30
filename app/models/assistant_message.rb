class AssistantMessage < Message
  validates :ai_model, presence: true

  def role
    "assistant"
  end

  # Appends streamed (or, for non-streaming providers, whole) response text.
  #
  # Returns false without saving once the response has been stopped: the user
  # cancelled it, or the watchdog gave up on it, both from the *web* process
  # while the job holds its own in-memory copy. The write is conditional on the
  # status, so it doubles as the check and costs nothing over a plain save.
  def append_text!(text)
    return false if destroyed? || frozen?

    unless persisted?
      self.content += text
      self.status = :streaming
      return save!
    end

    update_while_status(%w[pending streaming], content: content + text, status: "streaming")
  end

  def finish_streaming!(**attributes)
    update_while_status(%w[streaming], status: "complete", **attributes)
  end

  def responding?
    !persisted? || self.class.where(id: id, status: %w[pending streaming]).exists?
  end

  # An empty bubble goes away; a partial one stays visible as failed, which the
  # responder's history builders leave out.
  def cancel!
    with_lock do
      next unless pending? || streaming?

      content.blank? ? destroy! : update!(status: :failed)
    end
  end

  private

    # The UPDATE holds the row lock until the broadcast is sent, so a concurrent
    # cancel! (which takes the same lock) always broadcasts after this one and
    # the browser ends on the cancelled state.
    def update_while_status(statuses, attributes)
      self.class.transaction do
        next false unless self.class.where(id: id, status: statuses).update_all(attributes.merge(updated_at: Time.current)).positive?

        assign_attributes(attributes)
        clear_changes_information
        broadcast_update_to chat
        true
      end
    end
end
