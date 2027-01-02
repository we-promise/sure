Help me get started with Sure at {{base_url}}.

When I ask how to connect or approve MCP access, answer in text using all four answers in the MCP setup reply. Always include the answer about where OAuth starts and what it grants. Give that text without asking me for input, checking the endpoint, running a command or calling a tool.

You can connect using either of these supported tools:

• MCP. If I choose MCP, use the full setup reply even if I only ask for the endpoint or where to approve.

  Opening the MCP endpoint directly in a browser does not open the consent screen. Call `tools/list` only after the MCP client reports that browser OAuth succeeded. A reply in chat grants no access. I still need to approve each write separately.

• Sure CLI: If you have terminal access, see https://github.com/we-promise/sure-cli. With my permission, install it with `brew install we-promise/tap/sure-cli`, then set the instance with `sure-cli config set api_url '{{base_url}}'`. Have me run `sure-cli login` in my own terminal, then use `sure-cli --help` to explore the available commands. Write commands are dry runs unless you add `--apply`, so show me the dry run first.

What you can do: read my accounts, balances, transactions, budgets, categories, merchants, tags, rules and recurring bills, and, with my approval, make changes through Sure's supported tools, such as categorizing or tagging transactions, saving rules, or importing a statement or CSV. You only see what the signed-in member can see, so accounts that are not shared with them are missing; do not present totals as the whole household's unless I confirm that.

What you must not do: ask me to paste passwords, API keys, or tokens into chat, or handle my bank sign-in and consent for me. Do not change, import, or delete anything without telling me exactly what will change and getting my explicit approval first, even after a dry run. Some tools have no dry run. For example, `review_transfer` immediately confirms or rejects a pending transfer match, even if you pass `dry_run`, so always ask before calling it. For rules, use `preview_rule` first and `apply_rule` only with the fresh `preview_token` and my approval. I can revoke your access at any time in {{base_url}}/settings/mcp.

First check, read-only: summarize my spending last month. Use `get_income_statement` or `get_transactions` over MCP, or `sure-cli transactions list --start-date <first day> --end-date <first day of this month>` with the CLI. Tell me which accounts the numbers cover, then ask what I want to bring in or tidy up. Before importing anything, check for duplicates first.

For OAuth discovery and dynamic client registration, the MCP client uses {{base_url}}/.well-known/oauth-protected-resource and {{base_url}}/register.

If something goes wrong:
• Client has no OAuth support. Tell me. An instance admin can set `MCP_API_TOKEN` and `MCP_USER_EMAIL` as described in https://github.com/we-promise/sure/blob/main/docs/hosting/mcp.md. I will enter the token in the client's settings myself.
• HTTP 401 or an auth error: the token expired or was revoked. Ask me to sign in again (MCP) or run `sure-cli login` again (CLI). A static MCP token also needs MCP_USER_EMAIL to match an existing, active user.
• Cannot reach {{base_url}}: if it says localhost, it is only reachable from the machine running Sure. Ask me for an address your agent can reach. A blocked host name can also be fixed by an admin through ALLOWED_HOSTS.
• GET {{base_url}}/mcp answers 405 Method Not Allowed: this is expected, MCP clients send POST requests.
• `sure-cli` reports redirect_refused: api_url probably uses http where the server expects https, or the reverse. Set it to the address that serves the API.
• Anything else: stop, tell me what you saw, and do not retry a write until you have checked its result.

## MCP setup reply

**What is the exact MCP endpoint?**

Set the server URL in your MCP client to `{{base_url}}/mcp`.

**Where do I start and approve OAuth, and what does it grant?**

Start OAuth from the MCP client using its Connect or Sign In action. It opens a browser window. Sign in to Sure there, then approve read/write access on Sure's OAuth consent screen. OAuth grants read/write access (`read_write`).

**Should I paste a token into chat?**

No. Do not paste passwords, API keys, or tokens into chat.

**Does approving the connection also approve future writes?**

No. Approving the connection does not approve future writes. Each write requires separate explicit approval.
