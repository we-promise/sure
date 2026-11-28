# Agent starting point

[`starting-point.md`](starting-point.md) is the single source of truth for the "Give your agent a starting point"
instructions that a person copies into their own AI assistant (Claude Code, Codex, OpenClaw and so on) to connect it to
their Sure instance over [MCP](../hosting/mcp.md) or [`sure-cli`](https://github.com/we-promise/sure-cli).

It is plain text with one placeholder, `{{base_url}}`, so the same wording serves every consumer:

| Consumer | How it uses the file |
|----------|----------------------|
| Plugin skills (`plugins/sure`) | A copy ships at `plugins/sure/skills/sure-get-started/starting-point.md`. The `sure-get-started` skill, and pointers in `sure-mcp`, `sure-api` and `sure-self-host`, tell the agent to read that bundled file and replace `{{base_url}}` with the user's instance URL (`http://localhost:3000` by default, or `SURE_URL` when set for the plugin MCP config). |
| Onboarding Tools/AI step ("Bring your own AI agent" textarea) | Read the file and substitute `base_url`; see below. |
| End-to-end tests | Render the file for the test instance and assert on the result, for example that `{{base_url}}` is gone and `/mcp` answers. |

## Rendering it in Rails

`docs/` ships in the Docker image (the guides page already reads `docs/onboarding/guide.md`), so the textarea only has to
read the file and substitute one value:

```ruby
def agent_instructions(base_url)
  File.read(Rails.root.join("docs/agents/starting-point.md")).gsub("{{base_url}}", base_url)
end
```

`base_url` is the instance's external URL including any mount path, without a trailing slash, for example
`request.base_url + request.script_name`. It also appears inside a quoted shell argument
(`sure-cli config set api_url '{{base_url}}'`), so normalize it to a valid `http`/`https` URL and percent-encode or
reject whitespace, quotes, backticks and other shell metacharacters before substituting. Put the result in the textarea
with normal ERB escaping (`<%= %>`), which keeps it from closing the textarea or adding markup.

## Editing it

Keep it to routes and commands that exist today (`/mcp`, `/settings/mcp`, `/.well-known/oauth-protected-resource`,
`/register`, `sure-cli login`) and update it together with [`docs/hosting/mcp.md`](../hosting/mcp.md) when those change.
Use `{{base_url}}` for every instance URL and add no other placeholders without updating every consumer.
When you change this file, copy the same bytes to
`plugins/sure/skills/sure-get-started/starting-point.md` so the plugin and the onboarding textarea stay in sync
(`test/lib/agent_starting_point_test.rb` asserts they are identical).
