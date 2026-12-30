class ImportJob < ApplicationJob
  queue_as :high_priority

  def perform(import, publish_token: nil, publisher_id: nil)
    import.publisher_id = publisher_id if publisher_id
    import.publish(publish_token:)
  end
end
