# The AI configuration's version stamp for one request or job, so the stamp is read once each.
class Ai::Config::Current < ActiveSupport::CurrentAttributes
  attribute :stamp
end
