class ImportJob < ApplicationJob
  queue_as :high_priority

  def perform(import, publish_token: nil, publisher_id: nil, account_matches: nil)
    import.publisher_id = publisher_id if publisher_id
    import.encrypted_account_matches = account_matches if account_matches
    import.publish(publish_token:)
  end
end
