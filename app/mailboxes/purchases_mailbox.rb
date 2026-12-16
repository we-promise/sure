# Receives forwarded order emails from the order mailbox. Only email from a configured sender or
# plus tag, passing sender authentication, from an active user with preview features on, becomes a
# purchase; everything else is bounced without a reply and logged for the settings page.
class PurchasesMailbox < ApplicationMailbox
  def process
    resolver = PurchaseInbox::SenderResolver.new(mail)
    result = resolver.result
    return reject!(result.reason, from: resolver.from_address) if result.reason

    user = result.user
    # A deactivated member's routes stay, but nothing more is recorded for them.
    return reject!("inactive", from: resolver.from_address, user:) unless user.active?

    unless user.preview_features_enabled?
      notify_preview_required(user)
      return reject!("preview_required", from: resolver.from_address, user:)
    end

    # The same email routed again (Action Mailbox retries a failed one) reuses its purchase; one
    # that was read already is left alone.
    purchase = previous_purchase(user)
    if purchase
      return unless reopen(purchase)

      store_original(purchase) unless purchase.original_email.attached?
    else
      purchase = create_purchase(user)
      return unless purchase
    end
    start_reading(purchase)
  end

  private
    # Under the purchase's lock, so a purchase another retry read meanwhile isn't read again. One
    # still processing is read again only when no run is left to read it: its first run's worker
    # may have died, but a run still waiting will read it.
    def reopen(purchase)
      ReceiptLocks.hold(purchase:) do
        next false unless purchase.processing? || purchase.failed?
        next false if purchase.processing? && being_read?(purchase)

        purchase.update!(status: :processing, error: nil)
        true
      end
    end

    # A run is deleted when it ends.
    def being_read?(purchase)
      Ai::GenerationRun.where(feature: "extract_purchase", id: Ai::GenerationRun::Item.where(item_id: purchase.id).select(:run_id)).exists?
    end

    # By the inbound email's Message-ID, which Action Mailbox makes up for an email without one,
    # so a retry of such an email finds its purchase too.
    def previous_purchase(user)
      return if inbound_email.message_id.blank?

      Purchase.email.find_by(user:, inbound_email_message_id: inbound_email.message_id)
    end

    # Created with its original or not at all, so a retry of this email doesn't leave a
    # purchase behind that nothing will read. nil when another routing of the same email created
    # it meanwhile: that routing reads it.
    def create_purchase(user)
      purchase = nil
      with_uploaded_original do |blob|
        # A family transfer takes the same lock, so the purchase lands in the family the user is
        # in now. Routings of the same email take it too, so only one creates the purchase.
        ReceiptLocks.hold(user:) do
          next if previous_purchase(user)

          # The subject names the email in a failure notice sent before anything was read.
          purchase = Purchase.create!(
            family: user.family, user:, source: :email, status: :processing, inbound_email_message_id: inbound_email.message_id,
            ai_metadata: { "subject" => mail.subject }.compact
          )
          purchase.original_email.attach(blob)
        end
      end
      purchase
    end

    # For a purchase routed before without its original. When storing it fails the purchase is
    # marked failed and the error re-raised, so Action Mailbox keeps the email failed and routing
    # it again stores the original and reads it.
    def store_original(purchase)
      with_uploaded_original { purchase.original_email.attach(_1) }
    rescue StandardError => e
      purchase.update!(status: :failed, error: "The original email couldn't be stored: #{e.message}")
      raise
    end

    # The original's bytes are stored before its attachment is saved, so another routing that
    # sees the attachment can read the file. The blob is saved before its bytes go up, so one
    # whose upload fails, or that ends up unattached, is deleted again.
    def with_uploaded_original
      io = StringIO.new(inbound_email.source)
      blob = ActiveStorage::Blob.create_after_unfurling!(io:, filename: "order.eml", content_type: "message/rfc822")
      blob.upload_without_unfurling(io)
      yield blob
    ensure
      blob.purge_later if blob && !ActiveStorage::Attachment.exists?(blob_id: blob.id)
    end

    # Checked again and started under the purchase's lock, so of two routings of the same email
    # that both got this far only one starts a run. The run's job is queued once the run commits,
    # and delivered again if the queue loses it. A purchase whose run can't even be saved is failed
    # rather than left processing, so the user can read it again from its page; under its lock
    # again, and only while no other routing's run reads it.
    def start_reading(purchase)
      ReceiptLocks.hold(purchase:) do
        next unless purchase.processing? && !being_read?(purchase)

        Ai::GenerationRun.enqueue(:extract_purchase, family: purchase.family, ids: [ purchase.id ])
      end
    rescue StandardError => e
      ReceiptLocks.hold(purchase:) do
        next unless purchase.processing? && !being_read?(purchase)

        purchase.update!(status: :failed, error: "The email couldn't be queued for reading: #{e.message}")
      end
      DebugLogEntry.capture(
        category: "purchase_inbox",
        level: "error",
        message: "Couldn't queue a forwarded order email for reading: #{e.message}",
        source: self.class.name,
        user: purchase.user,
        metadata: { purchase_id: purchase.id, inbound_email_id: inbound_email.id, error_class: e.class.name }
      )
    end

    def reject!(reason, from:, user: nil)
      DebugLogEntry.capture(
        category: "purchase_inbox",
        level: "info",
        message: "Order email rejected: #{reason}",
        source: self.class.name,
        user:,
        metadata: { inbound_email_id: inbound_email.id, reason:, from:, subject: mail.subject }
      )
      bounced!
    end

    # At most one reminder a day, so a mail filter forwarding many orders doesn't flood the user.
    # Checked and recorded under the user's lock, on the current preferences.
    def notify_preview_required(user)
      today = Date.current.iso8601
      due = false
      user.with_locked_preferences do |preferences|
        next if preferences["purchase_inbox_preview_notice_on"] == today

        preferences["purchase_inbox_preview_notice_on"] = today
        due = true
      end
      queue_preview_required(user, today) if due
    end

    # A reminder that can't be queued takes today's mark off again, so the user's next email tries
    # once more; the email is still bounced and listed.
    def queue_preview_required(user, today)
      PurchaseMailer.with(user:).preview_required.deliver_later
    rescue StandardError => e
      user.with_locked_preferences { _1.delete("purchase_inbox_preview_notice_on") if _1["purchase_inbox_preview_notice_on"] == today }
      DebugLogEntry.capture(
        category: "purchase_inbox",
        level: "warn",
        message: "Couldn't queue the preview features reminder: #{e.message}",
        source: self.class.name,
        user:,
        metadata: { inbound_email_id: inbound_email.id, error_class: e.class.name }
      )
    end
end
