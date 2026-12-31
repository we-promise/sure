# MCP Server for External AI Assistants

Sure includes a Model Context Protocol (MCP) server endpoint that allows external AI assistants like Claude.ai, Claude Desktop, GPT agents, or custom AI clients to query and act on your financial data.

## What is MCP?

[Model Context Protocol](https://modelcontextprotocol.io/) is a JSON-RPC 2.0 protocol that enables AI assistants to access structured data and tools from external applications. Instead of copying and pasting financial data into a chat window, your AI assistant can directly query Sure's data through a secure API.

This is useful when:
- You want to use an external AI assistant (Claude, GPT, custom agents) to analyze your Sure financial data
- You prefer to keep your LLM provider separate from Sure
- You're building custom AI agents that need access to financial tools

## Authentication Modes

Sure supports two ways to authenticate MCP clients:

### 1. OAuth 2.0 / dynamic client registration (recommended)

This is the best option for Claude.ai, ChatGPT (via the OpenAI Secure MCP
Tunnel), and other MCP clients that support OAuth. Sure exposes:

- `/.well-known/oauth-protected-resource` (and the resource-scoped
  `/.well-known/oauth-protected-resource/mcp`)
- `/.well-known/oauth-authorization-server`
- `POST /register` for dynamic client registration

These endpoints let a compatible MCP client register, redirect the user to
Sure for consent, and receive a bearer token for MCP only:

| OAuth scope | Grants |
|-------------|--------|
| `mcp:read` | Only the tools allowed in [read-only mode](#read-only-mode) |
| `mcp:read_write` | Full MCP access, including tools that can change data |

New registrations default to `mcp:read`. A client that needs to write must
explicitly include `mcp:read_write` when registering. If a client registers
both scopes, omitting `scope` at authorization time grants only `mcp:read`.
A client registered for `mcp:read_write` can explicitly request `mcp:read`
without re-registering. A client registered only for `mcp:read` cannot request
write access later without updating or replacing its registration.

Unsupported scopes, including the REST API's `read` and `read_write`, are
ignored during MCP registration. The response reports the registered scope.
Neither MCP scope grants REST API access, and an API token with only `read`
does not grant MCP access.

### 2. Static bearer token via environment variables

This is the fallback for custom agents, scripts, and deployments where OAuth
isn't practical, or where you want to pin the MCP server to a specific Sure
user regardless of which client connects.

Set these environment variables:

| Variable | Description | Example |
|----------|-------------|---------|
| `MCP_API_TOKEN` | Bearer token for authentication | `your-secret-token-here` |
| `MCP_USER_EMAIL` | Email of the Sure user whose data the assistant can access | `user@example.com` |
| `MCP_API_TOKEN_SCOPE` | Optional. `read` or `read_write` — separate from OAuth scope names. Defaults to `read_write`, matching this token's historical behavior. | `read` |

`MCP_API_TOKEN` and `MCP_USER_EMAIL` are both required for the static-token
flow. OAuth clients using the MCP discovery and dynamic registration
endpoints do not need these variables. An `MCP_API_TOKEN_SCOPE` value other
than `read` or `read_write` is rejected — the token fails to authenticate
rather than silently falling back to full access.

> [!IMPORTANT]
> In ChatGPT's Secure MCP Tunnel UI, selecting "Authentication: None" for the
> tunnel does **not** mean Sure's `/mcp` endpoint is reachable anonymously —
> the tunnel client injects the bearer token locally via `MCP_EXTRA_HEADERS`
> (or equivalent), and Sure still requires and checks it on every request. Do
> not expose `/mcp` without a token (or an OAuth-authenticated client)
> configured on the Sure side.

### Generating a secure token

Generate a random token for `MCP_API_TOKEN`:

```bash
# macOS/Linux
openssl rand -base64 32

# Or use any secure password generator
```

### Choosing the user for static-token auth

The `MCP_USER_EMAIL` must match the email address of an existing, active Sure user. The AI assistant will have access to all financial data for that user's family.

> [!CAUTION]
> The AI assistant can call the MCP tools available to the specified user. This includes reading financial data and write-capable tools such as statement import, goal/category/tag changes, transaction updates, and budget updates. Only set this for users you trust with your AI provider.

## Read-only mode

A connection ends up limited to read-only tools when any of the following is
true — they compose, and any one of them is enough:

| Source | Effect |
|--------|--------|
| OAuth token scoped `mcp:read` | That connection only (the normal case — see [Authentication Modes](#authentication-modes)) |
| `MCP_API_TOKEN_SCOPE=read` | The static token only |
| `MCP_READ_ONLY=true` | Kill switch: **every** MCP connection, regardless of how it authenticated, including an OAuth token scoped `mcp:read_write` |

Recommended setups:

- **ChatGPT via OAuth (recommended):** register it with the default scope
  (`mcp:read`) — no environment variable needed. See
  [Authentication Modes](#authentication-modes).
- **Claude via the static token, keeping ChatGPT read-only:** there is only
  one `MCP_API_TOKEN` per install, so this only works if ChatGPT uses OAuth
  (`mcp:read` scope) and the static token — with `MCP_API_TOKEN_SCOPE` unset or
  `read_write` — is reserved for Claude. Two *static* tokens at different
  scopes are not supported; use OAuth for whichever client needs a scope
  different from the static token's.
- **Lock down `/mcp` entirely, regardless of who connects:**
  ```bash
  MCP_READ_ONLY=true
  ```

### What "read-only" actually restricts

Read-only mode is enforced with an explicit allowlist of tool classes whose
implementation was read and confirmed to perform no `INSERT`, `UPDATE`,
`DELETE`, file write, or other mutation — not a naming convention like
"starts with `get_`". Both `tools/list` and `tools/call` consult the same
filtered list, so a write tool is not only hidden from discovery, it also
cannot be invoked by a client that already knows (or guesses) its exact name:
calling `update_transaction` under a read-only credential returns the same
"Unknown tool" error as calling a name that does not exist at all — the
response does not confirm the tool exists but is forbidden.

Allowed in read-only mode: `get_transactions`, `get_recurring_transactions`,
`get_uncategorized_transactions`, `get_transfer_match_candidates`,
`get_accounts`, `get_holdings`, `get_balance_sheet`, `get_income_statement`,
`get_tags`, `get_categories`, `get_merchants`, `get_rules`,
`get_rule_options`, `preview_rule` (it only reads and signs a token; the
`apply_rule` it feeds is not reachable), and, for users
with preview features enabled, `list_account_statements`,
`get_account_statement`, `get_statement_coverage`, `get_valuations`,
`get_insights`, `get_bills`, `get_bill_details`, `get_paycheck_plan`,
`get_bill_audit`.

In read-only mode, these tools use only stored exchange rates. If a conversion
needs a rate that is not stored, the tool returns a `missing_exchange_rate`
error. It does not contact the rate provider or queue a balance refresh.

Never allowed in read-only mode, even though the name suggests otherwise:
`get_budget` — its default (current-month) path calls
`Budget.find_or_bootstrap`, which creates the month's budget record on first
access. `search_family_files` and `get_document_text` are excluded because they
expose uploaded documents, not because they mutate state. Write tools (`create_goal`, `create_tag`, `update_tag`, `create_category`,
`update_category`, `create_transaction`, `update_transaction`, `delete_transaction`, `update_budget`,
`import_bank_statement`, `upload_account_statement`, `record_valuation`,
`create_bill`, `update_bill`, `record_bill_payment`, `create_rule`, `update_rule`,
`apply_rule`, `unmatch_transfer`, `set_opening_balance`) performs a real mutation.

### Sessions and read-only mode

A session is created by `initialize` and keeps the access mode of the
credential that opened it, so it can never escalate beyond it.

An MCP session (`Mcp-Session-Id`) remembers the access mode of the credential
that created it and never grants more than that for the life of the session,
even after its expiration is extended or a request authenticates with a
read-write token. Sessions created before this feature existed (no stored
access mode) are treated as read-write, matching what every session meant
before read-only mode was introduced.

## Configuration

### Docker Compose

Add the environment variables to your `compose.yml`:

```yaml
x-rails-env: &rails_env
  MCP_API_TOKEN: your-secret-token-here
  MCP_USER_EMAIL: user@example.com
  # Optional — see "Read-only mode" above
  # MCP_API_TOKEN_SCOPE: "read"
  # MCP_READ_ONLY: "true"
```

Both `web` and `worker` services inherit this configuration.

### Kubernetes (Helm)

Add the variables to your `values.yaml` or set them via Secrets:

```yaml
env:
  MCP_API_TOKEN: your-secret-token-here
  MCP_USER_EMAIL: user@example.com
  # Optional — see "Read-only mode" above
  # MCP_API_TOKEN_SCOPE: "read"
  # MCP_READ_ONLY: "true"
```

Or create a Secret and reference it:

```yaml
envFrom:
  - secretRef:
      name: sure-mcp-credentials
```

## Protocol Details

The MCP endpoint is available at:

```
POST /mcp
```

### Authentication

MCP supports OAuth authorization-code flow for clients such as Claude Code.
Clients should discover the protected-resource metadata, register dynamically,
request the advertised MCP scope, and send the resulting access token as a
Bearer token. New clients default to `mcp:read`; see
[Authentication Modes](#authentication-modes).

**Reconnect within 90 days of upgrading.** The upgrade migration records its
first run in the installation database. Restarts and migration retries do not
extend this window. Fresh schema loads without the marker have no legacy window.

Older public OAuth registrations do not identify whether they were created for
MCP or the JSON API. Sure leaves their scopes, tokens and grants untouched.
Reauthorize with `mcp:read` or `mcp:read_write`. If your registration only supports
`read_write`, remove and re-add the connector to register a new client.
Clients can omit the scope on the new registration for read-only access or request `mcp:read_write`
explicitly. Revoke obsolete authorizations separately to retire broad credentials.

Before the cutoff, valid legacy `read_write` tokens can still access MCP. At
the cutoff and afterward, `/mcp` returns HTTP 403 `insufficient_scope` for
tokens without MCP access. Neither OAuth nor API refresh will renew a legacy
`read_write` token for an MCP-only public application after the window closes.
The deadline does not extend token lifetimes, revoke JSON API permissions,
or change refresh behavior for ordinary API applications or Sure Mobile.

For self-hosted deployments or clients without OAuth support, requests may use
the static `MCP_API_TOKEN` as a Bearer token:

```
Authorization: Bearer <token>
```

That token can come from either:

- an OAuth authorization flow handled by the MCP client, or
- the static `MCP_API_TOKEN` environment variable described above.

### Supported Methods

Sure implements the following JSON-RPC 2.0 methods:

| Method | Description |
|--------|-------------|
| `initialize` | Protocol handshake, returns server info and capabilities |
| `tools/list` | Lists available financial tools with schemas |
| `tools/call` | Executes a tool with provided arguments |

A JSON-RPC notification (a message without an `id`, such as `notifications/initialized`) gets
`202 Accepted` with an empty body, as MCP's Streamable HTTP transport requires. A `tools/call`
sent as a notification doesn't run.

### Protocol versions

Sure accepts the `2025-03-26` and `2025-06-18` MCP protocol versions,
resolved per request from the `MCP-Protocol-Version` header and falling back
to `2025-06-18`. Any other value is rejected with `400 Bad Request`.
`initialize` negotiates its own `protocolVersion` from the request
`params`, and returns an `Mcp-Session-Id` that later requests may (but need
not) send back.

### Available Tools

The MCP endpoint exposes the same tool registry used by Sure's built-in assistant. Clients should treat `tools/list` as the source of truth.

At the time of writing, `tools/list` includes:

| Tool | Description |
|------|-------------|
| `get_transactions` | Search transactions with filters (exact names or ids), sorting by date or absolute amount, and pagination |
| `get_recurring_transactions` | Detected and manual recurring transactions (subscriptions, bills, salaries) with expected dates and per-currency totals |
| `get_accounts` | Accounts with ids and current balances; pass `include_balance_series: true` for a period-bounded history series |
| `get_holdings` | Query investment holdings |
| `get_balance_sheet` | Net worth, assets and liabilities with a configurable history period and interval |
| `get_income_statement` | Income and expenses for a period, with optional monthly series, prior-period comparison and account filtering |
| `get_budget` | Budget summary for a month, with optional prior months |
| `get_merchants` | Merchants with the ids `update_transaction` accepts and the exact names `get_transactions` filters on |
| `get_tags` | Tags with pagination |
| `get_categories` | Categories with hierarchy and pagination |
| `create_goal` | Create a savings goal linked to depository accounts |
| `set_opening_balance` | Set a manual account's opening balance and the date it applies from, reporting whether the current balance changes. Supports `dry_run` |
| `unmatch_transfer` | Unlink a confirmed or pending transfer (by either transaction's id) so a wrong match can be redone; rejects the pairing for auto-match by default. Supports `dry_run` |
| `update_transfer` | Switch a confirmed transfer into an investment or crypto account between an investment contribution (counted as spending) and a plain transfer, e.g. when a brokerage or crypto account only converts currency. Supports `dry_run` |
| `create_tag` / `update_tag` | Manage tags |
| `create_category` / `update_category` / `delete_category` | Manage categories: create, rename, recolor, move between parents, and delete (optionally moving transactions to a replacement) |
| `update_transaction` | Edit a transaction's name, date, amount, notes, category, merchant, tags and investment activity label, or mark it one-time |
| `create_transaction` | Create a new transaction on one of the user's accounts |
| `delete_transaction` | Permanently delete a transaction from the ledger (destructive, irreversible) |
| `split_transaction` / `unsplit_transaction` | Split a transaction into parts with their own amounts, categories and tags (optionally excluding some, e.g. a flatmate's share), re-split it, or undo the split |
| `get_transfer_match_candidates` | A transaction's current transfer (including a pending auto-match) or the transactions it could be matched with, as in the "Match transfer" dialog |
| `match_transfer` | Match a transaction as a transfer with an existing counterpart, or create the counterpart in a target account (e.g. a manual loan). Supports `dry_run` |
| `review_transfer` | Confirm or reject a pending auto-matched transfer |
| `update_budget` | Update budget allocations for a month |
| `get_rules` / `get_rule_options` | Transaction rules in readable form (ids resolved to names, latest run; paginated, with a text search), and the condition and action types a rule can use |
| `preview_rule` | Match count and a sample of matching transactions for a saved rule or an unsaved definition, without changing anything |
| `create_rule` / `update_rule` | Save a rule definition. Rules are always saved inactive, and changing an active rule's conditions or actions deactivates it. AI-backed actions are not available |
| `apply_rule` | Activate a rule and apply it. Requires the `preview_token` from `preview_rule`, `create_rule` or `update_rule` (never `get_rules`; it expires after 30 minutes) and refuses if the rule or its matches have changed; keeps hand-set values unless `override_locked: true` |
| `import_bank_statement` | Import bank statement data. Idempotent per `pdf_import_id`: a repeated call returns the existing import with `already_imported: true` instead of extracting again, and returns an error if that import belongs to a different account |
| `search_family_files` | Search documents uploaded through the import flow. Note this is the vector-store document index, not the Statement Vault — statements archived via `upload_account_statement` are not searchable through it |

When their AI feature is available, both AI-backed tools run in a worker. If no
worker polls that queue, or too many calls are already waiting, they answer
`isError` with a "busy, try again" message; `import_bank_statement` says to call
again with the same `pdf_import_id` when its extraction is still running.

### Preview Tools

These additional tools appear only when the MCP user has opted into preview
features (Settings → Preferences). Until then they are absent from `tools/list`,
and calling one by name returns an "Unknown tool" error. The Statement Vault
tools additionally require the user to be an admin or member, matching the
permissions enforced in the web UI.

| Tool | Description |
|------|-------------|
| `upload_account_statement` | Store a statement document (PDF/CSV/XLSX) in the Statement Vault; deduplicates by SHA-256 |
| `list_account_statements` | List vault documents with their SHA-256, period, linked account and review status |
| `get_account_statement` | One statement's details and its reconciliation checks against the ledger — present only once someone has entered the statement's opening/closing balances in the web UI, since nothing extracts them from the document. Does not return the file: stored documents are served only to a signed-in browser session |
| `get_statement_coverage` | Month-by-month statement coverage for an account: `covered`, `missing`, `mismatched`, `ambiguous`, `duplicate`, `not_expected`, each with a reconciliation status |
| `record_valuation` | Record an account's value on a date, with a required source citation. `replace_notes` replaces an outdated citation, but only if the notes still match what the caller read |
| `get_valuations` | List recorded valuations newest first, including the citation stored in each entry's notes; the read pair for `record_valuation` |
| `get_insights` | Read the proactive insights feed (spending anomalies, cash-flow warnings, subscription audits and more) without marking anything read |
| `get_bills` | List bills, subscriptions and other recurring obligations with each one's current payment state |
| `get_bill_details` | One bill's full configuration, open occurrences, payment history, price-change history and cost analytics |
| `get_paycheck_plan` | Income plan sliced into pay periods: what is due before the next payday, what stays reserved for later bills, what is safe to spend |
| `get_bill_audit` | Deterministic bills review: possible duplicates, price changes, trials about to convert, upcoming renewals, long-overdue bills and undeclared recurring patterns |
| `create_bill` | Create a bill, subscription, installment plan or income schedule, including a custom every-N-weeks/months/years cadence |
| `update_bill` | Update one bill's configuration; amount changes apply from today forward. Can set a custom cadence, re-anchor the series on a new next due date (rebuilding only open future occurrences), and preview the occurrence changes with `dry_run` |
| `record_bill_payment` | Record a partial payment against a bill's open occurrence, or settle it in full |
| `skip_bill_occurrence` | Mark one open occurrence skipped (a duplicate or phantom date), as Skip does on the Bills page |
| `prepare_trade_import` | Map a broker's trade CSV to a pending trade import with the manual import's own steps, and report the mapping, detected date format, invalid rows and a sample. Nothing is imported: the import stays pending until it is published from the Imports page |
| `suggest_security_classification` | Propose an asset class, sub-class, sector and region for held securities. Records a proposal for a person to approve and changes no security; securities classified by hand or locked are skipped. The app cannot list or approve proposals yet |

Because tool calls never pass through the Bills pages' controllers, the bills
tools re-check the family's recurring-transactions feature gate (Settings →
Recurring transactions) and the MCP user's per-account access on every call.
With the feature disabled they return an error result instead of data, bills
tied to accounts the user cannot see are never returned, and the write tools
refuse series on accounts shared with the user read-only.

They exist for agents that maintain a document-backed record of a family's
wealth over time. See
[Wealth history with an external agent harness](../llm-guides/wealth-agent-harness.md).

## Example Requests

### Initialize

Handshake to verify protocol version and capabilities:

```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer your-secret-token" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize"
  }'
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": {
    "protocolVersion": "2025-03-26",
    "capabilities": {
      "tools": {}
    },
    "serverInfo": {
      "name": "sure",
      "version": "1.0"
    }
  }
}
```

### List Tools

Get available tools with their schemas:

```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer your-secret-token" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "id": 2,
    "method": "tools/list"
  }'
```

Response includes tool names, descriptions, and JSON schemas for parameters.

### OAuth discovery

MCP clients that support OAuth can discover Sure's metadata automatically:

```bash
curl https://your-sure-instance/.well-known/oauth-protected-resource
curl https://your-sure-instance/.well-known/oauth-authorization-server
```

The authorization-server metadata includes:

- `authorization_endpoint`: `https://your-sure-instance/oauth/authorize`
- `token_endpoint`: `https://your-sure-instance/oauth/token`
- `registration_endpoint`: `https://your-sure-instance/register`
- `scopes_supported`: `["mcp:read", "mcp:read_write"]`

The protected-resource metadata is served at two paths, and `resource` differs
between them on purpose (RFC 9728 §3.3: it must match the identifier the
client built the metadata URL from):

- `/.well-known/oauth-protected-resource` → `resource` is the bare origin
  (`https://your-sure-instance`)
- `/.well-known/oauth-protected-resource/mcp` → `resource` is the MCP endpoint
  (`https://your-sure-instance/mcp`)

An unauthenticated `/mcp` request gets a `401` whose `WWW-Authenticate` header
points at the resource-scoped document and carries `scope="mcp:read"`, the minimum
a client needs to request first.

### Call a Tool

Execute a tool to get transactions:

```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer your-secret-token" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "id": 3,
    "method": "tools/call",
    "params": {
      "name": "get_transactions",
      "arguments": {
        "start_date": "2024-01-01",
        "end_date": "2024-01-31"
      }
    }
  }'
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "[{\"id\":\"...\",\"amount\":-45.99,\"date\":\"2024-01-15\",\"name\":\"Coffee Shop\"}]"
      }
    ]
  }
}
```

## Security Considerations

### Transient Session Isolation

The MCP controller creates a **transient session** for each request. This prevents session state leaks that could expose other users' data if the Sure instance is using impersonation features.

Each MCP request:
1. Authenticates the token
2. Loads the authorized Sure user
3. Creates a temporary session scoped to that user
4. Executes the tool call
5. Discards the session

This ensures the AI assistant can only access data for the intended user.

### Pipelock Security Scanning

For production deployments, we recommend using [Pipelock](https://github.com/pipelab-org/pipelock) to scan MCP traffic for security threats.

Pipelock provides:
- **DLP scanning**: Detects secrets being exfiltrated through tool calls
- **Prompt injection detection**: Identifies attempts to manipulate the AI
- **Tool poisoning detection**: Prevents malicious tool call sequences
- **Policy enforcement**: Block or warn on suspicious patterns
- **Signed receipts**: Produces verifiable evidence for mediated MCP decisions when the flight recorder is configured with storage and a signing key

See the [Pipelock documentation](pipelock.md) and the example configuration in `compose.example.ai.yml` for setup instructions.

### Network Security

The `/mcp` endpoint is exposed on the same port as the web UI (default 3000). For hardened deployments:

**Docker Compose:**
- The MCP endpoint is protected by the `MCP_API_TOKEN` but is reachable on port 3000
- For additional security, use Pipelock's MCP reverse proxy (port 8889) which adds scanning
- See `compose.example.ai.yml` for a Pipelock configuration

**Kubernetes:**
- Use NetworkPolicies to restrict access to the MCP endpoint
- Route external agents through Pipelock's MCP reverse proxy
- See the [Helm chart documentation](../../charts/sure/README.md) for Pipelock ingress setup

Only `/mcp` traffic itself needs to go through Pipelock. The OAuth and
discovery endpoints — `/.well-known/oauth-protected-resource`,
`/.well-known/oauth-authorization-server`, `/register`, `/oauth/authorize`,
`/oauth/token` — are served directly by Sure and should stay that way; there
is no supported configuration where a reverse proxy fakes a 404 on these to
simulate "no OAuth support". Doing so does not disable OAuth, it just breaks
discovery for clients that rely on it, while the static-token fallback keeps
working regardless.

## Production Deployment

For a production-ready setup with security scanning:

1. **Download the example configuration:**

   ```bash
   curl -fsSL -o compose.ai.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.ai.yml
   curl -fsSL -o pipelock.example.yaml https://github.com/we-promise/sure/releases/latest/download/pipelock.example.yaml
   ```

2. **Set a secret key and your MCP credentials in `.env`:**

   The stack will not start without a `SECRET_KEY_BASE`. On a new install, set one as described in [Configure your environment](docker.md#step-3-required-configure-your-environment). An existing install keeps the key it already runs with; see [Upgrading an install that is already running](docker.md#upgrading-an-install-that-is-already-running-keep-your-secret_key_base). Then add your MCP credentials:

   ```bash
   MCP_API_TOKEN=your-secret-token
   MCP_USER_EMAIL=user@example.com
   ```

3. **Start the stack:**

   ```bash
   docker compose -f compose.ai.yml up -d
   ```

4. **Connect your AI assistant to the Pipelock MCP proxy:**

   ```
   http://your-server:8889
   ```

The Pipelock proxy (port 8889) scans all MCP traffic before forwarding to Sure's `/mcp` endpoint.

## Connecting AI Assistants

### Claude.ai

Sure's Settings UI is already geared toward Claude.ai OAuth integrations:

1. Open **Settings -> Integrations** in Claude.ai
2. Click **Add integration**
3. Paste your Sure MCP URL
4. Claude redirects you to Sure to sign in and authorize access

If you are using Pipelock, use the reverse-proxy URL on port `8889`. Otherwise use the app URL ending in `/mcp`.

### Claude Desktop

If your Claude Desktop build expects a raw MCP endpoint instead of an OAuth integration flow, point it at:

- `http://your-server:8889` when using Pipelock, or
- `http://your-server:3000/mcp` for direct access

Use either the client's OAuth support or a bearer token, depending on what that build supports.

### Cursor and other native MCP clients

Desktop MCP clients such as Cursor and VS Code authenticate with OAuth Dynamic Client Registration (`POST /register`) and then open a browser for consent. Native clients register a private-use redirect URI rather than an `https://` callback, for example:

- Cursor desktop: `cursor://anysphere.cursor-mcp/oauth/callback`
- Newer Cursor IDE/CLI builds: `http://localhost:8787/callback`
- Cursor web: `https://www.cursor.com/agents/mcp/oauth/callback`
- VS Code extensions: `vscode://...`

Sure accepts those native-app URI schemes, loopback `http://` callbacks, and `https://` callbacks. After you authorize in the browser, the client exchanges the authorization code (PKCE) for a bearer token and calls `/mcp`.

If OAuth is inconvenient (CI, scripts, or a client that cannot complete the browser flow), use the static `MCP_API_TOKEN` bearer token instead.

### Custom Agents

Any AI agent that supports JSON-RPC 2.0 can connect to the MCP endpoint. The agent should:

1. Send a POST request to `/mcp`
2. Include the `Authorization: Bearer <token>` header
3. Use the JSON-RPC 2.0 format for requests
4. Handle the protocol methods: `initialize`, `tools/list`, `tools/call`

### Using MCP without the in-app chat

MCP does not depend on the in-app assistant. To use only your own agent, set the assistant type to **None in app (connect your own agent via MCP)** in **Settings -> Self-Hosting**, or set `ASSISTANT_TYPE=mcp_only` for the whole instance. The chat sidebar and its entry points disappear; `/mcp`, OAuth, and **Settings -> MCP** keep working.

## Troubleshooting

### "unauthorized" error

**Symptom:** Requests return HTTP 401 with "unauthorized"

**Fix:** Verify one of these is true:

- The OAuth flow completed successfully, the token carries `mcp:read` or
  `mcp:read_write` scope, and the client is sending the issued bearer token
- The static token matches `MCP_API_TOKEN`
- If you are using the static-token flow, `MCP_USER_EMAIL` matches an existing, active Sure user, and `MCP_API_TOKEN_SCOPE` (if set) is `read` or `read_write`

### Static token works, but the user still gets rejected

**Symptom:** Requests return HTTP 401 even though the bearer token matches `MCP_API_TOKEN`

**Fix:** Either the `MCP_USER_EMAIL` does not match an existing, active user, or
`MCP_API_TOKEN_SCOPE` is set to something other than `read` or `read_write`
(an invalid scope fails the token rather than falling back to full access).
Check that:
- The email is correct
- The user exists in the database
- The user is active (deactivated users are rejected)
- There are no typos or extra spaces
- `MCP_API_TOKEN_SCOPE`, if set, is exactly `read` or `read_write`

### OAuth token authenticates but write tools are missing

**Symptom:** `tools/list` succeeds but tools like `update_transaction` are
absent, or `tools/call` on one returns "Unknown tool"

**Fix:** This is expected for a token scoped `mcp:read` — see [Read-only
mode](#read-only-mode). Re-authorizing an existing connection with a wider
scope does **not** work: Doorkeeper validates a `/oauth/authorize` scope
request against the client application's own registered scopes, and a
client registered with only `mcp:read` stored can never be granted `mcp:read_write`
that way. Two options actually grant it:

1. **Re-register the client** with `"scope": "mcp:read_write"` in the `POST
   /register` body — for Claude or ChatGPT, remove and re-add the connector.
   This only helps if the client actually sends a `scope` field; check its
   own settings for a scope or permissions option.
2. **Edit the application's scopes directly**, for a client that doesn't
   expose a scope option: a `super_admin` can open
   `/oauth/applications/:id/edit` (Doorkeeper's admin UI, mounted and gated
   on `super_admin?` — see `config/initializers/doorkeeper.rb`), set scopes
   to `mcp:read_write`, then have the user re-authorize.

### "insufficient_scope" error

**Symptom:** Requests return HTTP 403 with `insufficient_scope`.

**Fix:** The bearer token is valid but does not grant MCP access. Reauthorize
with `mcp:read` for read-only access or `mcp:read_write` to retain write access.
If the existing registration does not support MCP, remove and re-add the connector.
The `WWW-Authenticate` header advertises the required scope and the protected
resource metadata URL. Missing, expired, revoked, or otherwise invalid
credentials continue to return HTTP 401.

### Pipelock connection refused

**Symptom:** AI assistant cannot connect to Pipelock's MCP proxy (port 8889)

**Fix:**
1. Verify Pipelock is running: `docker compose ps pipelock`
2. Check Pipelock health: `docker compose exec pipelock /pipelock healthcheck --addr 127.0.0.1:8888`
3. Verify the port is exposed in your `compose.yml`

## See Also

- [External AI Assistant Configuration](ai.md#external-ai-assistant) - Configure Sure's chat to use an external agent
- [Pipelock Security Proxy](pipelock.md) - Set up security scanning for MCP traffic
- [Model Context Protocol Specification](https://modelcontextprotocol.io/) - Official MCP documentation
