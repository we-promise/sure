---
name: sure-get-started
description: >-
  Connect an assistant to a user's running Sure instance and make a first
  safe, read-only check: pick MCP (OAuth) or sure-cli, learn the permission
  boundaries, and fix common connection errors. Use when the user wants to
  get started with Sure from their agent, or asks to connect, set up or try
  Sure's MCP server or CLI.
---

# Getting started with Sure from an agent

The instructions live in one shared file, the same text Sure's onboarding
shows under "Give your agent a starting point":
[starting-point.md](starting-point.md) (shipped with this skill; keep it
identical to `docs/agents/starting-point.md` in the Sure repo).

1. Ask the user for their Sure instance URL, or use `http://localhost:3000`
   for a default local install. Drop any trailing slash. See the
   [`sure-mcp` skill](../sure-mcp/SKILL.md#connect) for setting the client's URL.
2. Read [starting-point.md](starting-point.md) and replace every
   `{{base_url}}` with that URL.
3. Follow the resulting instructions as written, including its limits:
   get approval before every write, never ask for passwords, keys or tokens
   in chat, and ask before `review_transfer`, which writes immediately.

Do not paraphrase or copy the instructions into other files; the shared file
is the source of truth. For tool details afterwards, see `sure-mcp` (MCP),
`sure-api` (REST) and `sure-self-host` (installing Sure first).
