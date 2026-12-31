# Changelog

## Unreleased

### MCP OAuth scope migration

- **Reconnect existing MCP clients within 90 days of the upgrade migration.**
  New dynamic registrations default to `mcp:read`. If an old registration
  cannot request this scope, remove and re-add the connector. Revoke obsolete
  grants separately to retire broad API credentials.
- Existing public OAuth registrations are not rewritten: older MCP and JSON API
  clients cannot reliably be distinguished. At the cutoff, `/mcp` rejects tokens
  without the MCP scope. Neither refresh endpoint will renew broad permissions
  for MCP-only applications. Sure Mobile, ordinary API clients and static
  `MCP_API_TOKEN` authentication are unaffected.
- The upgrade marker is irreversible so retries cannot restart the grace period.
- Explicitly request `mcp:read_write` for write access. An existing MCP writer
  can reauthorize with `mcp:read` without replacing its registration. REST
  `read` tokens do not grant MCP access.
- Legacy credential retirement is tracked in
  [#4628](https://github.com/we-promise/sure/issues/4628).
