class ImportJob < ApplicationJob
  queue_as :high_priority

  def perform(import, publish_token: nil, publisher_id: nil, matched_account_ids: nil)
    import.publisher_id = publisher_id if publisher_id
    import.matched_account_ids = matched_account_ids if matched_account_ids
    import.publish(publish_token:)
  end
end
