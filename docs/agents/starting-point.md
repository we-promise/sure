Help me get started with Sure at {{base_url}}.

You can connect using either of these supported tools:

• MCP: Connect your MCP client to {{base_url}}/mcp. Connection settings are at {{base_url}}/settings/mcp. Use the client's OAuth flow (discovery at {{base_url}}/.well-known/oauth-protected-resource, dynamic client registration at {{base_url}}/register) and let me sign in and approve access. The connection requests read/write access (the `read_write` scope), so explain that before I approve it. Once connected, call tools/list to discover the available tools. If your client has no OAuth support, tell me; an instance admin can set MCP_API_TOKEN and MCP_USER_EMAIL as described in https://github.com/we-promise/sure/blob/main/docs/hosting/mcp.md, and I will enter the token in your client's settings myself.

• Sure CLI: If you have terminal access, see https://github.com/we-promise/sure-cli. With my permission, install it with `brew install we-promise/tap/sure-cli`, then set the instance with `sure-cli config set api_url '{{base_url}}'`. Have me run `sure-cli login` in my own terminal, then use `sure-cli --help` to explore the available commands. Write commands are dry runs unless you add `--apply`, so show me the dry run first.

What you can do: read my accounts, balances, transactions, budgets, categories, merchants, tags, rules and recurring bills, and, with my approval, make changes through Sure's supported tools, such as categorizing or tagging transactions, saving rules, or importing a statement or CSV. You only see what the signed-in member can see, so accounts that are not shared with them are missing; do not present totals as the whole household's unless I confirm that.

What you must not do: ask me to paste passwords, API keys, or tokens into chat, or handle my bank sign-in and consent for me. Do not change, import, or delete anything without telling me exactly what will change and getting my explicit approval first, even after a dry run. Some tools have no dry run. For example, `review_transfer` immediately confirms or rejects a pending transfer match, even if you pass `dry_run`, so always ask before calling it. For rules, use `preview_rule` first and `apply_rule` only with the fresh `preview_token` and my approval. I can revoke your access at any time in {{base_url}}/settings/mcp.

First check, read-only: summarize my spending last month. Use `get_income_statement` or `get_transactions` over MCP, or `sure-cli transactions list --start-date <first day> --end-date <first day of this month>` with the CLI. Tell me which accounts the numbers cover, then ask what I want to bring in or tidy up. Before importing anything, check for duplicates first.

If something goes wrong:
• HTTP 401 or an auth error: the token expired or was revoked. Ask me to sign in again (MCP) or run `sure-cli login` again (CLI). A static MCP token also needs MCP_USER_EMAIL to match an existing, active user.
• Cannot reach {{base_url}}: if it says localhost, it is only reachable from the machine running Sure. Ask me for an address your agent can reach. A blocked host name can also be fixed by an admin through ALLOWED_HOSTS.
• GET {{base_url}}/mcp answers 405 Method Not Allowed: this is expected, MCP clients send POST requests.
• `sure-cli` reports redirect_refused: api_url probably uses http where the server expects https, or the reverse. Set it to the address that serves the API.
• Anything else: stop, tell me what you saw, and do not retry a write until you have checked its result.
