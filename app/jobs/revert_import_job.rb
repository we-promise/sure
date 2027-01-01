class RevertImportJob < ApplicationJob
  queue_as :medium_priority

  def perform(import, publisher_id: nil)
    import.publisher_id = publisher_id if publisher_id
    import.revert
  end
end
