# The AI configuration's version stamp for one request or job, so the stamp is read once each; and,
# when the stamp can't be read, the snapshot built for this request or job alone.
class Ai::Config::Current < ActiveSupport::CurrentAttributes
  attribute :stamp, :unstamped_snapshot
end
