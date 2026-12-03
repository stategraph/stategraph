---
title: Runs without a server
description: Run Stategraph Orchestration plan and apply on a checkout with the stategraph orc commands, with no server, no git operations, and no API calls.
order: 1
---


The `stategraph orc` commands run the Orchestration plan and apply workflows on a checkout, from a terminal or a CI script. They need no server, no git operations, and no API calls: the run reads the checkout and the repository configuration file, and every artefact lands in the directory that `--out` names.

`stategraph orc plan` plans the dirspaces of the checkout, and `stategraph orc apply` applies the plan files that the `--out` directory holds. Both take the [workflow](/docs/reference/orchestration/configuration/workflows) of the repository configuration file, and the [tag queries](/docs/orchestration/workflows/advanced/tag-system) and layering rules of your configuration carry over from the pull request flow. See [orc plan and orc apply](/docs/orchestration/local-runs/plan-apply) for a worked run.

`stategraph plan` is a pull request comment, not a terminal command: the same words start a Stategraph Orchestration run in a pull request. See [Pull request commands](/docs/reference/orchestration/commands).

## In this section

| Page | What it covers |
|------|----------------|
| [orc plan and orc apply](/docs/orchestration/local-runs/plan-apply) | When to run locally instead of the pull request flow, layers, stacks, and limitations |
