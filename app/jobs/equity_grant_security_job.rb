# Finds the security for a grant's ticker, so the grant can be valued without
# calling a provider while a page renders.
class EquityGrantSecurityJob < ApplicationJob
  # A provider that is down or over its limit is asked again. After that the
  # grant stays unvalued until the nightly import asks again.
  retry_on(EquityGrant::SecurityLookupFailed, wait: 1.hour, attempts: 5) do |job, _error|
    grant = job.arguments.first
    unless grant.resolve_security!(last_try: true)
      DebugLogEntry.capture(
        category: "security_resolution",
        level: "warn",
        message: "Gave up finding a stock plan grant's security: the provider search kept failing",
        source: job.class.name,
        account: grant.account,
        metadata: { equity_grant_id: grant.id, ticker: grant.ticker }
      )
    end
  end

  def perform(grant)
    grant.resolve_security!
  end
end
