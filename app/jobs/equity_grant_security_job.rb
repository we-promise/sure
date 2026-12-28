# Finds the security for a grant's ticker, so the grant can be valued without
# calling a provider while a page renders.
class EquityGrantSecurityJob < ApplicationJob
  # A provider that is down or over its limit is asked again. After that the
  # grant stays unvalued until its ticker is saved again.
  retry_on(EquityGrant::SecurityLookupFailed, wait: 1.hour, attempts: 5) { }

  def perform(grant)
    grant.resolve_security!
  end
end
