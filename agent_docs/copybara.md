# Copybara export — don't leak private content

`scripts/monorepo/copy.bara.sky.template` mirrors a **public subset** of this private
monorepo to the public Terrateam repo (background: `code/monorepo_plan.md`).
The relevant direction here is **export: mono → public**. On export, copybara
owns the whole public tree, so **anything that matches the export allow-list
(`MONOREPO_FILES`) is published to a public repository.**

## The risk

The allow-list mixes two kinds of includes:

- **Exact paths** (e.g. `dune-project`, `code/Makefile`, `scripts/create_manifest`).
  Safe: adding a *new sibling* file does **not** export it — it has to be listed.
- **Globs — `**`** (e.g. `vendor/**`, `website/stategraph/content/docs/**`).
  Dangerous: **any** file dropped anywhere under them is exported automatically,
  with no further edit to `copy.bara.sky`. A private file placed in one of those subtrees leaks publicly
  the next time export runs.

**Rule: whenever a change adds a file or directory that a glob include could
match, treat it as a publish decision — confirm the export is intentional and the
content is safe to be public.** When you (the agent) make or review such a
change, say so explicitly and get the developer's confirmation before proceeding;
never let content become public just because a glob happened to match it.

## Where a new file auto-exports (the `**` globs)

Read `scripts/monorepo/copy.bara.sky.template` to understand the globs contributing to auto-exports.
At the time of writing this documentation, adding a file anywhere under these publishes it:

- `api_schemas/{github_api,github_webhooks,gitlab_api,stategraph,terrat}/**`
- `assets/**`, `config/**`, `support/**`, `interviews/**`, `opam/**`, `vendor/**`
- `website/stategraph/content/docs/**`, `docker/terrat/**`
- `rfds/public/**`
- any already-public code dir: `code/src/<dir>/**` and `code/tests/<dir>/**` for
  every `<dir>` in `PUBLIC_SRC` / `PUBLIC_TESTS`.

Adding a **new file inside an existing public code dir** publishes it too (it is
matched by that dir's `**`).

> These path lists live in `copy.bara.sky` and change over time — re-check the
> `SHARED_TOP`, `PUBLIC_SRC`, `PUBLIC_TESTS`, and `MONOREPO_FILES` definitions
> there rather than trusting this list to stay complete.

## The second export: the action-webhook-proxy repository

`scripts/action-webhook-proxy/copy.bara.sky.template` exports
`code/src/action-webhook-proxy/**` (except its `dune` and `codegen/`) to the root of
the stand-alone action repository. That directory is `PRIVATE_SRC` for the public
stategraph export, but **every file added under it is published to the action
repository** by this second export. Treat a new file there as a publish decision
too. See `scripts/action-webhook-proxy/README.md`.

## The third export: the helm-charts repository

`scripts/helm-charts/copy.bara.sky.template` exports `helm-charts/**` to the root of
the stand-alone Helm chart repository `stategraph/helm-charts`, leaving that
repository's `.github/` alone. `helm-charts/` is a top-level directory, so the public
stategraph export never matches it, but **every file added under it is published to
the chart repository** by this export. Treat a new file there as a publish decision
too. See `scripts/helm-charts/README.md`.

## The fourth export: the skills repository

`scripts/skills/copy.bara.sky.template` exports `skills/**` to the root of the
stand-alone skills repository `stategraph/skills`. `skills/` is a top-level
directory, so the public stategraph export never matches it, but **every file
added under it is published to the skills repository** by this export. Treat a
new file there as a publish decision too. See `scripts/skills/README.md`.

## The fifth export: the terraform-aws-stategraph-ecs repository

`scripts/terraform-aws-stategraph-ecs/copy.bara.sky.template` exports
`terraform-aws-stategraph-ecs/**` to the root of the stand-alone Terraform module
repository `stategraph/terraform-aws-stategraph-ecs`, leaving that repository's
`.github/` alone. `terraform-aws-stategraph-ecs/` is a top-level directory, so the
public stategraph export never matches it, but **every file added under it is
published to the module repository** by this export. Treat a new file there as a
publish decision too. See `scripts/terraform-aws-stategraph-ecs/README.md`.

## What is private by default (safe)

- **A new top-level folder.** Nothing in `MONOREPO_FILES` matches the repo root
  with `**`, so a brand-new top-level directory is not exported until it is
  explicitly added to `SHARED_TOP`.
- **A new `code/src` / `code/tests` directory.** Not exported until listed in
  `PUBLIC_SRC` / `PUBLIC_TESTS`, and `check_export_classification.sh` **fails CI**
  until the new dir is classified into a `PUBLIC_*` or `PRIVATE_*` list — a
  forced, conscious decision per directory. Note this guard covers **code dirs
  only**; it does *not* cover the `**` subtrees listed above, nor new files added
  inside an already-public dir.
- **A private dependency of a public dir.** `check_export_dependencies.py` **fails
  CI** when an exported dune file names a library (`libraries`, `pps`) or a path
  (`%{dep:...}`, `%{exe:...}`, `../x/y`, ...) that is not exported, since the
  public repo could not build it.

## Rule of thumb

The allow-list is designed to be **private by default**: the failure mode of
forgetting to add something is a file *missing* from the public repo, never a
leak. The `**` includes are the exception to that guarantee. So a change that
lands content under one of them (or inside a public code dir) must be a
deliberate, reviewed "this is public" decision — not an accident.

If in doubt: classify the new directory under a `PRIVATE_*` list (or keep the new
top-level path out of `SHARED_TOP`) so it stays private, and raise it for review.
