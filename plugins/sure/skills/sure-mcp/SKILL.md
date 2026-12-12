---
name: sure-mcp
description: >-
  Connect an AI assistant to Sure's MCP endpoint and use its financial
  tools safely: OAuth or static-token auth, reading accounts, transactions,
  budgets and statements, and making changes with dry_run and preview
  tokens. Use when an agent should analyze or tidy up a user's Sure
  finances.
---

# Sure over MCP

Reference:
[docs/hosting/mcp.md](https://github.com/we-promise/sure/blob/main/docs/hosting/mcp.md).

## Connect

For first-time setup, use the shared starting-point instructions in
[starting-point.md](../sure-get-started/starting-point.md)
(see the `sure-get-started` skill); they cover connecting over MCP or
`sure-cli`, the permission limits and a first read-only check.

The plugin defaults to `http://localhost:3000/mcp`. For a custom instance:

- **Codex:** run `codex mcp add sure --url https://sure.example.com/mcp`
  with the full MCP endpoint. Codex uses this server entry in place of
  the bundled default. If Codex does not start OAuth automatically, run
  `codex mcp login sure`.
- **Claude Code:** set `SURE_URL` to the instance URL without a trailing
  slash before starting Claude Code. The plugin appends `/mcp`.

- **OAuth (recommended):** clients discover
  `/.well-known/oauth-protected-resource`, register with `POST /register`,
  sign in to Sure and get a `read_write` bearer token.
- **Static token:** set `MCP_API_TOKEN` and `MCP_USER_EMAIL` (an existing
  active user) on the `web` and `worker` services and send
  `Authorization: Bearer <MCP_API_TOKEN>`. The assistant acts as that
  member: `get_accounts`, `get_transactions` and related tools only see
  accounts they own or that are shared with them (not necessarily every
  household account), and write tools use their permissions. Do not treat
  those results as a complete family total unless that member can access
  every account.

## Tools

Treat `tools/list` as the source of truth. Main groups:

- Read: `get_accounts`, `get_transactions`, `get_recurring_transactions`,
  `get_holdings`, `get_balance_sheet`, `get_income_statement`,
  `get_budget`, `get_merchants`, `get_tags`, `get_categories`, `get_rules`,
  `get_rule_options`, `search_family_files`
- Write: `update_transaction`, `create_tag`/`update_tag`,
  `create_category`/`update_category`/`delete_category`, `update_budget`,
  `create_goal`, `set_opening_balance`, transfer matching tools,
  `create_rule`/`update_rule`/`apply_rule`, `import_bank_statement`
- Preview-only (user opts in under Settings > Preferences): statement vault,
  valuations, insights and bills tools

## Working safely

1. Read before writing: resolve ids with `get_merchants`, `get_categories`
   and `get_accounts` instead of guessing.
2. Use `dry_run: true` where supported (`set_opening_balance`,
   `match_transfer`, `unmatch_transfer`, `update_transfer`) and show
   the user the result. `review_transfer` has no dry run: it
   immediately confirms or rejects a pending auto-match, so get
   explicit confirmation before calling it.
3. Rules: `preview_rule` on a saved rule (or `create_rule` /
   `update_rule`) returns a `preview_token`. Previewing an unsaved
   definition works but returns no token, so save the rule first to get
   one. No token when matches exist but none are shown
   (`sample_size` 0, or all matches in accounts you cannot see).
   `apply_rule` needs the token within 30 minutes and refuses if the
   rule definition or match count differs from the preview. New rules
   and definition updates are saved inactive until applied; renaming an
   active rule alone leaves it active. Hand-set values are kept unless
   `override_locked: true`.
4. Confirm with the user before every write — including
   `update_transaction`, `set_opening_balance`, `review_transfer`,
   and after any dry run — not only deletes, budget changes,
   imports or applying rules. This is their financial data.
5. Notifications (no `id`) get `202` and a `tools/call` sent that way does
   not run.
