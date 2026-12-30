---
title: With an AI agent
description: "Set up Stategraph with a coding agent: prompts that run the quickstart, the steps that need you, and the docs as Markdown for agents."
order: 4
---


A coding agent, such as Claude Code, Codex, or Gemini CLI, can set up Stategraph with you. It reads the quickstart as Markdown, runs the commands, edits the files, and hands you the steps that happen in a browser.

## Set up Stategraph

Start the agent in the repository that you want to connect, and paste a prompt.

For a self-hosted server on this machine:

```text
Read https://stategraph.com/docs/get-started/quickstart/self-hosted.md and set up
Stategraph Open Source with Docker Compose. Run each command and check its result.
When a step happens in a browser, tell me what to do and wait for me.
```

For Stategraph Cloud:

```text
Read https://stategraph.com/docs/get-started/quickstart/cloud.md and help me get a
first plan on a pull request in this repository. I do the steps in the browser.
You add the workflow file, make a small change, and open the pull request.
```

The agent does the commands and the files. You do the steps in a browser: the sign-up, the console, and the settings on GitHub or GitLab. Let the agent ask before each command that changes your machine or your repository.

## Give your agent Stategraph

When Stategraph has your state, an agent can query every state with SQL, check the blast radius of a change, and plan changes. Give it a read-only or a read-write token: see [Set up your agent](/docs/ai/quickstart). An agent that speaks MCP can connect to the [MCP server](/docs/ai/mcp).

## Docs as Markdown

The docs are published in formats that agents read directly:

| URL | Content |
| --- | --- |
| [stategraph.com/llms.txt](https://stategraph.com/llms.txt) | An index of every docs page, with a one-line summary, in the [llms.txt](https://llmstxt.org) format |
| [stategraph.com/llms-full.txt](https://stategraph.com/llms-full.txt) | Every docs page as Markdown, in one file |
| `https://stategraph.com/docs/<page>.md` | One page as Markdown. Add `.md` to any docs URL |

For example, the SQL reference as Markdown:

```bash
curl -s https://stategraph.com/docs/reference/sql-syntax.md
```

Ask the agent to read a page when a task needs it:

```text
Read https://stategraph.com/docs/admin/access-control/access-tokens.md, then create a
token that can plan acme-compute only.
```

Add the index to your repository's `CLAUDE.md` or `AGENTS.md`, so that every session knows where to look:

```markdown
Stategraph docs: https://stategraph.com/llms.txt (append .md to any docs URL for Markdown).
```

## Next steps

- [Stategraph Cloud](/docs/get-started/quickstart/cloud): the quickstart that the agent reads.
- [Self-hosted](/docs/get-started/quickstart/self-hosted): Docker Compose on one host.
- [Set up your agent](/docs/ai/quickstart): a read-only or read-write token, the skills, and the CLI.
- [Skills](/docs/ai/skills): workflows that already know the commands.
